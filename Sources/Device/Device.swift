// Physical iOS and iPadOS devices over USB CoreDevice services.
//
// CoreDevice's RemoteXPC stack (`CoreDeviceProxy` -> userspace TCP/IPv6 tunnel
// -> `displayservice` auth stream -> `universalhidservice` / `hid.indigo` /
// `screencaptureservice` / `devicecontrol`) runs through the companion Rust
// helper `ocu-device` (built from `device-helper/`, backed by MIT-licensed
// `jkcoxson/idevice`). No Mac window, pointer movement or app activation is
// involved, so physical device control stays background work.

import Core
import Foundation

/// Closed list of physical-device commands beside `list`.
package let deviceCommands = [
    "info", "screenshot", "tap", "touch", "swipe", "drag",
    "type", "key", "key-combo", "button", "rotate", "batch",
]

package struct PhysicalDevice: Equatable {
    package let udid: String
    package let name: String
    package let connectionType: String
    package let productType: String?
    package let marketingName: String?
    package let osVersion: String?
    package let pairingState: String?
    package let ddiAvailable: Bool?

    package var report: [String: Any] {
        var out: [String: Any] = [
            "udid": udid,
            "name": name,
            "connectionType": connectionType,
        ]
        if let productType { out["productType"] = productType }
        if let marketingName { out["marketingName"] = marketingName }
        if let osVersion { out["osVersion"] = osVersion }
        if let pairingState { out["pairingState"] = pairingState }
        if let ddiAvailable { out["ddiAvailable"] = ddiAvailable }
        return out
    }
}

/// Entry point: `device list`, or `device <name-or-udid> <command> [arguments]`.
package func physicalDevice(_ arguments: [String]) -> Int32 {
    guard let first = arguments.first else {
        return refuse("usage: device list | device <name-or-udid> <\(deviceCommands.joined(separator: "|"))> ...")
    }
    if first == "list" {
        guard arguments.count == 1 else { return refuse("device list takes no extra arguments") }
        return runEnvelope("list") {
            let devices = try listPhysicalDevices()
            return ["devices": devices.map(\.report)]
        }
    }
    guard arguments.count >= 2 else {
        return refuse("usage: device <name-or-udid> <\(deviceCommands.joined(separator: "|"))> ...")
    }
    let (query, command, rest) = (arguments[0], arguments[1], Array(arguments.dropFirst(2)))
    guard !rest.contains("--udid") else {
        return refuse("name the device once, before the command; do not pass --udid")
    }
    guard deviceCommands.contains(command) else {
        return refuse("\(command) is not a device command; use list or one of \(deviceCommands)")
    }

    return runEnvelope(command) {
        // Parse and validate every argument before touching locks or USB transport.
        let (steps, continueOnError) = try buildSteps(command, rest)
        var leases: [Int32] = []
        defer { leases.forEach { close($0) } }
        leases.append(try deviceLease(query))
        let resolved = try resolvePhysicalDevice(query)
        if resolved.udid != query {
            leases.append(try deviceLease(resolved.udid))
        }
        guard resolved.connectionType == "usb" else {
            throw BridgeError(message: "\(resolved.name) (\(resolved.udid)) is connected over \(resolved.connectionType) only; connect via USB for CoreDevice HID control")
        }
        let results = try runHelper(udid: resolved.udid, steps: steps, continueOnError: continueOnError)
        if command == "batch" {
            return ["outcome": "completed", "udid": resolved.udid, "steps": steps.count, "results": results]
        }
        // Single commands with --pre-delay / --post-delay wrap the primary step with sleeps.
        if let primary = primaryResult(for: command, steps: steps, results: results) {
            return primary
        }
        return ["outcome": "completed"]
    }
}

private func runEnvelope(_ command: String, body: () throws -> Any) -> Int32 {
    var line: [String: Any] = ["command": command, "didError": false]
    do {
        line["data"] = ["result": try body()]
    } catch {
        let err = error as? BridgeError ?? BridgeError(message: "\(error)")
        line["didError"] = true
        line["data"] = [String: Any]()
        line["error"] = ["message": err.message, "delivery": err.delivery.rawValue]
    }
    let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes])
    print(String(decoding: data ?? Data(), as: UTF8.self))
    return line["didError"] as? Bool == true ? 1 : 0
}

private func refuse(_ detail: String) -> Int32 {
    emit(["outcome": "refused", "delivery": "not_delivered", "detail": detail])
    return 1
}

/// Serialize access per physical device: two concurrent CoreDeviceProxy /
/// displayservice sessions on one device can wedge `dtuhidd`.
func deviceLease(_ id: String) throws -> Int32 {
    let safe = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
    let fd = open("/private/tmp/open-computer-use-\(getuid())-device-\(safe).lock",
                  O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
        throw BridgeError(message: "could not open the physical device lease")
    }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        close(fd)
        throw BridgeError(message: "another command is currently using this device; run commands on one device one after another")
    }
    return fd
}

// MARK: - Device discovery and resolution

func listPhysicalDevices() throws -> [PhysicalDevice] {
    let helper = try locateHelper()
    let (status, stdout, stderr) = try runProcess(helper, ["list"], stdin: nil, timeout: 15)
    guard status == 0 else {
        if let parsed = parseHelperError(stdout) { throw parsed }
        throw BridgeError(message: stderr.isEmpty ? "ocu-device list failed with exit \(status)" : stderr)
    }
    guard let data = stdout.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let rawDevices = obj["devices"] as? [[String: Any]] else {
        throw BridgeError(message: "ocu-device list returned unreadable JSON")
    }
    let metadata = devicectlMetadata()
    // Prefer USB entry when a device appears on both USB and Wi-Fi in usbmuxd.
    var byUDID: [String: (udid: String, connectionType: String)] = [:]
    for entry in rawDevices {
        guard let udid = entry["udid"] as? String else { continue }
        let conn = entry["connectionType"] as? String ?? "unknown"
        if let existing = byUDID[udid], existing.connectionType == "usb" { continue }
        byUDID[udid] = (udid, conn)
    }
    return byUDID.values.sorted { $0.udid < $1.udid }.map { entry in
        let meta = metadata[entry.udid]
        return PhysicalDevice(
            udid: entry.udid,
            name: meta?.name ?? entry.udid,
            connectionType: entry.connectionType,
            productType: meta?.productType,
            marketingName: meta?.marketingName,
            osVersion: meta?.osVersion,
            pairingState: meta?.pairingState,
            ddiAvailable: meta?.ddiAvailable
        )
    }
}

func resolvePhysicalDevice(_ query: String, in devices: [PhysicalDevice]? = nil) throws -> PhysicalDevice {
    let all = try devices ?? listPhysicalDevices()
    let exact = all.filter { $0.udid == query || $0.name == query }
    if exact.count == 1 { return exact[0] }
    if exact.count > 1 {
        throw BridgeError(message: "\(exact.count) connected devices match '\(query)'; pass the UDID instead: \(exact.map(\.udid).sorted())")
    }
    let caseInsensitive = all.filter { $0.name.caseInsensitiveCompare(query) == .orderedSame }
    if caseInsensitive.count == 1 { return caseInsensitive[0] }
    let available = all.map { "\($0.name) (\($0.udid), \($0.connectionType))" }
    throw BridgeError(message: "no connected physical device matches '\(query)'; connected: \(available)")
}

private struct DeviceCtlMeta {
    let name: String
    let productType: String?
    let marketingName: String?
    let osVersion: String?
    let pairingState: String?
    let ddiAvailable: Bool?
}

private func devicectlMetadata() -> [String: DeviceCtlMeta] {
    guard let (status, stdout, _) = try? runProcess(
        "/usr/bin/xcrun", ["devicectl", "list", "devices", "--json-output", "-"], stdin: nil, timeout: 10
    ), status == 0,
          let data = stdout.data(using: .utf8),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let result = root["result"] as? [String: Any],
          let devices = result["devices"] as? [[String: Any]] else {
        return [:]
    }
    var out: [String: DeviceCtlMeta] = [:]
    for d in devices {
        let hw = d["hardwareProperties"] as? [String: Any]
        let dp = d["deviceProperties"] as? [String: Any]
        let cp = d["connectionProperties"] as? [String: Any]
        guard let udid = hw?["udid"] as? String else { continue }
        out[udid] = DeviceCtlMeta(
            name: (dp?["name"] as? String) ?? udid,
            productType: hw?["productType"] as? String,
            marketingName: hw?["marketingName"] as? String,
            osVersion: dp?["osVersionNumber"] as? String,
            pairingState: cp?["pairingState"] as? String,
            ddiAvailable: dp?["ddiServicesAvailable"] as? Bool
        )
    }
    return out
}

// MARK: - Command parsing and validation

func buildSteps(_ command: String, _ arguments: [String]) throws -> (steps: [[String: Any]], continueOnError: Bool) {
    if command == "batch" {
        let opts = try DeviceOptions(arguments, values: ["--step"], flags: ["--stdin", "--continue-on-error"])
        var lines = opts.all("--step")
        if opts.has("--stdin") {
            let stdinText = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            lines += stdinText.split(separator: "\n").map(String.init)
        }
        let parsedLines = try lines.map(splitWords).filter { !$0.isEmpty }
        guard !parsedLines.isEmpty else {
            throw BridgeError(message: "batch needs at least one --step or --stdin line")
        }
        var steps: [[String: Any]] = []
        for words in parsedLines {
            let op = words[0]
            let opArgs = Array(words.dropFirst())
            if op == "sleep" {
                let sOpts = try DeviceOptions(opArgs, words: 1...1)
                guard let secs = Double(sOpts.words[0]), (0...60).contains(secs) else {
                    throw BridgeError(message: "sleep takes seconds from 0 to 60")
                }
                steps.append(["op": "sleep", "durationMs": Int((secs * 1000).rounded())])
            } else if op != "batch" && deviceCommands.contains(op) {
                steps += try buildSingleStep(op, opArgs)
            } else {
                throw BridgeError(message: "unsupported batch step '\(op)'; use sleep or one of \(deviceCommands.filter { $0 != "batch" })")
            }
        }
        return (steps, opts.has("--continue-on-error"))
    }
    return (try buildSingleStep(command, arguments), false)
}

func buildSingleStep(_ command: String, _ arguments: [String]) throws -> [[String: Any]] {
    let pauses = ["--pre-delay", "--post-delay"]
    let spaces = Set(["pixels", "normalized", "raw"])

    func parseSpace(_ opts: DeviceOptions) throws -> String {
        if opts.has("--normalized") { return "normalized" }
        let s = opts["--space"] ?? "pixels"
        guard spaces.contains(s) else {
            throw BridgeError(message: "--space must be pixels, normalized or raw")
        }
        return s
    }

    func wrapPauses(_ core: [String: Any], _ opts: DeviceOptions) throws -> [[String: Any]] {
        let pre = try opts.number("--pre-delay", 0...10, or: 0)
        let post = try opts.number("--post-delay", 0...10, or: 0)
        var out: [[String: Any]] = []
        if pre > 0 { out.append(["op": "sleep", "durationMs": Int((pre * 1000).rounded())]) }
        out.append(core)
        if post > 0 { out.append(["op": "sleep", "durationMs": Int((post * 1000).rounded())]) }
        return out
    }

    switch command {
    case "info":
        _ = try DeviceOptions(arguments)
        return [["op": "info"]]

    case "screenshot":
        let opts = try DeviceOptions(arguments, values: ["-o", "--output", "--format"], words: 0...1)
        let fmt = (opts["--format"] ?? "png").lowercased()
        guard fmt == "png" || fmt == "jpeg" || fmt == "jpg" else {
            throw BridgeError(message: "--format must be png or jpeg")
        }
        let ext = fmt == "png" ? "png" : "jpg"
        let defaultName = "Device-\(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")).\(ext)"
        var url = URL(fileURLWithPath: opts["--output"] ?? opts["-o"] ?? opts.words.first ?? (NSTemporaryDirectory() + defaultName))
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            url.appendPathComponent(defaultName)
        }
        return [["op": "screenshot", "output": url.path, "format": fmt == "jpg" ? "jpeg" : fmt]]

    case "tap":
        let opts = try DeviceOptions(
            arguments,
            values: ["-x", "-y", "--space", "--hold", "--count", "--touches"] + pauses,
            flags: ["--normalized"]
        )
        let space = try parseSpace(opts)
        let range: ClosedRange<Double> = space == "normalized" ? 0...1 : 0...65535
        let x = try opts.number("-x", range)
        let y = try opts.number("-y", range)
        let hold = try opts.number("--hold", 0.01...10, or: 0.06)
        let count = Int(try opts.number("--count", 1...2, or: 1))
        let touches = Int(try opts.number("--touches", 1...2, or: 1))
        return try wrapPauses([
            "op": "tap", "x": x, "y": y, "space": space,
            "holdMs": Int((hold * 1000).rounded()), "count": count, "touches": touches,
        ], opts)

    case "touch":
        let opts = try DeviceOptions(
            arguments,
            values: ["-x", "-y", "--space", "--delay"] + pauses,
            flags: ["--down", "--up", "--normalized"]
        )
        guard opts.has("--down"), opts.has("--up") else {
            throw BridgeError(message: "a finger lifts when its command ends: pass --down --up --delay <seconds>")
        }
        let space = try parseSpace(opts)
        let range: ClosedRange<Double> = space == "normalized" ? 0...1 : 0...65535
        let x = try opts.number("-x", range)
        let y = try opts.number("-y", range)
        let delay = try opts.number("--delay", 0.01...60, or: 0.5)
        return try wrapPauses([
            "op": "touch", "x": x, "y": y, "space": space,
            "delayMs": Int((delay * 1000).rounded()),
        ], opts)

    case "swipe":
        let opts = try DeviceOptions(
            arguments,
            values: ["--start-x", "--start-y", "--end-x", "--end-y", "--duration", "--steps", "--space"] + pauses,
            flags: ["--normalized"]
        )
        let space = try parseSpace(opts)
        let range: ClosedRange<Double> = space == "normalized" ? 0...1 : 0...65535
        let x1 = try opts.number("--start-x", range)
        let y1 = try opts.number("--start-y", range)
        let x2 = try opts.number("--end-x", range)
        let y2 = try opts.number("--end-y", range)
        guard x1 != x2 || y1 != y2 else {
            throw BridgeError(message: "the swipe must end somewhere else")
        }
        let duration = try opts.number("--duration", 0.05...10, or: 0.35)
        var step: [String: Any] = [
            "op": "swipe", "startX": x1, "startY": y1, "endX": x2, "endY": y2,
            "space": space, "durationMs": Int((duration * 1000).rounded()),
        ]
        if opts.has("--steps") {
            step["steps"] = Int(try opts.number("--steps", 2...300))
        }
        return try wrapPauses(step, opts)

    case "drag":
        let opts = try DeviceOptions(
            arguments,
            values: ["--start-x", "--start-y", "--end-x", "--end-y", "--duration", "--steps", "--hold", "--space"] + pauses,
            flags: ["--normalized"]
        )
        let space = try parseSpace(opts)
        let range: ClosedRange<Double> = space == "normalized" ? 0...1 : 0...65535
        let x1 = try opts.number("--start-x", range)
        let y1 = try opts.number("--start-y", range)
        let x2 = try opts.number("--end-x", range)
        let y2 = try opts.number("--end-y", range)
        guard x1 != x2 || y1 != y2 else {
            throw BridgeError(message: "the drag must end somewhere else")
        }
        let duration = try opts.number("--duration", 0.05...30, or: 0.6)
        let steps = Int(try opts.number("--steps", 2...300, or: 30))
        let hold = try opts.number("--hold", 0...10, or: 0.08)
        return try wrapPauses([
            "op": "drag", "startX": x1, "startY": y1, "endX": x2, "endY": y2,
            "space": space, "durationMs": Int((duration * 1000).rounded()),
            "steps": steps, "holdMs": Int((hold * 1000).rounded()),
        ], opts)

    case "type":
        let opts = try DeviceOptions(arguments, values: ["--file"] + pauses, flags: ["--stdin"], words: 0...1)
        let sources = opts.words.count + (opts["--file"] == nil ? 0 : 1) + (opts.has("--stdin") ? 1 : 0)
        guard sources == 1 else {
            throw BridgeError(message: "type needs one of: the text, --stdin, --file")
        }
        var text = try opts.words.first
            ?? opts["--file"].map { try String(contentsOfFile: $0, encoding: .utf8) }
            ?? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        if opts.has("--stdin"), text.hasSuffix("\n") { text.removeLast() }
        try validateUSText(text)
        return try wrapPauses(["op": "type", "text": text], opts)

    case "key":
        let opts = try DeviceOptions(arguments, values: ["--duration"] + pauses, words: 1...1)
        let usage = try parseKeyUsage(opts.words[0])
        let duration = try opts.number("--duration", 0.01...10, or: 0.035)
        return try wrapPauses([
            "op": "key", "usage": usage, "modifiers": [Int](),
            "holdMs": Int((duration * 1000).rounded()),
        ], opts)

    case "key-combo":
        let opts = try DeviceOptions(arguments, values: ["--modifiers", "--key", "--chord", "--duration"] + pauses)
        let duration = try opts.number("--duration", 0.01...10, or: 0.035)
        let (mods, key): ([Int], Int)
        if let chord = opts["--chord"] {
            guard !opts.has("--modifiers"), !opts.has("--key") else {
                throw BridgeError(message: "pass either --chord or --modifiers + --key, not both")
            }
            (mods, key) = try parseKeyChord(chord)
        } else {
            let rawMods = try opts.text("--modifiers").split(separator: ",").map { try parseModifierUsage(String($0)) }
            guard (1...8).contains(rawMods.count) else {
                throw BridgeError(message: "--modifiers takes 1 to 8 modifiers")
            }
            mods = rawMods
            key = try parseKeyUsage(opts.text("--key"))
        }
        return try wrapPauses([
            "op": "key", "usage": key, "modifiers": mods,
            "holdMs": Int((duration * 1000).rounded()),
        ], opts)

    case "button":
        let opts = try DeviceOptions(arguments, values: ["--duration"] + pauses, words: 1...1)
        let valid = Set(["home", "power", "lock", "side-button", "volume-up", "volume-down", "mute", "siri"])
        let name = opts.words[0].lowercased()
        guard valid.contains(name) else {
            throw BridgeError(message: "\(name) is not a device button; use one of \(valid.sorted())")
        }
        var step: [String: Any] = ["op": "button", "name": name]
        if opts.has("--duration") {
            step["durationMs"] = Int((try opts.number("--duration", 0.02...10) * 1000).rounded())
        }
        return try wrapPauses(step, opts)

    case "rotate":
        let opts = try DeviceOptions(arguments, values: pauses, words: 1...1)
        let dir = opts.words[0].lowercased()
        guard dir == "left" || dir == "right" else {
            throw BridgeError(message: "use rotate left or rotate right")
        }
        return try wrapPauses(["op": "rotate", "direction": dir], opts)

    default:
        throw BridgeError(message: "\(command) is not a device command")
    }
}

private func primaryResult(for command: String, steps: [[String: Any]], results: [[String: Any]]) -> [String: Any]? {
    let targetOp = command == "key-combo" ? "key" : command
    for (step, result) in zip(steps, results) where (step["op"] as? String) == targetOp {
        return result
    }
    return results.last
}

// MARK: - Key / Text parsing (validated before any I/O)

private let namedKeys: [String: Int] = [
    "return": 0x28, "enter": 0x28,
    "esc": 0x29, "escape": 0x29,
    "backspace": 0x2A, "delete-backward": 0x2A,
    "tab": 0x2B,
    "space": 0x2C,
    "home": 0x4A, "page-up": 0x4B, "delete": 0x4C, "end": 0x4D, "page-down": 0x4E,
    "right": 0x4F, "left": 0x50, "down": 0x51, "up": 0x52,
]

private let namedModifiers: [String: Int] = [
    "ctrl": 0xE0, "control": 0xE0,
    "shift": 0xE1,
    "alt": 0xE2, "opt": 0xE2, "option": 0xE2,
    "cmd": 0xE3, "command": 0xE3, "gui": 0xE3,
]

func parseKeyUsage(_ raw: String) throws -> Int {
    let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
    if let named = namedKeys[trimmed] { return named }
    if trimmed.count == 1, let ch = trimmed.first, let ascii = ch.asciiValue {
        if ascii >= 97 && ascii <= 122 { return 0x04 + Int(ascii - 97) }
        if ascii >= 49 && ascii <= 57 { return 0x1E + Int(ascii - 49) }
        if ascii == 48 { return 0x27 }
    }
    let parsed: Int?
    if trimmed.hasPrefix("0x") {
        parsed = Int(trimmed.dropFirst(2), radix: 16)
    } else {
        parsed = Int(trimmed)
    }
    guard let code = parsed, (1...0xE7).contains(code) else {
        throw BridgeError(message: "\(raw) is not a valid HID key name or usage (1..231 / 0x01..0xE7)")
    }
    return code
}

func parseModifierUsage(_ raw: String) throws -> Int {
    let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
    if let named = namedModifiers[trimmed] { return named }
    return try parseKeyUsage(trimmed)
}

func parseKeyChord(_ chord: String) throws -> ([Int], Int) {
    let parts = chord.split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
    guard parts.count >= 2 else {
        throw BridgeError(message: "--chord must look like cmd+a or cmd+shift+z")
    }
    let mods = try parts.dropLast().map(parseModifierUsage)
    let key = try parseKeyUsage(parts.last!)
    return (mods, key)
}

func validateUSText(_ text: String) throws {
    for scalar in text.unicodeScalars {
        let v = scalar.value
        let ok = v == 0x09 || v == 0x0A || v == 0x0D || (0x20...0x7E).contains(v)
        guard ok else {
            throw BridgeError(message: "\(quote(String(scalar))) is not on the US keyboard, so it cannot be typed; nothing was typed")
        }
    }
}

// MARK: - Helper subprocess

func locateHelper() throws -> String {
    if let explicit = ProcessInfo.processInfo.environment["OCU_DEVICE_HELPER"], !explicit.isEmpty {
        guard FileManager.default.isExecutableFile(atPath: explicit) else {
            throw BridgeError(message: "OCU_DEVICE_HELPER points to a missing or non-executable file: \(explicit)")
        }
        return explicit
    }
    // Walk up from the running Swift executable (.build/release/open-computer-use or
    // .build/<triple>/release/open-computer-use) to locate <repo>/device-helper/target/release/ocu-device.
    var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    for _ in 0..<6 {
        let candidate = dir.appendingPathComponent("device-helper/target/release/ocu-device").path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        dir.deleteLastPathComponent()
    }
    throw BridgeError(message: "ocu-device helper binary not found; run via bin/open-computer-use or build with `cargo build --release --manifest-path device-helper/Cargo.toml`")
}

private func runHelper(udid: String, steps: [[String: Any]], continueOnError: Bool) throws -> [[String: Any]] {
    let helper = try locateHelper()
    let payload: [String: Any] = [
        "udid": udid,
        "steps": steps,
        "continueOnError": continueOnError,
    ]
    let stdinData = try JSONSerialization.data(withJSONObject: payload, options: [])
    let timeout: Double = max(45, Double(steps.count) * 15)
    let (status, stdout, stderr) = try runProcess(helper, ["run"], stdin: stdinData, timeout: timeout)
    if let err = parseHelperError(stdout) { throw err }
    guard status == 0 else {
        let detail = stderr.isEmpty ? "ocu-device exited with status \(status)" : stderr
        let hasInput = steps.contains { ["tap", "touch", "swipe", "drag", "type", "key", "button", "rotate"].contains($0["op"] as? String ?? "") }
        throw BridgeError(message: detail, delivery: hasInput ? .uncertain : .notDelivered)
    }
    guard let data = stdout.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          obj["ok"] as? Bool == true,
          let results = obj["results"] as? [[String: Any]] else {
        throw BridgeError(message: "ocu-device returned unreadable JSON", delivery: .uncertain)
    }
    return results
}

private func parseHelperError(_ stdout: String) -> BridgeError? {
    guard let data = stdout.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          obj["ok"] as? Bool == false,
          let err = obj["error"] as? [String: Any],
          let message = err["message"] as? String else {
        return nil
    }
    let delivery = Delivery(rawValue: (err["delivery"] as? String) ?? "") ?? .uncertain
    return BridgeError(message: message, delivery: delivery)
}

private func runProcess(_ executable: String, _ arguments: [String], stdin: Data?, timeout: Double) throws -> (Int32, String, String) {
    let child = Process()
    let outPipe = Pipe()
    let errPipe = Pipe()
    child.executableURL = URL(fileURLWithPath: executable)
    child.arguments = arguments
    child.standardOutput = outPipe
    child.standardError = errPipe
    if let stdin {
        let inPipe = Pipe()
        child.standardInput = inPipe
        try child.run()
        inPipe.fileHandleForWriting.write(stdin)
        try? inPipe.fileHandleForWriting.close()
    } else {
        child.standardInput = FileHandle.nullDevice
        try child.run()
    }
    let limit = DispatchWorkItem { kill(child.processIdentifier, SIGKILL) }
    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: limit)
    defer { limit.cancel() }

    var outData = Data()
    var errData = Data()
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    group.enter()
    DispatchQueue.global().async {
        errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        group.leave()
    }
    group.wait()
    child.waitUntilExit()
    return (
        child.terminationStatus,
        String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
        String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    )
}

// MARK: - Option parsing

struct DeviceOptions {
    private(set) var words: [String] = []
    private var given: [(name: String, value: String)] = []

    init(_ arguments: [String], values: [String] = [], flags: [String] = [], words count: ClosedRange<Int> = 0...0) throws {
        var rest = arguments[...], literal = false
        while let argument = rest.popFirst() {
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if literal || !argument.hasPrefix("-") || argument == "-" {
                words.append(argument)
            } else if argument == "--" {
                literal = true
            } else if flags.contains(argument) {
                given.append((argument, ""))
            } else if values.contains(argument) {
                guard let value = rest.popFirst() else { throw BridgeError(message: "\(argument) needs a value") }
                given.append((argument, value))
            } else if parts.count == 2, argument.hasPrefix("--"), values.contains(parts[0]) {
                given.append((parts[0], parts[1]))
            } else {
                throw BridgeError(message: "unknown option \(argument); this command takes \((values + flags).sorted())")
            }
        }
        guard count.contains(words.count) else {
            throw BridgeError(message: count.upperBound == 0 ? "unexpected argument \(words[0])" : "expected \(count.lowerBound) to \(count.upperBound) arguments, got \(words.count)")
        }
    }

    subscript(name: String) -> String? { given.last { $0.name == name }?.value }
    func has(_ name: String) -> Bool { self[name] != nil }
    func all(_ name: String) -> [String] { given.filter { $0.name == name }.map(\.value) }

    func text(_ name: String) throws -> String {
        guard let value = self[name] else { throw BridgeError(message: "\(name) is missing") }
        return value
    }

    func number(_ name: String, _ range: ClosedRange<Double> = 0...65535, or fallback: Double? = nil) throws -> Double {
        if self[name] == nil, let fallback { return fallback }
        guard let number = Double(try text(name)), range.contains(number) else {
            throw BridgeError(message: "\(name) must be a number from \(range.lowerBound) to \(range.upperBound)")
        }
        return number
    }
}

func splitWords(_ line: String) throws -> [String] {
    var out: [String] = [], word: String?, quote: Character?, escaped = false
    for character in line {
        if escaped { word = (word ?? "") + String(character); escaped = false; continue }
        if character == "\\", quote != "'" { escaped = true; continue }
        if let open = quote {
            if character == open { quote = nil } else { word = (word ?? "") + String(character) }
        } else if character == "'" || character == "\"" {
            quote = character
            word = word ?? ""
        } else if character.isWhitespace {
            if let done = word { out.append(done) }
            word = nil
        } else { word = (word ?? "") + String(character) }
    }
    guard quote == nil, !escaped else { throw BridgeError(message: "unfinished quote in step: \(line)") }
    return out + (word.map { [$0] } ?? [])
}
