// The observed action table, shared by every executor: what the caller is shown
// and may choose from. Mac windows (Bridge) and simulated iOS screens (Simulator)
// both publish Elements; this file turns them into the indexed table, the targets
// each operation may use, and the one action a caller's choice resolves to.

import CoreGraphics

package struct Option {
    package let index: String
    package let label: String
    package let child: Int

    package init(index: String, label: String, child: Int) {
        self.index = index
        self.label = label
        self.child = child
    }
}

package struct Element {
    package var index: String
    package var path: String
    package var role: String
    package var identifier: String
    package var label: String
    package var value: String
    package var enabled: Bool
    package var secure: Bool
    package var checked: Bool?
    package var selected: Bool?
    package var frame: CGRect
    package var operations: [String]
    package var options: [Option]
    package var window: String
    package var identityProven: Bool
    package var subtreeTruncated: Bool
    package var selection: [Int]?

    package init(index: String, path: String, role: String, identifier: String = "", label: String,
                 value: String = "", enabled: Bool = true, secure: Bool = false, checked: Bool? = nil, selected: Bool? = nil,
                 frame: CGRect, operations: [String], options: [Option] = [], window: String = "",
                 identityProven: Bool = true, subtreeTruncated: Bool = false, selection: [Int]? = nil) {
        self.index = index
        self.path = path
        self.role = role
        self.identifier = identifier
        self.label = label
        self.value = value
        self.enabled = enabled
        self.secure = secure
        self.checked = checked
        self.selected = selected
        self.frame = frame
        self.operations = operations
        self.options = options
        self.window = window
        self.identityProven = identityProven
        self.subtreeTruncated = subtreeTruncated
        self.selection = selection
    }
}

package struct MenuEntry {
    package let index: String
    package let path: String
    package let label: String

    package init(index: String, path: String, label: String) {
        self.index = index
        self.path = path
        self.label = label
    }
}

/// One chosen operation, carrying the identity that must still hold when it runs.
package struct Action {
    package let operation: String
    package var op: String
    package var label: String
    package var path: String?
    package var expect = ""
    package var expectRole = ""
    package var expectID = ""
    package var secure: Bool?
    package var menu: String?
    package var option: Option?
    package var key: String?
    package var start: Int?
    package var length: Int?
}

package let controls: [String: Action] = [
    "PRESS_RETURN": Action(operation: "PRESS_RETURN", op: "KEY", label: "PRESS_RETURN", key: "return"),
    "PRESS_ESCAPE": Action(operation: "PRESS_ESCAPE", op: "KEY", label: "PRESS_ESCAPE", key: "esc"),
    "WAIT": Action(operation: "WAIT", op: "WAIT", label: "WAIT"),
]

package let targeted: Set<String> = ["SCROLL_UP", "SCROLL_DOWN", "PRESS", "TYPE_TEXT", "PASTE_TEXT", "SELECT_TEXT",
                                      "KEY_CHORD", "SELECT", "MENU", "CLICK"]

package let editingKeys = ["cmd+a", "cmd+c", "cmd+x", "cmd+v", "cmd+z", "cmd+shift+z", "cmd+left", "cmd+right",
                           "left", "right", "up", "down", "shift+left", "shift+right", "alt+left", "alt+right",
                           "shift+alt+left", "shift+alt+right", "delete", "forwarddelete", "tab", "shift+tab",
                           "return", "escape"]

package struct Table {
    /// What the caller is shown, one line per element.
    package var rows: [JSON] = []
    /// Operation → reference → the action it runs.
    package var targets: [String: [String: Action]] = [:]
    package var controls: [String: Action]
}

/// Paths of icons that only repeat the label sitting next to them.
///
/// A sidebar entry is an icon and a word, and the tree publishes both, so the
/// table offered "搜索" twice. Only a picture that shares a line and a name with
/// its own caption is dropped: three elements reading 陈奕迅 in one window are
/// three different songs in three places, so the test is geometric — same label,
/// overlapping vertical band, horizontally within `gap` points.
func icons(_ candidates: [Element], gap: CGFloat = 16) -> Set<String> {
    let text = candidates.filter { $0.role == "AXStaticText" && !$0.label.isEmpty }
    var out: Set<String> = []
    for candidate in candidates where candidate.role == "AXImage" && !candidate.label.isEmpty {
        let a = candidate.frame
        if text.contains(where: { other in
            let b = other.frame
            return other.label == candidate.label && a.minY < b.maxY && b.minY < a.maxY
                && min(abs(b.minX - a.maxX), abs(a.minX - b.maxX)) <= gap
        }) { out.insert(candidate.path) }
    }
    return out
}

/// Paths of the unnamed elements that exist only to contain another one.
///
/// A Chromium interface is nested anonymous containers, each reported as a
/// pressable group with no name: Lark offered 143 elements of which 121 were
/// these. A container is dropped when something else in the table sits inside
/// it and it has no name of its own or the same name as the thing inside it.
/// A group with no name and no words under it is dropped outright; an unnamed
/// *button* is kept, because that is an icon-only control nothing else reaches.
func scaffolding(_ candidates: [Element]) -> Set<String> {
    var drop = Set(candidates.filter { $0.role == "AXGroup" && $0.label.isEmpty && $0.value.isEmpty }.map(\.path))
    for candidate in candidates where candidate.role != "AXScrollArea" {  // its scroll action is the container's
        let inside = candidates.filter { $0.path.hasPrefix(candidate.path + ".") }
        if !inside.isEmpty, candidate.label.isEmpty || inside.contains(where: { $0.label == candidate.label }) {
            drop.insert(candidate.path)
        }
    }
    return drop
}

/// One index per element; each operation carries only the targets it can use.
package func actionSpace(_ elements: [Element], menus: [MenuEntry] = [], backgroundClicks: Set<String> = [],
                         windows: Int = 1, controls offered: [String] = Array(controls.keys)) -> Table {
    let candidates = elements.compactMap { source -> Element? in
        var source = source
        source.operations = (source.identityProven ? source.operations : []).filter {
            targeted.contains($0) && ($0 != "CLICK" || backgroundClicks.contains(source.index))
        }
        return !source.operations.isEmpty || source.role == "AXTextArea" || !source.identityProven ? source : nil
    }
    let wrappers = scaffolding(candidates).union(icons(candidates))
    var table = Table(controls: controls.filter { offered.contains($0.key) })
    for source in candidates where !wrappers.contains(source.path) {
        // References must not look like numeric control labels (Calculator digits).
        let index = "e" + source.index
        let role = source.role.hasPrefix("AX") ? String(source.role.dropFirst(2)) : source.role
        let name = source.label.isEmpty ? role : source.label
        var operations = source.operations
        var options: JSON?
        let identity = Action(operation: "", op: "", label: name, expect: source.label.isEmpty ? source.role : source.label,
                              expectRole: source.role, expectID: source.identifier, secure: source.secure)
        for operation in source.operations {
            if operation == "SELECT" {
                guard !source.options.isEmpty else { operations.removeAll { $0 == "SELECT" }; continue }
                var shown = JSON()
                for option in source.options {
                    var action = identity.with(operation: "SELECT", label: "\(name) → \(option.label)")
                    action.path = source.path
                    action.option = option
                    table.targets["SELECT", default: [:]]["e" + option.index] = action
                    shown["e" + option.index] = option.label
                }
                options = shown
            } else {
                var action = identity.with(operation: operation, label: name)
                action.path = source.path
                table.targets[operation, default: [:]][index] = action
            }
        }
        // No invented label: a hundred anonymous containers all called "Group"
        // read as a table of real choices and are not one.
        var row: JSON = ["index": index, "role": role]
        if !source.label.isEmpty { row["label"] = source.label }
        if source.secure { row["secure"] = true }
        if windows > 1, !source.window.isEmpty { row["window"] = source.window }
        if !source.identityProven { row["identity_proven"] = false }
        if source.subtreeTruncated { row["subtree_truncated"] = true }
        row["operations"] = operations
        // `checked` is about the control's own state, so false is news; `selected` false says nothing.
        if !source.value.isEmpty { row["value"] = source.value }
        if let checked = source.checked { row["checked"] = checked }
        if source.selected == true { row["selected"] = true }
        if let selection = source.selection { row["selection"] = selection }
        if let options { row["options"] = options }
        table.rows.append(row)
    }
    for item in menus {
        table.targets["MENU", default: [:]][item.index] = Action(operation: "MENU", op: "MENU", label: item.label,
                                                                 menu: item.path)
    }
    return table
}

extension Action {
    func with(operation: String, label: String) -> Action {
        Action(operation: operation, op: operation, label: label, path: path, expect: expect,
               expectRole: expectRole, expectID: expectID, secure: secure)
    }
}

/// What the caller named, built only from what this observation offers.
package struct Choice {
    package var operation: String
    package var target: String?
    package var text: String?
    package var key: String?
    package var start: Int?
    package var length: Int?

    package init(operation: String, target: String? = nil, text: String? = nil, key: String? = nil,
                 start: Int? = nil, length: Int? = nil) {
        self.operation = operation
        self.target = target
        self.text = text
        self.key = key
        self.start = start
        self.length = length
    }
}

package let textOperations: Set<String> = ["TYPE_TEXT", "PASTE_TEXT"]

package func resolve(_ table: Table, _ choice: Choice) throws -> Action {
    let operation = choice.operation
    if let control = table.controls[operation] { return control }
    guard let offered = table.targets[operation] else {
        throw BridgeError(message: "\(operation) is not offered on this window")
    }
    guard let target = choice.target, var action = offered[target] else {
        throw BridgeError(message: "\(operation) target \(choice.target.map { "'\($0)'" } ?? "None") is not offered; "
                          + "offered: \(offered.keys.sorted())")
    }
    if operation == "KEY_CHORD" {
        guard let key = choice.key, editingKeys.contains(key) else {
            throw BridgeError(message: "KEY_CHORD needs --key, one of \(editingKeys)")
        }
        action.key = key
    }
    if operation == "SELECT_TEXT" {
        guard let start = choice.start, let length = choice.length else {
            throw BridgeError(message: "SELECT_TEXT needs --start and --length (UTF-16 offsets)")
        }
        action.start = start
        action.length = length
    }
    if textOperations.contains(operation), choice.text == nil {
        throw BridgeError(message: "\(operation) needs --text")
    }
    return action
}

/// Print one observation: the header, one line per element, one per menu
/// command, then the visible text when asked for.
package func show(_ header: JSON, _ table: Table, menus: [MenuEntry] = [], text: String? = nil) {
    var header = header
    header["controls"] = table.controls.keys.sorted()
    emit(header)
    table.rows.forEach(emit)
    for item in menus { emit(["index": item.index, "menu": item.label]) }
    if let text, !text.isEmpty { print(text) }
}
