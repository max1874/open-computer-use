// Apps inside an iOS Simulator. The app there is iOS, not a Mac app: Device Hub
// mirrors part of its screen into the Mac accessibility tree, and pressing an iOS
// menu button there opens the menu while its items ignore AXPress (measured
// 2026-12-01). This route reads the simulator's own tree and sends touches and keys
// into the simulator instead, so no Mac window, pointer or activation is involved.
//
// `observe` and `act` give the simulated screen the same table and outcome
// contract as a Mac window: the tree becomes Elements, identity is proved on the
// same census rules, and a chosen element is tapped at the centre of the frame it
// has in the tree the choice was checked against. Any other command is one of a
// closed list, in Commands.swift.

import AppKit
import Core
import CryptoKit
import Foundation

/// Commands that only look. One of them may run beside one input, so a held drag can be photographed.
let reading: Set<String> = ["observe", "describe-ui", "displays", "screenshot"]

/// `<device> observe [--text]`, `<device> act <fingerprint> <operation> [target] [--text T]`,
/// or `<device> <command> [arguments]`.
package func simulator(_ arguments: [String]) -> Int32 {
    guard arguments.count >= 2 else {
        return refuse("usage: sim <device> observe | act <fingerprint> <operation> [target] | <\(commands.joined(separator: "|"))> ...")
    }
    let (device, command, rest) = (arguments[0], arguments[1], Array(arguments.dropFirst(2)))
    guard !rest.contains("--udid") else { return refuse("name the simulator once, before the command; do not pass --udid") }
    guard (["observe", "act"] + commands).contains(command) else {
        return refuse("\(command) is not a simulator command; use observe, act or one of \(commands)")
    }
    do {
        // Leased as it was named before Xcode is asked about it, so a pile of refused commands stays
        // cheap; then as the UDID, so two names for one simulator share a lease.
        let reads = reading.contains(command) || (command == "hinge" && rest.first == "read")
        let kinds = command == "act" ? ["input", "read"] : [reads ? "read" : "input"]
        var leases: [Int32] = []
        defer { leases.forEach { close($0) } }
        for kind in kinds { leases.append(try lease(device, kind)) }
        let simulator = try booted(device)
        if simulator.udid != device { for kind in kinds { leases.append(try lease(simulator.udid, kind)) } }
        switch command {
        case "observe":
            let screen = try describe(simulator, named: device)
            show(screen.header, screen.table, text: rest.contains("--text") ? screen.text : nil)
            return 0
        case "act":
            return try act(simulator, named: device, rest)
        default:
            return run(command, rest, on: simulator)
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
func booted(_ device: String) throws -> Device {
    let devices = try Device.booted()
    let matches = devices.filter { [$0.name, $0.udid].contains(device) }
    guard matches.count == 1 else {
        throw BridgeError(message: "\(matches.count) booted simulators match '\(device)'; booted: \(devices.map(\.name).sorted()). "
                          + "Pass the UDID when two share a name; boot one only if the task owns it.")
    }
    return matches[0]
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
    /// iOS 26 reports a switch as a check box whose subrole says switch.
    let toggles: Bool
    let frame: CGRect
    let pid: Int
    var children: [Int] = []

    /// Where a finger works it. A row that carries a switch's label has the switch at its end.
    var centre: CGPoint {
        CGPoint(x: toggles && frame.width > 100 ? frame.maxX - 31 : frame.midX, y: frame.midY)
    }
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

/// Flatten the tree, depth first, each node knowing its children's positions.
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
                toggles: ["AXSwitch", "AXToggle"].contains { [text("role"), text("subrole")].contains($0) },
                frame: CGRect(x: number("x"), y: number("y"), width: number("width"), height: number("height")),
                pid: (item["pid"] as? NSNumber)?.intValue ?? 0)
}

/// What a touch at this point would land on. The tree is the app's
/// own; a system sheet in another process (the photo picker, an alert) can cover
/// it without appearing there, and an open menu covers what lies beneath it.
func hit(_ device: Device, _ point: CGPoint) throws -> Node? {
    try Reader(device).hit(point, Field.table, deep: false).map { node($0, "") }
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

/// Elements on the same census rules as a Mac window. iOS reports a missing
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

func describe(_ device: Device, named name: String) throws -> Screen {
    var nodes = flatten([try Reader(device).tree(Field.table)])
    nameUnnamed(&nodes)
    let published = elements(nodes)
    let screen = nodes.first?.frame ?? .zero
    let text = nodes.filter { ["AXStaticText", "AXHeading"].contains($0.role) && $0.frame.intersects(screen) }
        .map { $0.value.isEmpty ? $0.name : $0.value }.filter { !$0.isEmpty }.joined(separator: "\n")
    // The centre of the screen belongs to the app unless something from outside it covers the app.
    let cover = try hit(device, CGPoint(x: screen.midX, y: screen.midY)).flatMap { hit in
        nodes.contains(where: { $0.pid == hit.pid }) ? nil : hit
    }
    // Which nodes are published under which reference is state too: a scroll that brings
    // other controls on screen leaves every node's text alone but moves `e1` to another one.
    let material = ([device.udid, cover.map { "\($0.pid)|\($0.role)|\($0.name)" } ?? ""]
        + nodes.map { "\($0.role)|\($0.identifier)|\($0.name)|\($0.value)|\($0.enabled)" }
        + published.map { "\($0.index)=\($0.path)" }).joined(separator: "\u{2}")
    let fingerprint = SHA256.hash(data: Data(material.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    let root = nodes.first(where: { $0.role == "AXApplication" })
    var header: JSON = ["app": root?.name ?? "", "device": name, "fingerprint": String(fingerprint.prefix(12))]
    if let cover {
        let name = cover.name.isEmpty ? "" : " \(quote(cover.name))"
        header["covered"] = "\(cover.role.dropFirst(2))\(name) from another process is in front of this app; "
            + "this table is what lies beneath it"
    }
    return Screen(header: header, pid: root?.pid ?? 0, nodes: nodes, elements: published, table: actionSpace(published, controls: ["WAIT"]), text: text,
                  fingerprint: fingerprint)
}

// MARK: - Acting

func act(_ device: Device, named name: String, _ arguments: [String]) throws -> Int32 {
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
    let screen = try describe(device, named: name)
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
            let after = try describe(device, named: name)
            show(after.header, after.table)
        } catch {
            emit(["unobserved": (error as? BridgeError)?.message ?? "\(error)"])
        }
        return 0
    }
    // The element's frame in the tree the fingerprint was just checked against.
    guard let target = screen.elements.first(where: { $0.path == action.path }),
          let node = screen.nodes.first(where: { $0.path == action.path }) else {
        return refuse("the target is not on this screen")
    }
    let typing = textOperations.contains(action.operation) ? text : nil
    // Ready to touch before asking, so that little can come between the answer and the touch.
    let display = try device.screen().active
    _ = try device.hand()
    let landing = try hit(device, node.centre)
    guard let landing, landing.pid == screen.pid, lands(landing, on: target, in: screen) else {
        let found = landing.map { "\($0.role.dropFirst(2)) \(quote($0.name))" } ?? "nothing readable"
        _ = refuse("\(action.label) is covered by \(found); nothing was sent. Close what covers it first.")
        show(screen.header, screen.table)
        return 1
    }
    let before = frontmost()
    var result = deliver(device, to: node, on: display, typing: typing).map {
        $0.merging(["detail": target.label.isEmpty ? target.role : target.label,
                    "took_focus": tookFocus(before, frontmost())]) { _, new in new }
    }
    let after = Result { try settled(device, named: name) }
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
/// listed control (a labelled switch may hold a bare one), or on a wrapper with exactly its frame (a pop-up button around its own
/// button); never on something else that happens to lie within its frame (an open menu
/// over a large field, a button inside a cell).
func lands(_ landing: Node, on target: Element, in screen: Screen) -> Bool {
    func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5 && abs(a.width - b.width) < 0.5
            && abs(a.height - b.height) < 0.5
    }
    let toggles = screen.nodes.filter(\.toggles)
    let bare = toggles.contains { $0.path == target.path } ? toggles.filter {
        ["", target.label].contains($0.name) && ["", target.identifier].contains($0.identifier)
    }.map(\.path) : []
    let others = Set(screen.elements.map(\.path)).subtracting([target.path] + bare)
    return screen.nodes.contains { node in
        let inside = node.path == target.path || node.path.hasPrefix(target.path + ".") && !others.contains(node.path)
        let wrapper = target.path.hasPrefix(node.path + ".") && same(node.frame, target.frame)
        return (inside || wrapper) && node.role == landing.role && node.pid == landing.pid && same(node.frame, landing.frame)
    }
}

/// The screen once iOS has finished animating: two reads in a row agree, or the last of five.
func settled(_ device: Device, named name: String) throws -> Screen {
    var screen = try describe(device, named: name)
    for _ in 0..<4 {
        usleep(250_000)
        let next = try describe(device, named: name)
        if next.fingerprint == screen.fingerprint { return next }
        screen = next
    }
    return screen
}

/// Tap the element and, for text, type it into the field the tap focused. The text is checked
/// before the tap; once that has gone out, the hand reports any failure as uncertain.
func deliver(_ device: Device, to node: Node, on display: Display, typing text: String?) -> Result<[String: Any], BridgeError> {
    do {
        let keys = try text.map(typing)
        var steps: [Step] = [.touch([node.centre], down: true), .wait(0.1), .touch([node.centre], down: false)]
        if let keys {
            // The keyboard comes up before keys reach the field. The tap left the cursor where it
            // landed; Command-Down moves it to the end of the text.
            steps += [.wait(0.3), .key(227, down: true), .key(81, down: true), .key(81, down: false), .key(227, down: false)] + keys
        }
        try device.hand().play(steps, on: display)
        return .success(["mechanism": keys == nil ? "tap" : "tap, then type at the end"])
    } catch {
        return .failure(error as? BridgeError ?? BridgeError(message: "\(error)"))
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

func process(_ executable: String, _ arguments: [String]) throws -> (status: Int32, error: String) {
    let child = Process(), error = Pipe()
    child.executableURL = URL(fileURLWithPath: executable)
    child.arguments = arguments
    child.standardOutput = FileHandle.nullDevice
    child.standardError = error
    try child.run()
    let limit = DispatchWorkItem { kill(child.processIdentifier, SIGKILL) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: limit)
    defer { limit.cancel() }
    let message = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    child.waitUntilExit()
    return (child.terminationStatus, message.trimmingCharacters(in: .whitespacesAndNewlines))
}
