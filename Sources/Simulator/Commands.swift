// One simulator command from a closed list: `sim <device> tap --label Save`.
// The commands, their options and their JSON are the ones AXe had, which is what
// this route ran before; the ones that only served its own agent, remote control
// or physical devices are not here.

import Core
import Foundation

/// Commands that are input or reading, beside `observe` and `act`.
package let commands = ["describe-ui", "displays", "screenshot", "tap", "touch", "swipe", "drag", "draw",
                        "gesture", "type", "key", "key-sequence", "key-combo", "button", "slider", "hinge",
                        "rotate", "batch"]

/// Run one command and print its result, `{"command", "data": {"result"}, "didError"}`.
func run(_ command: String, _ arguments: [String], on device: Device) -> Int32 {
    var line: [String: Any] = ["command": command, "didError": false]
    do { line["data"] = ["result": try perform(command, arguments, on: device)] } catch {
        let error = error as? BridgeError ?? BridgeError(message: "\(error)")
        line.merge(["didError": true, "data": [String: Any](),
                    "error": ["message": error.message, "delivery": error.delivery.rawValue]]) { $1 }
    }
    let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes])
    print(String(decoding: data ?? Data(), as: UTF8.self))
    return line["didError"] as? Bool == true ? 1 : 0
}

private func perform(_ command: String, _ arguments: [String], on device: Device) throws -> Any {
    let done = ["outcome": "completed"]
    /// Points belong to the display as it was when the command chose them.
    lazy var display = Result { try device.screen().active }
    func play(_ steps: [Step], _ options: Options) throws -> Any {
        try device.hand().play([.wait(options.number("--pre-delay", 0...10, or: 0))] + steps
                                   + [.wait(options.number("--post-delay", 0...10, or: 0))], on: display.get())
        return done
    }
    let pauses = ["--pre-delay", "--post-delay"]
    let path = ["--start-x", "--start-y", "--end-x", "--end-y", "--duration"] + pauses
    let finding = ["--id", "--label", "--value", "--element-type", "--wait-timeout", "--poll-interval"]

    switch command {
    case "describe-ui":
        let options = try Options(arguments, values: ["--point"], flags: ["--minimal-keys"])
        let fields = options.has("--minimal-keys") ? Field.minimal : Set(Field.allCases)
        guard let point = options["--point"] else { return [try Reader(device).tree(fields)] }
        guard let found = try Reader(device).hit(try pair(point), fields) else {
            throw BridgeError(message: "nothing readable at \(point)")
        }
        return found

    case "displays":
        _ = try Options(arguments)
        let (active, others) = try device.screen()
        var out: [String: Any] = ["udid": device.udid, "name": device.name,
                                  "activeScreen": active.report(folds: !others.isEmpty, active: true),
                                  "otherScreens": others.map { $0.report(folds: true, active: false) }]
        if !others.isEmpty { out["hinge"] = posture(try device.hinge()) }
        return out

    case "screenshot":
        let options = try Options(arguments, values: ["--output"], words: 0...1)
        let name = "Simulator \(ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")).png"
        var file = URL(fileURLWithPath: options["--output"] ?? options.words.first ?? name)
        if (try? file.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { file.appendPathComponent(name) }
        let size = try device.screenshot(to: file.path)
        return ["path": file.path, "pixelWidth": size.width, "pixelHeight": size.height] as [String: Any]

    case "tap":
        let options = try Options(arguments, values: ["-x", "-y", "--hold", "--count", "--touches", "--tap-style"] + finding + pauses)
        _ = display  // before looking for the element
        let found = options.has("-x") || options.has("-y") ? nil : try find(options, on: device)
        let point = try found?.centre ?? options.point("-x", "-y")
        let hold = try options.number("--hold", 0.01...10, or: options["--tap-style"] == "physical" ? 0.25 : 0.1)
        let two = try options.number("--touches", 1...2, or: 1) == 2
        let points = two ? [CGPoint(x: point.x - 20, y: point.y), CGPoint(x: point.x + 20, y: point.y)] : [point]
        let tap: [Step] = [.touch(points, down: true), .wait(hold), .touch(points, down: false)]
        _ = try play(try options.number("--count", 1...2, or: 1) == 2 ? tap + [.wait(0.1)] + tap : tap, options)
        return ["outcome": "completed", "x": point.x, "y": point.y] as [String: Any]

    case "touch":
        let options = try Options(arguments, values: ["-x", "-y", "--delay"], flags: ["--down", "--up"])
        let point = CGPoint(x: try options.number("-x"), y: try options.number("-y"))
        guard options.has("--down"), options.has("--up") else {
            throw BridgeError(message: "a finger lifts when its command ends: pass --down --up --delay <seconds>, and run what should see it held beside it")
        }
        return try play([.touch([point], down: true), .wait(options.number("--delay", 0...60, or: 0.1)), .touch([point], down: false)], options)

    case "swipe":
        let options = try Options(arguments, values: path + ["--delta"])
        return try play(try swipe(from: options.point("--start-x", "--start-y"), to: options.point("--end-x", "--end-y"),
                                  every: options.number("--delta", 0.1...10_000, or: 50),
                                  taking: options.number("--duration", 0.01...10, or: 1)), options)

    case "drag":
        let options = try Options(arguments, values: path + ["--steps", "--hold"])
        return try play(try stroke([options.point("--start-x", "--start-y"), options.point("--end-x", "--end-y")],
                                   taking: options.number("--duration", 0.01...30, or: 0.6),
                                   moves: Int(options.number("--steps", 1...1000, or: 60)),
                                   hold: options.number("--hold", 0...10, or: 0.05)), options)

    case "draw":
        let options = try Options(arguments, values: ["--duration"] + pauses, flags: ["--close"], words: 2...1000)
        let points = try options.words.map(pair)
        let duration = try options.number("--duration", 0.01...30, or: 1)
        // iOS keeps one move per 60 Hz frame, so a move every 20 ms loses none.
        return try play(stroke(options.has("--close") ? points + [points[0]] : points, taking: duration,
                               moves: max(1, Int(duration * 50)), hold: 0.05), options)

    case "gesture":
        let options = try Options(arguments, values: ["-x", "-y", "--radius", "--scale", "--degrees", "--edge-inset",
                                                      "--distance", "--duration", "--delta"] + pauses, words: 1...1)
        return try play(try gesture(options.words[0], options, on: display.get().size), options)

    case "type":
        let options = try Options(arguments, values: ["--file"], flags: ["--stdin"], words: 0...1)
        guard (options.words.count + (options["--file"] == nil ? 0 : 1) + (options.has("--stdin") ? 1 : 0)) == 1 else {
            throw BridgeError(message: "type needs one of: the text, --stdin, --file")
        }
        var text = try options.words.first ?? options["--file"].map { try String(contentsOfFile: $0, encoding: .utf8) }
            ?? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        if options.has("--stdin"), text.hasSuffix("\n") { text.removeLast() }  // the shell's, not the user's
        return try play(try typing(text), options)

    case "key":
        let options = try Options(arguments, values: ["--duration"], words: 1...1)
        let key = try code(options.words[0])
        return try play([.key(key, down: true), .wait(try options.number("--duration", 0...10, or: 0)), .key(key, down: false)], options)

    case "key-sequence":
        let options = try Options(arguments, values: ["--keycodes", "--delay"])
        let pause = try options.number("--delay", 0...5, or: 0.1)
        return try play(try codes(options, "--keycodes", most: 100).flatMap {
            [.key($0, down: true), .key($0, down: false), .wait(pause)]
        }, options)

    case "key-combo":
        let options = try Options(arguments, values: ["--modifiers", "--key"])
        let held = try codes(options, "--modifiers", most: 8), key = try code(options.text("--key"))
        return try play(held.map { .key($0, down: true) } + [.key(key, down: true), .key(key, down: false)]
                        + held.reversed().map { .key($0, down: false) }, options)

    case "button":
        let options = try Options(arguments, values: ["--duration"], words: 1...1)
        let usages = ["home": 0x40, "lock": 0x30, "side-button": 0x30, "siri": 0xCF, "apple-pay": 0x30]
        guard let usage = usages[options.words[0]] else {
            throw BridgeError(message: "\(options.words[0]) is not a button; use one of \(usages.keys.sorted())")
        }
        let press: [Step] = [.button(usage, down: true), .wait(try options.number("--duration", 0...10, or: 0.05)), .button(usage, down: false)]
        return try play(options.words[0] == "apple-pay" ? press + [.wait(0.1)] + press : press, options)

    case "slider":
        let options = try Options(arguments, values: finding)
        let wanted = try options.number("--value", 0...100)
        _ = display  // before looking for the element
        let node = try find(options, by: ["--id", "--label"], on: device)
        let percent = { (node: Node) in
            Double(node.value.replacingOccurrences(of: ",", with: ".").filter { $0.isNumber || $0 == "." })
                .map { node.value.contains("%") || $0 > 1 ? $0 : $0 * 100 }
        }
        guard node.role == "AXSlider", node.frame.width > node.frame.height, var now = percent(node) else {
            throw BridgeError(message: "\(node.name) is not a horizontal slider with a value in percent")
        }
        // The thumb's centre stays half a thumb inside either end.
        let inset = min(node.frame.height / 2, 14), run = node.frame.width - 2 * inset
        let at = { CGPoint(x: node.frame.minX + inset + run * $0 / 100, y: node.frame.midY) }
        // How far the thumb goes for a given drag differs between sliders, so each drag corrects the last.
        var gain = 1.0, value = node.value
        for attempt in 0..<3 where abs(now - wanted) > 1 {
            let aim = min(max(now + (wanted - now) / gain, 0), 100)
            let drag = { try play(stroke([at(now), at(aim)], taking: 0.4, moves: 30, hold: 0.2), options) }
            _ = try attempt == 0 ? drag() : sent(drag)
            try sent {
                let after = try find(options, by: ["--id", "--label"], on: device)
                guard let reached = percent(after) else { throw BridgeError(message: "the slider's value could not be read") }
                gain = min(max((reached - now) / (aim - now), 0.5), 2)
                (value, now) = (after.value, reached)
            }
        }
        guard abs(now - wanted) <= 5 else {
            throw BridgeError(message: "the slider was dragged and reads \(value)", delivery: .uncertain)
        }
        return ["outcome": "completed", "value": value]

    case "hinge":
        let options = try Options(arguments, values: ["--tolerance", "--timeout"], words: 1...2)
        let (used, others) = try device.screen()
        guard !others.isEmpty else { throw BridgeError(message: "\(device.name) has no hinge") }
        let before = try device.hinge()
        guard options.words[0] == "set", options.words.count == 2 else {
            guard options.words[0] == "read" else { throw BridgeError(message: "use hinge read, or hinge set <0-180|closed|tabletop|open>") }
            return ["udid": device.udid, "hinge": posture(before)] as [String: Any]
        }
        guard let degrees = ["closed": 0, "tabletop": 90, "open": 180][options.words[1]] ?? Double(options.words[1]), (0...180).contains(degrees) else {
            throw BridgeError(message: "\(options.words[1]) is not an angle; use 0 to 180, closed, tabletop or open")
        }
        let (now, active) = try fold(device, from: used, to: degrees, within: options.number("--tolerance", 0...1, or: 0.5), by: options.number("--timeout", 0.5...15, or: 8))
        return ["udid": device.udid, "previousDegrees": before, "hinge": posture(now),
                "activeScreen": active.report(folds: true, active: true)] as [String: Any]

    case "rotate":
        let options = try Options(arguments, values: ["--timeout"], words: 1...1)
        guard ["left", "right"].contains(options.words[0]) else { throw BridgeError(message: "use rotate left or rotate right") }
        let (before, after) = try rotate(device, right: options.words[0] == "right", by: options.number("--timeout", 0.5...15, or: 8))
        return ["udid": device.udid, "direction": options.words[0], "previousRotation": before.rotation,
                "activeScreen": after.report(folds: true, active: true)] as [String: Any]

    case "batch":
        let options = try Options(arguments, values: ["--step", "--wait-timeout", "--poll-interval"], flags: ["--stdin", "--continue-on-error"])
        let lines = options.all("--step") + (options.has("--stdin") ? String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map(String.init) : [])
        // Every step is read before the first is run.
        let steps = try lines.map(words).filter { !$0.isEmpty }
        guard !steps.isEmpty, steps.allSatisfy({ $0[0] == "sleep" || ($0[0] != "batch" && commands.contains($0[0])) }) else {
            throw BridgeError(message: "each --step is one command, such as \"tap --id Save\" or \"sleep 0.5\"")
        }
        var failures: [String] = []
        for (index, step) in steps.enumerated() {
            do {
                if step[0] == "sleep" { usleep(UInt32(try Options(["-s"] + step.dropFirst(), values: ["-s"]).number("-s", 0...60) * 1_000_000)); continue }
                // Ahead of the step's own options, so those win.
                let waiting = step[0] != "tap" ? [] : ["--wait-timeout", "--poll-interval"].flatMap { name in options[name].map { [name, $0] } ?? [] }
                _ = try perform(step[0], waiting + step.dropFirst(), on: device)
            } catch {
                let error = error as? BridgeError ?? BridgeError(message: "\(error)")
                failures.append("step \(index + 1) (\(step[0])): \(error.message)")
                if !options.has("--continue-on-error") {
                    throw BridgeError(message: "\(failures[0]); \(index) of \(steps.count) steps ran before it", delivery: index == 0 ? error.delivery : .uncertain)
                }
            }
        }
        guard failures.isEmpty else { throw BridgeError(message: failures.joined(separator: "; "), delivery: .uncertain) }
        return ["outcome": "completed", "steps": steps.count] as [String: Any]

    default:
        throw BridgeError(message: "\(command) is not a simulator command")
    }
}

// MARK: - Options

struct Options {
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

    func number(_ name: String, _ range: ClosedRange<Double> = 0...10_000, or fallback: Double? = nil) throws -> Double {
        if self[name] == nil, let fallback { return fallback }
        guard let number = Double(try text(name)), range.contains(number) else {
            throw BridgeError(message: "\(name) must be a number from \(range.lowerBound) to \(range.upperBound)")
        }
        return number
    }

    func point(_ x: String, _ y: String) throws -> CGPoint { CGPoint(x: try number(x), y: try number(y)) }
}

/// "x,y"
private func pair(_ text: String) throws -> CGPoint {
    let parts = text.split(separator: ",", omittingEmptySubsequences: false).map { Double($0.trimmingCharacters(in: .whitespaces)) ?? .nan }
    guard parts.count == 2, parts.allSatisfy(\.isFinite) else { throw BridgeError(message: "\(text) is not a point; write x,y") }
    return CGPoint(x: parts[0], y: parts[1])
}

/// A batch step split as a shell would, with quotes and backslashes.
func words(_ line: String) throws -> [String] {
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

// MARK: - Finding an element

private let actionable: Set<String> = ["AXButton", "AXCell", "AXCheckBox", "AXLink", "AXMenuItem", "AXPopUpButton", "AXRadioButton",
                                       "AXSecureTextField", "AXSegmentedControl", "AXSlider", "AXSwitch", "AXTab", "AXTabBarButton",
                                       "AXTextField", "AXToggle"]

/// The element named by `--id`, `--label` or `--value`, waited for if asked.
private func find(_ options: Options, by names: [String] = ["--id", "--label", "--value"], on device: Device) throws -> Node {
    let given = names.filter(options.has)
    guard given.count == 1 else { throw BridgeError(message: "pass one of \(names)\(names.count == 3 ? ", or -x and -y" : "")") }
    let deadline = uptime() + (try options.number("--wait-timeout", 0...120, or: 0))
    let pause = try options.number("--poll-interval", 0.05...10, or: 0.25)
    while true {
        let nodes = flatten([try Reader(device).tree(Field.table)])
        if let node = try choose(nodes, by: given[0], options.text(given[0]), type: options["--element-type"]) {
            return node
        }
        guard uptime() < deadline else {
            throw BridgeError(message: "no element matches \(given[0]) '\(options[given[0]]!)'; read the screen with describe-ui, and prefer --id")
        }
        usleep(UInt32(pause * 1_000_000))
    }
}

/// The one element that matches: among several, the one switch, or else the one control. A label
/// beside or around a switch means the switch.
func choose(_ nodes: [Node], by name: String, _ value: String, type: String?) throws -> Node? {
    let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let matches = nodes.indices.filter { i in
        let node = nodes[i]
        return (name == "--id" ? node.identifier : name == "--label" ? node.name : node.value) == value
            && (type == nil || node.role == "AX" + type!)
    }
    guard !matches.isEmpty else { return nil }
    var picked = matches
    if name != "--id" {
        let switches = matches.filter { nodes[$0].toggles }, controls = matches.filter { actionable.contains(nodes[$0].role) }
        picked = !switches.isEmpty ? switches : !controls.isEmpty ? controls : matches
    }
    guard picked.count == 1 else {
        throw BridgeError(message: "\(picked.count) elements match \(name) '\(value)'; use --id, --element-type or a point")
    }
    let i = picked[0], node = nodes[i]
    guard node.frame.width > 0, node.frame.height > 0 else { throw BridgeError(message: "the element that matches \(name) '\(value)' has no size on screen") }
    if node.toggles { return node }
    let inside = nodes.filter { $0.path.hasPrefix(node.path + ".") && $0.toggles }
    guard inside.count < 2 else { throw BridgeError(message: "\(inside.count) switches lie inside the element that matches \(name) '\(value)'; name the switch") }
    if let only = inside.first { return only }
    if name == "--label", !actionable.contains(node.role), let parent = nodes.first(where: { $0.children.contains(i) }) {
        let beside = parent.children.filter { nodes[$0].toggles }
        if beside.count == 1 { return nodes[beside[0]] }
    }
    return node
}

// MARK: - Strokes

/// Fingers down, moved along `at` (0 to 1) and lifted.
private func motion(_ moves: Int, taking duration: Double, at: (Double) -> [CGPoint]) -> [Step] {
    [.touch(at(0), down: true)] + (1...moves).flatMap { [.wait(duration / Double(moves)), .touch(at(Double($0) / Double(moves)), down: true)] }
        + [.touch(at(1), down: false)]
}

/// A flick: it rests one interval at the end, or the page would coast on.
private func swipe(from start: CGPoint, to end: CGPoint, every delta: Double, taking duration: Double) throws -> [Step] {
    let distance = hypot(end.x - start.x, end.y - start.y)
    guard distance > 0 else { throw BridgeError(message: "the swipe must end somewhere else") }
    let moves = max(1, Int(distance / delta)), pause = duration / Double(moves + 2)
    return (0...moves + 1).flatMap { move -> [Step] in
        let part = Double(min(move, moves)) / Double(moves)
        return [.touch([CGPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part)], down: true), .wait(pause)]
    } + [.touch([end], down: false)]
}

/// One finger through every point at one speed, resting at both ends.
private func stroke(_ points: [CGPoint], taking duration: Double, moves: Int, hold: Double) -> [Step] {
    let lengths = zip(points, points.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }, total = lengths.reduce(0, +)
    var steps: [Step] = [.touch([points[0]], down: true), .wait(hold)]
    for (i, length) in lengths.enumerated() where length > 0 {
        let share = length / total, count = max(1, Int((Double(moves) * share).rounded()))
        for move in 1...count {
            let part = Double(move) / Double(count), (a, b) = (points[i], points[i + 1])
            steps += [.wait(duration * share / Double(count)), .touch([CGPoint(x: a.x + (b.x - a.x) * part, y: a.y + (b.y - a.y) * part)], down: true)]
        }
    }
    return steps + [.wait(0.05), .touch([points[points.count - 1]], down: false)]
}

private func gesture(_ name: String, _ options: Options, on screen: CGSize) throws -> [Step] {
    let (w, h) = (Double(screen.width), Double(screen.height))
    if name == "pinch" || name == "rotate" {
        let centre = CGPoint(x: try options.number("-x", or: w / 2), y: try options.number("-y", or: h / 2))
        let scale = name == "pinch" ? try options.number("--scale", 0.01...100) : 1
        let turn = name == "rotate" ? try options.number("--degrees", -360...360) * .pi / 180 : 0
        let radius = try options.number("--radius", 1...2000, or: min(min(w, h) / 4, (min(w, h) / 2 - 16) / max(scale, 1)))
        let length = max(abs(radius * scale - radius), abs(turn) * radius)
        return motion(max(2, Int(length / (try options.number("--delta", 0.1...200, or: 5)))), taking: try options.number("--duration", 0.01...10, or: 0.6)) { part in
            let r = radius * (1 + (scale - 1) * part), (dx, dy) = (r * cos(turn * part), r * sin(turn * part))
            return [CGPoint(x: centre.x - dx, y: centre.y - dy), CGPoint(x: centre.x + dx, y: centre.y + dy)]
        }
    }
    let vertical = name == "scroll-up" || name == "scroll-down"
    let half = (options.has("--distance") ? try options.number("--distance", 0.05...0.95) * (vertical ? h : w) : 200) / 2
    let inset = try options.number("--edge-inset", 0.1...500, or: 20)
    let ends: [String: (Double, Double, Double, Double)] = [
        "scroll-up": (w / 2, h / 2 + half, w / 2, h / 2 - half), "scroll-down": (w / 2, h / 2 - half, w / 2, h / 2 + half),
        "scroll-left": (w / 2 + half, h / 2, w / 2 - half, h / 2), "scroll-right": (w / 2 - half, h / 2, w / 2 + half, h / 2),
        "swipe-from-left-edge": (inset, h / 2, w - 20, h / 2), "swipe-from-right-edge": (w - inset, h / 2, 20, h / 2),
        "swipe-from-top-edge": (w / 2, inset, w / 2, h - 20), "swipe-from-bottom-edge": (w / 2, h - inset, w / 2, 20),
        "swipe-from-top-right-corner": (w - 30, inset, w - 30, h / 2),
    ]
    guard let (x1, y1, x2, y2) = ends[name] else { throw BridgeError(message: "\(name) is not a gesture; use pinch, rotate or one of \(ends.keys.sorted())") }
    let scrolls = name.hasPrefix("scroll")
    return try swipe(from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2), every: options.number("--delta", 0.1...200, or: scrolls ? 25 : 50),
                     taking: options.number("--duration", 0.01...10, or: scrolls ? 0.5 : 0.3))
}

// MARK: - Keys

/// US-layout characters by HID usage, starting at the given code: plain, then with Shift.
private let layout: [(first: Int, plain: String, shifted: String)] = [
    (4, "abcdefghijklmnopqrstuvwxyz", "ABCDEFGHIJKLMNOPQRSTUVWXYZ"), (30, "1234567890\n", "!@#$%^&*()"),
    (43, "\t -=[]\\", "\0\0_+{}|"), (51, ";'`,./", ":\"~<>?"),
]

/// The keys that type a text; all of it is checked before any is pressed.
func typing(_ text: String) throws -> [Step] {
    try text.flatMap { character -> [Step] in
        for (first, plain, shifted) in layout {
            for (keys, shift) in [(plain, false), (shifted, true)] {
                guard character != "\0", let index = keys.firstIndex(of: character) else { continue }
                let code = first + keys.distance(from: keys.startIndex, to: index)
                let press: [Step] = [.key(code, down: true), .key(code, down: false)]
                return shift ? [.key(225, down: true)] + press + [.key(225, down: false)] : press
            }
        }
        throw BridgeError(message: "\(quote(String(character))) is not on the US keyboard, so it cannot be typed; nothing was typed")
    }
}

private func code(_ text: String) throws -> Int {
    guard let code = Int(text.trimmingCharacters(in: .whitespaces)), (0...255).contains(code) else {
        throw BridgeError(message: "\(text) is not a HID keycode from 0 to 255")
    }
    return code
}

private func codes(_ options: Options, _ name: String, most: Int) throws -> [Int] {
    let codes = try options.text(name).split(separator: ",").map { try code(String($0)) }
    guard (1...most).contains(codes.count) else { throw BridgeError(message: "\(name) takes 1 to \(most) keycodes") }
    return codes
}

// MARK: - Folding and turning

private func posture(_ degrees: Double) -> [String: Any] {
    ["degrees": degrees, "mechanicalDegrees": degrees,
     "posture": degrees <= 0.5 ? "closed" : degrees >= 179.5 ? "open" : "partiallyOpen"]
}

/// Move the hinge, wait until it is there, then until the displays have followed.
///
/// Once another display is in use, SpringBoard changes its fold animation at the next change of
/// pose. If that is a turn, the turn can get lost, however long one waits before it (iOS 27.1). So
/// opening and closing end with a fifth of a degree there and back, which uses that change up.
private func fold(_ device: Device, from before: Display, to degrees: Double, within tolerance: Double, by limit: Double) throws -> (degrees: Double, active: Display) {
    func move(to degrees: Double, within tolerance: Double) throws -> Double {
        try device.control("hinge-slider-control", type: "range", value: degrees)
        return try sent {
            let deadline = uptime() + limit
            var now = try device.hinge()
            while abs(now - degrees) > tolerance {
                guard uptime() < deadline else { throw BridgeError(message: "the hinge did not reach \(degrees) degrees") }
                now = try device.hinge()
            }
            return now
        }
    }
    var now = try move(to: degrees, within: tolerance)
    return try sent {
        // The display being left stays lit for 3 s after closing; there is no need to wait for that here.
        if try steady(device, by: uptime() + limit, for: 1, whileLit: true, { _ in true }).id != before.id {
            _ = try move(to: degrees < 90 ? degrees + 0.2 : degrees - 0.2, within: 0.05)
            now = try move(to: degrees, within: 0.05)
        }
        return (now, try steady(device, by: uptime() + limit) { _ in true })
    }
}

/// What fails after input has gone out cannot say that nothing was sent.
private func sent<T>(_ read: () throws -> T) throws -> T {
    do { return try read() } catch let error as BridgeError where error.delivery == .uncertain { throw error } catch {
        throw BridgeError(message: "the input was sent; then \((error as? BridgeError)?.message ?? "\(error)")", delivery: .uncertain)
    }
}

/// Turn the device a quarter, as Device Hub's own control does, and wait until iOS has turned.
private func rotate(_ device: Device, right: Bool, by limit: Double) throws -> (before: Display, after: Display) {
    let (before, others) = try device.screen()
    guard !others.isEmpty else { throw BridgeError(message: "only a folding iPhone can be turned this way") }
    // The outer panel is never upside down. The inner panel's zero lies a quarter turn from the device's.
    let inner = !before.primary, turns = inner ? [0, 90, 180, 270] : [0, 90, 270]
    guard let now = turns.firstIndex(of: before.rotation) else { throw BridgeError(message: "the screen is upside down; it cannot be turned from there") }
    let wanted = turns[(now + (right ? 1 : turns.count - 1)) % turns.count]
    let held = [0: "portrait", 90: "landscape-right", 180: "pud", 270: "landscape-left"][(wanted + (inner ? 270 : 0)) % 360]!
    try device.control("orientation-picker-control", type: "enum", value: held)
    return (before, try sent { try steady(device, by: uptime() + limit) { $0.id == before.id && $0.rotation == wanted } })
}

/// The active display once it is the wanted one and has stayed the same for a moment.
private func steady(_ device: Device, by deadline: TimeInterval, for moment: TimeInterval = 0.5, whileLit: Bool = false, _ wanted: (Display) -> Bool) throws -> Display {
    var last: Display?, since = uptime()
    while uptime() < deadline {
        let (now, others) = try device.screen(within: max(1, deadline - uptime()), whileLit: whileLit)
        if now != last { (last, since) = (now, uptime()) }
        // With another display still lit, the answer itself has waited for 5 s without a change.
        if wanted(now), uptime() - since > moment || !whileLit && others.contains(where: \.lit) { return now }
        usleep(100_000)
    }
    throw BridgeError(message: "the screen did not follow within the time given; the app in front may not support that orientation")
}

extension Display {
    fileprivate func report(folds: Bool, active: Bool) -> [String: Any] {
        var out: [String: Any] = ["id": Int(id), "uuid": uuid, "width": Int(size.width), "height": Int(size.height), "scale": Int(scale),
                                  "state": lit ? "on" : "off", "role": !folds ? "main" : primary ? "outer" : "inner"]
        if active {
            out["rotation"] = rotation
            out["orientation"] = size.width > size.height ? "landscape" : "portrait"
        }
        return out
    }
}
