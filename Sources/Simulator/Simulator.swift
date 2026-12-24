// Apps inside an iOS Simulator. The app there is iOS, not a Mac app: Device Hub
// mirrors part of its screen into the Mac accessibility tree, and pressing an iOS
// menu button there opens the menu while its items ignore AXPress (measured
// 2026-12-01). AXe injects touches and keys into the simulator itself instead, so
// no Mac window, pointer or activation is involved.
//
// `observe` and `act` give the simulated screen the same table and outcome
// contract as a Mac window: AXe's accessibility tree becomes Elements, identity is
// proved on the same census rules, and a chosen element is tapped at the centre
// of the frame it has in the tree the choice was checked against. Any other
// command is one AXe command from a closed list, passed through unchanged.

import AppKit
import Core
import CryptoKit
import Foundation

/// AXe commands that are input or reading. Its own AI agent, remote serving,
/// physical devices and shutdown stay out of reach.
package let passthrough = ["describe-ui", "displays", "screenshot", "tap", "touch", "swipe", "drag", "draw",
                           "gesture", "type", "key", "key-sequence", "key-combo", "button", "slider", "hinge",
                           "rotate", "batch"]

/// Commands that only look. One of them may run beside one input, so a held drag can be photographed.
let reading: Set<String> = ["observe", "describe-ui", "displays", "screenshot"]

/// `<device> observe [--text]`, `<device> act <fingerprint> <operation> [target] [--text T]`,
/// or `<device> <axe command> [arguments]`.
package func simulator(_ arguments: [String]) -> Int32 {
    guard arguments.count >= 2 else {
        return refuse("usage: sim <device> observe | act <fingerprint> <operation> [target] | <\(passthrough.joined(separator: "|"))> ...")
    }
    let (device, command, rest) = (arguments[0], arguments[1], Array(arguments.dropFirst(2)))
    guard !rest.contains("--udid") else { return refuse("name the simulator once, before the command; do not pass --udid") }
    guard (["observe", "act"] + passthrough).contains(command) else {
        return refuse("\(command) is not a simulator command; use observe, act or one of \(passthrough)")
    }
    do {
        // Leased as it was named before simctl is asked about it, so a pile of refused commands stays
        // cheap; then as the UDID, so two names for one simulator share a lease.
        let reads = reading.contains(command) || (command == "hinge" && rest.first == "read")
        let kinds = command == "act" ? ["input", "read"] : [reads ? "read" : "input"]
        var leases: [Int32] = []
        defer { leases.forEach { close($0) } }
        for kind in kinds { leases.append(try lease(device, kind)) }
        let udid = try booted(device)
        if udid != device { for kind in kinds { leases.append(try lease(udid, kind)) } }
        switch command {
        case "observe":
            let screen = try describe(udid, device: device)
            show(screen.header, screen.table, text: rest.contains("--text") ? screen.text : nil)
            return 0
        case "act":
            return try act(udid, device: device, rest)
        default:
            return try run(["--output", "json", command] + rest + ["--udid", udid], capture: false).status
        }
    } catch let error as BridgeError {
        return refuse(error.message)
    } catch {
        return refuse("\(error)")
    }
}

/// One command at a time looks at a simulator and one touches it; a second is refused, not queued.
/// A queue would let a runaway script pile up: on 2026-12-24 one that called itself started
/// hundreds of `describe-ui` at once and stalled the whole Mac. The kernel drops the lease when
/// the command exits, however it exits.
func lease(_ device: String, _ kind: String) throws -> Int32 {
    let name = device.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? device
    let file = open("/private/tmp/open-computer-use-\(getuid())-\(name)-\(kind).lock",
                    O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw BridgeError(message: "could not open the simulator's \(kind) lease") }
    guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
        close(file)
        throw BridgeError(message: "another command is \(kind == "read" ? "reading" : "touching") this simulator; "
                          + "run commands on one simulator one after another")
    }
    return file
}

func refuse(_ detail: String) -> Int32 {
    emit(["outcome": "refused", "delivery": "not_delivered", "detail": detail])
    return 1
}

/// The one booted simulator with this name or UDID.
func booted(_ device: String) throws -> String {
    let listed = try process("/usr/bin/xcrun", ["simctl", "list", "devices", "booted", "-j"])
    guard listed.status == 0, let json = try? JSONSerialization.jsonObject(with: listed.output) as? [String: Any],
          let groups = json["devices"] as? [String: [[String: Any]]] else {
        throw BridgeError(message: "could not list simulators: \(listed.error)")
    }
    let devices = groups.values.flatMap { $0 }
    let matches = devices.filter { [$0["name"] as? String, $0["udid"] as? String].contains(device) }
    guard matches.count == 1, let udid = matches[0]["udid"] as? String else {
        let names = devices.compactMap { $0["name"] as? String }.sorted()
        throw BridgeError(message: "\(matches.count) booted simulators match '\(device)'; booted: \(names). "
                          + "Pass the UDID when two share a name; boot one only if the task owns it.")
    }
    return udid
}

// MARK: - The screen as a table

struct Node {
    let path: String
    let role: String
    let identifier: String
    var name: String
    let value: String
    let enabled: Bool
    /// iOS reports a password field as a text field whose subrole says secure.
    let secure: Bool
    let frame: CGRect
    let pid: Int
    var children: [Int] = []
}

struct Screen {
    let header: JSON
    let pid: Int
    let nodes: [Node]
    let elements: [Element]
    let table: Table
    let text: String
    let fingerprint: String
}

let pressable: Set<String> = ["AXButton", "AXPopUpButton", "AXMenuButton", "AXLink", "AXCell", "AXCheckBox",
                              "AXSwitch", "AXRadioButton", "AXMenuItem", "AXDisclosureTriangle"]
let editable: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXSecureTextField", "AXComboBox"]

/// Flatten AXe's tree, depth first, each node knowing its children's positions.
func flatten(_ tree: [[String: Any]]) -> [Node] {
    var nodes: [Node] = []
    func add(_ item: [String: Any], _ path: String) -> Int {
        nodes.append(node(item, path))
        let at = nodes.count - 1
        nodes[at].children = (item["children"] as? [[String: Any]] ?? []).enumerated().map {
            add($0.element, "\(path).\($0.offset)")
        }
        return at
    }
    for (i, item) in tree.enumerated() { _ = add(item, String(i)) }
    return nodes
}

func node(_ item: [String: Any], _ path: String) -> Node {
    let box = item["frame"] as? [String: Any] ?? [:]
    func number(_ key: String) -> CGFloat { CGFloat((box[key] as? NSNumber)?.doubleValue ?? 0) }
    func text(_ key: String) -> String {
        let value = item[key]
        return ((value as? String) ?? (value as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let label = text("AXLabel")
    return Node(path: path, role: text("role"), identifier: text("AXUniqueId"), name: label.isEmpty ? text("title") : label,
                value: text("AXValue"), enabled: item["enabled"] as? Bool ?? true,
                secure: text("role") == "AXSecureTextField" || text("subrole") == "AXSecureTextField",
                frame: CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height")),
                pid: (item["pid"] as? NSNumber)?.intValue ?? 0)
}

/// What a touch at this point would land on. The tree AXe describes is the app's
/// own; a system sheet in another process (the photo picker, an alert) can cover
/// it without appearing there, and an open menu covers what lies beneath it.
func hit(_ udid: String, _ point: CGPoint) throws -> Node? {
    let found = try run(["describe-ui", "--point", "\(Double(point.x)),\(Double(point.y))", "--udid", udid], capture: true)
    guard found.status == 0, let json = try? JSONSerialization.jsonObject(with: found.output) else { return nil }
    return ((json as? [String: Any]) ?? (json as? [[String: Any]])?.first).map { node($0, "") }
}

/// A control with no name is named by the first named thing inside it, as a
/// screen reader would: the unnamed button wrapping a "plus" image is "Attach file".
func nameUnnamed(_ nodes: inout [Node]) {
    func inner(_ i: Int, _ depth: Int) -> String {
        guard depth > 0 else { return "" }
        for child in nodes[i].children {
            if !nodes[child].name.isEmpty { return nodes[child].name }
            let found = inner(child, depth - 1)
            if !found.isEmpty { return found }
        }
        return ""
    }
    for i in nodes.indices where nodes[i].name.isEmpty && (pressable.contains(nodes[i].role) || editable.contains(nodes[i].role)) {
        nodes[i].name = inner(i, 3)
    }
}

/// Elements on the same census rules as a Mac window. AXe reports a missing
/// identifier as null, never as a failed read, so an absent identifier is a fact.
func elements(_ nodes: [Node]) -> [Element] {
    struct Identity: Hashable { let role, identifier, name: String }
    var counts: [Identity: Int] = [:]
    for node in nodes {
        counts[Identity(role: node.role, identifier: node.identifier, name: node.name), default: 0] += 1
        if !node.identifier.isEmpty { counts[Identity(role: node.role, identifier: "", name: node.name), default: 0] += 1 }
    }
    let screen = nodes.first?.frame ?? .zero
    var out: [Element] = []
    for node in nodes {
        let visible = node.frame.width > 0 && node.frame.height > 0 && node.frame.intersects(screen)
        let secure = node.secure
        let operations = !visible || !node.enabled ? []
            : editable.contains(node.role) ? ["PASTE_TEXT"] : pressable.contains(node.role) ? ["PRESS"] : []
        guard !operations.isEmpty || (visible && node.role == "AXTextArea") else { continue }
        out.append(Element(index: String(out.count + 1), path: node.path, role: node.role, identifier: node.identifier,
                           label: node.name, value: secure ? "" : node.value, enabled: node.enabled, secure: secure,
                           frame: node.frame, operations: operations,
                           identityProven: counts[Identity(role: node.role, identifier: node.identifier, name: node.name)] == 1))
    }
    return out
}

func describe(_ udid: String, device: String) throws -> Screen {
    let described = try run(["describe-ui", "--udid", udid], capture: true)
    guard described.status == 0, let tree = try? JSONSerialization.jsonObject(with: described.output) as? [[String: Any]] else {
        throw BridgeError(message: "AXe could not read the simulator's screen: \(described.error)")
    }
    var nodes = flatten(tree)
    nameUnnamed(&nodes)
    let published = elements(nodes)
    let screen = nodes.first?.frame ?? .zero
    let text = nodes.filter { ["AXStaticText", "AXHeading"].contains($0.role) && $0.frame.intersects(screen) }
        .map { $0.value.isEmpty ? $0.name : $0.value }.filter { !$0.isEmpty }.joined(separator: "\n")
    // The centre of the screen belongs to the app unless something from outside it covers the app.
    let cover = try hit(udid, CGPoint(x: screen.midX, y: screen.midY)).flatMap { hit in
        nodes.contains(where: { $0.pid == hit.pid }) ? nil : hit
    }
    // Which nodes are published under which reference is state too: a scroll that brings
    // other controls on screen leaves every node's text alone but moves `e1` to another one.
    let material = ([udid, cover.map { "\($0.pid)|\($0.role)|\($0.name)" } ?? ""]
        + nodes.map { "\($0.role)|\($0.identifier)|\($0.name)|\($0.value)|\($0.enabled)" }
        + published.map { "\($0.index)=\($0.path)" }).joined(separator: "\u{2}")
    let fingerprint = SHA256.hash(data: Data(material.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    let root = nodes.first(where: { $0.role == "AXApplication" })
    var header: JSON = ["app": root?.name ?? "", "device": device, "fingerprint": String(fingerprint.prefix(12))]
    if let cover {
        let name = cover.name.isEmpty ? "" : " \(quote(cover.name))"
        header["covered"] = "\(cover.role.dropFirst(2))\(name) from another process is in front of this app; "
            + "this table is what lies beneath it"
    }
    return Screen(header: header, pid: root?.pid ?? 0, nodes: nodes, elements: published, table: actionSpace(published, controls: ["WAIT"]), text: text,
                  fingerprint: fingerprint)
}

// MARK: - Acting

func act(_ udid: String, device: String, _ arguments: [String]) throws -> Int32 {
    var positional: [String] = [], text: String?
    var rest = arguments[...]
    while let argument = rest.popFirst() {
        if argument == "--text" {
            guard let value = rest.popFirst() else { return refuse("--text needs a value") }
            text = value
        } else { positional.append(argument) }
    }
    guard positional.count == 2 || positional.count == 3 else {
        return refuse("usage: sim <device> act <fingerprint> <operation> [target] [--text T]")
    }
    let screen = try describe(udid, device: device)
    guard positional[0].count >= 8, screen.fingerprint.hasPrefix(positional[0]) else {
        emit(["outcome": "stale", "delivery": "not_delivered",
              "detail": "The screen changed since that observation; nothing was sent. Choose again from this one."])
        show(screen.header, screen.table)
        return 1
    }
    let choice = Choice(operation: positional[1], target: positional.count == 3 ? positional[2] : nil, text: text)
    let action: Action
    do { action = try resolve(screen.table, choice) } catch let error as BridgeError { return refuse(error.message) }

    guard action.op != "WAIT" else {
        usleep(150_000)
        emit(["operation": "WAIT", "label": "WAIT", "outcome": "waited", "delivery": "not_delivered"])
        do {
            let after = try describe(udid, device: device)
            show(after.header, after.table)
        } catch {
            emit(["unobserved": (error as? BridgeError)?.message ?? "\(error)"])
        }
        return 0
    }
    // The element's frame in the tree the fingerprint was just checked against.
    guard let target = screen.elements.first(where: { $0.path == action.path }) else {
        return refuse("the target is not on this screen")
    }
    let typing = textOperations.contains(action.operation) ? text : nil
    let point = CGPoint(x: target.frame.midX, y: target.frame.midY)
    let landing = try hit(udid, point)
    guard let landing, landing.pid == screen.pid, lands(landing, on: target, in: screen) else {
        let found = landing.map { "\($0.role.dropFirst(2)) \(quote($0.name))" } ?? "nothing readable"
        _ = refuse("\(action.label) is covered at its centre by \(found); nothing was sent. Close what covers it first.")
        show(screen.header, screen.table)
        return 1
    }
    let before = frontmost()
    var result = deliver(udid, at: point, typing: typing).map {
        $0.merging(["detail": target.label.isEmpty ? target.role : target.label,
                    "took_focus": tookFocus(before, frontmost())]) { _, new in new }
    }
    let after = Result { try settled(udid, device: device) }
    // Typed keys pass through autocorrection and autocapitalisation, so the field is read back.
    // An empty field may report its placeholder as its value, so either reading counts.
    if case .success(var delivered) = result, let text = typing, !target.secure,
       case .success(let screen) = after, case let fields = screen.elements.filter({
           $0.role == target.role && $0.identifier == target.identifier && $0.label == target.label
       }), fields.count == 1, let field = fields.first {
        let verified = field.value == text || field.value == target.value + text
        delivered["verified"] = verified
        if !verified { delivered["detail"] = "\(target.label): the field reads \(quote(field.value)), not the text sent" }
        result = .success(delivered)
    }
    let (line, code) = outcome(result)
    emit(JSON(dictionaryLiteral: ("operation", choice.operation), ("label", action.label)).merging(line))
    switch after {
    case .success(let screen): show(screen.header, screen.table)
    case .failure(let error): emit(["unobserved": (error as? BridgeError)?.message ?? "\(error)"])
    }
    return code
}

/// The touch lands on the chosen element, on something inside it that is not itself a
/// listed control, or on a wrapper with exactly its frame (a pop-up button around its own
/// button); never on something else that happens to lie within its frame (an open menu
/// over a large field, a button inside a cell).
func lands(_ landing: Node, on target: Element, in screen: Screen) -> Bool {
    func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5 && abs(a.width - b.width) < 0.5
            && abs(a.height - b.height) < 0.5
    }
    let others = Set(screen.elements.map(\.path)).subtracting([target.path])
    return screen.nodes.contains { node in
        let inside = node.path == target.path || node.path.hasPrefix(target.path + ".") && !others.contains(node.path)
        let wrapper = target.path.hasPrefix(node.path + ".") && same(node.frame, target.frame)
        return (inside || wrapper) && node.role == landing.role && node.pid == landing.pid && same(node.frame, landing.frame)
    }
}

/// The screen once iOS has finished animating: two reads in a row agree, or the last of five.
func settled(_ udid: String, device: String) throws -> Screen {
    var screen = try describe(udid, device: device)
    for _ in 0..<4 {
        usleep(250_000)
        let next = try describe(udid, device: device)
        if next.fingerprint == screen.fingerprint { return next }
        screen = next
    }
    return screen
}

/// Tap the point and, for text, type it into the field the tap focused. Once the tap
/// has gone out, no failure can be a refusal.
func deliver(_ udid: String, at point: CGPoint, typing text: String?) -> Result<[String: Any], BridgeError> {
    let tap: Ran
    do {
        tap = try run(["--output", "json", "tap", "-x", String(Double(point.x)), "-y", String(Double(point.y)),
                       "--udid", udid], capture: true)
    } catch let error as BridgeError {
        return .failure(error)  // AXe never started
    } catch {
        return .failure(BridgeError(message: "\(error)"))
    }
    guard tap.status == 0 else {
        // AXe may have touched the screen before it failed.
        return .failure(BridgeError(message: "AXe tap failed: \(tap.error)", delivery: .uncertain))
    }
    guard let text else { return .success(["mechanism": "AXe tap"]) }
    usleep(300_000)  // the keyboard comes up before keys reach the field
    do {
        // The tap left the cursor where it landed; Command-Down moves it to the end of the text.
        let end = try run(["--output", "json", "key-combo", "--modifiers", "227", "--key", "81", "--udid", udid], capture: true)
        guard end.status == 0 else {
            return .failure(BridgeError(message: "AXe could not move the cursor after the tap: \(end.error)", delivery: .uncertain))
        }
        let typed = try run(["--output", "json", "type", "--stdin", "--udid", udid], capture: true, input: text)
        guard typed.status == 0 else {
            return .failure(BridgeError(message: "AXe type failed after the tap: \(typed.error)", delivery: .uncertain))
        }
        return .success(["mechanism": "AXe tap, then type at the end"])
    } catch {
        let message = (error as? BridgeError)?.message ?? "\(error)"
        return .failure(BridgeError(message: "the tap landed, then typing failed: \(message)", delivery: .uncertain))
    }
}

/// The owner of the frontmost ordinary window, from the window server, which caches nothing.
func frontmost() -> String {
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    let pid = windows.first { $0[kCGWindowLayer as String] as? Int == 0 }?[kCGWindowOwnerPID as String] as? pid_t
    return pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier } ?? ""
}

/// Endpoint evidence only: the simulator's Mac window came forward during the input.
func tookFocus(_ before: String, _ after: String) -> Bool {
    let simulator: Set<String> = ["com.apple.dt.Devices", "com.apple.iphonesimulator"]
    return before != after && simulator.contains(after)
}

// MARK: - Processes

struct Ran {
    let status: Int32
    let output: Data
    let error: String
}

/// Run AXe. Not installed is a refusal, never a guess at another route.
func run(_ arguments: [String], capture: Bool, input: String? = nil) throws -> Ran {
    let ran = try process("/usr/bin/env", ["axe"] + arguments, capture: capture, input: input)
    if ran.status == 127 {
        throw BridgeError(message: "AXe is not installed (brew install cameroncooke/axe/axe); ask the user before installing it")
    }
    return ran
}

func process(_ executable: String, _ arguments: [String], capture: Bool = true, input: String? = nil) throws -> Ran {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: executable)
    child.arguments = arguments
    let output = Pipe(), error = Pipe(), stdin = Pipe()
    if capture { child.standardOutput = output }
    child.standardError = error
    if input != nil { child.standardInput = stdin }
    try child.run()
    // Drain stderr alongside stdout, so neither pipe can fill and stall the child.
    var errors = Data()
    let drained = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        errors = error.fileHandleForReading.readDataToEndOfFile()
        drained.signal()
    }
    if let input {
        do {
            try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try stdin.fileHandleForWriting.close()
        } catch {
            child.terminate()  // a half-fed `type` must not go on typing after this command
            throw error
        }
    }
    let data = capture ? output.fileHandleForReading.readDataToEndOfFile() : Data()
    drained.wait()
    let message = String(decoding: errors, as: UTF8.self)
    child.waitUntilExit()
    if !capture, !message.isEmpty { FileHandle.standardError.write(Data(message.utf8)) }
    return Ran(status: child.terminationStatus, output: data,
               error: message.trimmingCharacters(in: .whitespacesAndNewlines))
}
