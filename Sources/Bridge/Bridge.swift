// The background executor: one atomic accessibility snapshot, one guarded
// execution. This is the desktop counterpart of a DOM snapshot: it turns a macOS
// app into an indexed table of elements and the operations each one actually
// supports, and it executes a chosen operation by path. It has no activation,
// pointer or screenshot path, and this module cannot reach the one that does.
//
// Accessibility helpers follow `cu` (Max's computer-use skill), MIT.

import AppKit
import ApplicationServices
import Carbon
import Core
import CryptoKit
import Foundation

// MARK: - Accessibility primitives

// System-wide means this helper process, not the user's other AX clients.
let axReadTimeout: Float = 0.25
let axWriteTimeout: Float = 1.0
var axReadFailure: AXError?

func recordRead(_ result: AXError) {
    if result == .cannotComplete || result == .apiDisabled || result == .failure {
        axReadFailure = result
    }
}

func requireReadable() throws {
    if let error = axReadFailure {
        throw BridgeError(message: "accessibility read failed: \(describe(error)); observe again")
    }
}

func secureField(_ element: AXUIElement) -> Bool { isSecure(metadata(element)) }

func isSecure(_ node: NodeAttributes) -> Bool {
    let role = node.values[kAXRoleAttribute] as? String ?? ""
    return node.values[kAXSubroleAttribute] as? String == "AXSecureTextField" || role == "AXSecureTextField"
        || node.values["AXProtectedContent"] as? Bool == true
        || (editableRoles.contains(role) && node.unreadSubrole)
}

let metadataAttributes = [kAXRoleAttribute, kAXSubroleAttribute, "AXProtectedContent",
    kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXTitleUIElementAttribute,
    kAXPlaceholderValueAttribute, "AXHelp", kAXPositionAttribute, kAXSizeAttribute,
    kAXEnabledAttribute, kAXFocusedAttribute, kAXSelectedAttribute, kAXChildrenAttribute]
/// Metadata some apps answer with a failure for a healthy control (SwiftUI toolbar
/// buttons have no readable subrole). It stays unknown instead of failing the read.
let optionalMetadata: Set<String> = [kAXIdentifierAttribute, kAXSubroleAttribute, kAXTitleUIElementAttribute, kAXDescriptionAttribute]

struct NodeAttributes {
    var values: [String: Any] = [:]
    var unreadSubrole = false
    var unreadName = false
    var unreadIdentifier = false
}
/// What the census read, kept until the first input is sent. The operation runs on the
/// same answers its target was offered on; every read after the input asks the app again.
var census: [AXUIElement: NodeAttributes]?

/// The only reader of metadata, so observing and acting cannot judge a control differently.
func metadata(_ element: AXUIElement) -> NodeAttributes {
    if let known = census?[element] { return known }
    var node = NodeAttributes()
    guard axReadFailure == nil else { return node }
    // SwiftUI can answer attributes absent from CopyAttributeNames (Calculator's digit labels).
    var result: CFArray?
    recordRead(AXUIElementCopyMultipleAttributeValues(element, metadataAttributes as CFArray, [], &result))
    var unknown: Set<String> = []
    for (key, value) in zip(metadataAttributes, result as? [Any] ?? []) {
        if CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
            var error = AXError.success
            AXValueGetValue(value as! AXValue, .axError, &error)
            if error == .failure, optionalMetadata.contains(key) { unknown.insert(key) } else { recordRead(error) }
        } else {
            node.values[key] = value
        }
    }
    func named(_ key: String) -> Bool {
        !(node.values[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    let hasTitle = named(kAXTitleAttribute) || subroleNames[node.values[kAXSubroleAttribute] as? String ?? ""] != nil
    node.unreadSubrole = unknown.contains(kAXSubroleAttribute)
    node.unreadName = !hasTitle && (unknown.contains(kAXDescriptionAttribute)
        || (unknown.contains(kAXTitleUIElementAttribute) && !named(kAXDescriptionAttribute)))
    node.unreadIdentifier = unknown.contains(kAXIdentifierAttribute)
    census?[element] = node
    return node
}

func attr(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    guard axReadFailure == nil else { return nil }
    if metadataAttributes.contains(name) { return metadata(element).values[name] as CFTypeRef? }
    if let known = census?[element]?.values[name] { return known as CFTypeRef }
    // Values are read only once the secure metadata has cleared them.
    if name == kAXValueAttribute {
        let node = metadata(element)
        if isSecure(node) {
            // After the input, a field that no longer says what it is counts as unread, not as empty.
            if census == nil, node.unreadSubrole { recordRead(.failure) }
            return nil
        }
    }
    guard axReadFailure == nil else { return nil }
    var value: CFTypeRef?
    recordRead(AXUIElementCopyAttributeValue(element, name as CFString, &value))
    if let value { census?[element]?.values[name] = value }
    return value
}

func string(_ element: AXUIElement, _ name: String) -> String {
    guard let value = attr(element, name) else { return "" }
    if let text = value as? String { return text }
    if let number = value as? NSNumber { return number.stringValue }
    if let url = value as? URL { return url.absoluteString }
    return ""
}

func bool(_ element: AXUIElement, _ name: String) -> Bool? {
    attr(element, name) as? Bool
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    (attr(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func actionNames(_ element: AXUIElement) -> [String] {
    guard axReadFailure == nil else { return [] }
    var names: CFArray?
    recordRead(AXUIElementCopyActionNames(element, &names))
    return (names as? [String]) ?? []
}

func frame(_ element: AXUIElement) -> CGRect {
    var point = CGPoint.zero, size = CGSize.zero
    if let value = attr(element, kAXPositionAttribute) { AXValueGetValue(value as! AXValue, .cgPoint, &point) }
    if let value = attr(element, kAXSizeAttribute) { AXValueGetValue(value as! AXValue, .cgSize, &size) }
    return CGRect(origin: point, size: size)
}

func settable(_ element: AXUIElement, _ name: String) -> Bool {
    guard axReadFailure == nil else { return false }
    var flag = DarwinBoolean(false)
    recordRead(AXUIElementIsAttributeSettable(element, name as CFString, &flag))
    return flag.boolValue
}

/// A one-line human description for an outcome.
func describe(_ element: AXUIElement) -> String {
    let role = string(element, kAXRoleAttribute)
    let title = string(element, kAXTitleAttribute)
    let desc = string(element, kAXDescriptionAttribute)
    var value = string(element, kAXValueAttribute)
    if value.count > 60 { value = String(value.prefix(57)) + "..." }
    var parts = [role]
    let label = !title.isEmpty ? title : desc
    if !label.isEmpty { parts.append("\"\(label)\"") }
    if !value.isEmpty, label != value { parts.append("=\"\(value.replacingOccurrences(of: "\n", with: "⏎"))\"") }
    return parts.joined(separator: " ")
}

func screenLocked() -> Bool {
    ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) ?? false
}

/// Which app is active, asked live.
///
/// `NSWorkspace.frontmostApplication` is kept current by notifications, which a
/// command-line process without a run loop never delivers: in a long-lived
/// `serve` it answers with whatever was frontmost at launch. The system-wide
/// accessibility element has no such cache, but it answers with nothing until
/// this process has an accessibility connection, so the window list — which is
/// ordered front to back and caches nothing — is the fallback.
func frontmostPID() -> pid_t {
    // Global focus is diagnostic, not a read from the target's identity census.
    // An unavailable system-wide AX connection must not poison a valid app snapshot.
    var focused: CFTypeRef?
    if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString,
                                    &focused) == .success, let focused {
        var pid: pid_t = 0
        AXUIElementGetPid(focused as! AXUIElement, &pid)
        if pid != 0 { return pid }
    }
    for window in onScreenWindows() where (window[kCGWindowLayer as String] as? Int) == 0 {
        if let pid = window[kCGWindowOwnerPID as String] as? pid_t { return pid }
    }
    return 0
}

func onScreenWindows() -> [[String: Any]] {
    (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
        ?? []
}

func frontmostApp() -> NSRunningApplication? {
    let pid = frontmostPID()
    return pid == 0 ? nil : NSRunningApplication(processIdentifier: pid)
}

// MARK: - Apps

func mutationError(_ result: AXError, _ message: String) -> BridgeError {
    // A timeout can be a modal action that ran but never answered. Never resend it.
    let refused: Set<AXError> = [.actionUnsupported, .attributeUnsupported, .illegalArgument,
                                 .invalidUIElement, .notImplemented, .apiDisabled]
    return BridgeError(message: message, delivery: refused.contains(result) ? .notDelivered : .uncertain)
}

func perform(_ element: AXUIElement, _ action: String) throws {
    try requireReadable()
    try startInput()
    AXUIElementSetMessagingTimeout(element, axWriteTimeout)
    defer { AXUIElementSetMessagingTimeout(element, 0) }
    let result = AXUIElementPerformAction(element, action as CFString)
    if result != .success { throw mutationError(result, "\(action) failed: \(describe(result))") }
}

func setAttribute(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) throws -> AXError {
    try requireReadable()
    try startInput()
    AXUIElementSetMessagingTimeout(element, axWriteTimeout)
    defer { AXUIElementSetMessagingTimeout(element, 0) }
    return AXUIElementSetAttributeValue(element, name as CFString, value)
}

func processInstance(_ pid: pid_t) throws -> String {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_pid == UInt32(pid) else {
        throw BridgeError(message: "stale: the target process identity is unavailable")
    }
    return "\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)"
}

var dispatchProcess: (pid: pid_t, instance: String)?
var dispatchStarted = false

func requireProcess() throws {
    if let target = dispatchProcess {
        guard (try? processInstance(target.pid)) == target.instance else {
            throw BridgeError(message: "stale: the target process restarted",
                              delivery: dispatchStarted ? .uncertain : .notDelivered)
        }
    }
}

/// The last step before any input. What the census read describes the app before it.
func startInput() throws {
    try requireProcess()
    dispatchStarted = true
    census = nil
}

func post(_ event: CGEvent, pid: pid_t) throws {
    try startInput()
    event.postToPid(pid)
}

struct TargetIdentity: Hashable {
    let role: String
    let identifier: String
    let label: String
    var unnamedID: TargetIdentity { TargetIdentity(role: role, identifier: "", label: label) }
}

struct ObservedTarget {
    let element: AXUIElement
    let surface: AXUIElement
    let identity: TargetIdentity
}

func runningApp(_ query: String) throws -> NSRunningApplication {
    let lower = query.lowercased()
    let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    if let pid = Int32(query), let app = apps.first(where: { $0.processIdentifier == pid }) { return app }
    if let app = apps.first(where: {
        $0.localizedName?.lowercased() == lower || $0.bundleIdentifier?.lowercased() == lower
    }) { return app }
    let matches = apps.filter {
        ($0.localizedName ?? "").lowercased().contains(lower) || ($0.bundleIdentifier ?? "").lowercased().contains(lower)
    }
    if matches.count == 1 { return matches[0] }
    if matches.isEmpty { throw BridgeError(message: "no running app matches \"\(query)\"") }
    throw BridgeError(
        message: "\"\(query)\" is ambiguous: "
            + matches.map { "\($0.localizedName ?? "?") (pid \($0.processIdentifier))" }.joined(separator: ", "))
}

func appElement(_ app: NSRunningApplication) -> AXUIElement {
    AXUIElementCreateApplication(app.processIdentifier)
}

/// The element the app itself considers focused, which is not necessarily the
/// one just asked to take focus. Asked live every time: it decides where keys land.
func focusedElement(_ pid: pid_t) -> AXUIElement? {
    guard axReadFailure == nil else { return nil }
    var focused: CFTypeRef?
    recordRead(AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute as CFString, &focused))
    return focused.map { $0 as! AXUIElement }
}

/// What a field holds, with the editor's own scaffolding removed.
///
/// A rich-text composer does not store a plain string. Lark's, a Chromium
/// contenteditable, reports a successful write of "hi" back as
/// "\u{200B}\nhi\u{200B}\n\u{200B}\n\u{200B}" — zero-width spaces holding empty
/// lines open, and the newlines between them. Comparing the raw strings calls
/// that a failed write and refuses to believe text that is plainly in the box.
///
/// Only characters that carry no content are removed: the zero-width family,
/// and whitespace at either end. This is deliberately not a substring test,
/// which would accept a field that truncated "hello world" to "hello".
func withoutScaffolding(_ text: String) -> String {
    let invisible: Set<Character> = ["\u{200B}", "\u{200C}", "\u{200D}", "\u{FEFF}"]
    return String(text.filter { !invisible.contains($0) })
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: - The element table

/// Roles that accept typed text. Treating every text-ish control as editable
/// misclassifies checkboxes and buttons, so the role list decides, not the
/// presence of a settable value.
let editableRoles: Set<String> = [
    kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField", "AXSecureTextField",
]

/// Finder exposes a writable value for its item labels even outside rename
/// mode. AXFilename identifies that surface without banning editable table cells.
func filename(of element: AXUIElement, role: String) -> String {
    guard editableRoles.contains(role), !secureField(element) else { return "" }
    return string(element, "AXFilename").trimmingCharacters(in: .whitespacesAndNewlines)
}

func textEditor(_ element: AXUIElement, role: String, surface: AXUIElement?) -> Bool {
    // Finder's transient rename editor appears in AXWindows as a bare text
    // field, parented directly to the app. It has no proven document window.
    editableRoles.contains(role) && filename(of: element, role: role).isEmpty
        && surface.map { string($0, kAXRoleAttribute) == kAXWindowRole } == true
}

let checkableRoles: Set<String> = [kAXCheckBoxRole, kAXRadioButtonRole, "AXSwitch", kAXMenuItemRole]

/// Roles that carry content and answer to no accessibility action.
///
/// A song in Music is an AXStaticText inside an unnamed AXCell inside an
/// unnamed AXRow. None of the three implements AXPress, so for as long as an
/// element was only worth offering when it had an action, not one song in the
/// library could be named, let alone chosen. The window publishes 14,274 nodes
/// — 3,791 of them named static text — and this reader offered 72.
///
/// Restricting this to *named* elements is what keeps it from being a flood of
/// scaffolding: in that same window every one of the 6,595 cells and 955 rows
/// is anonymous, and drops out on the name test alone. The innermost named node
/// is also the one whose frame is the text, which is where a click should land.
let clickableContentRoles: Set<String> = [kAXStaticTextRole, kAXImageRole]

let containerRoles: Set<String> = [
    kAXGroupRole, kAXSplitGroupRole, kAXScrollAreaRole, kAXToolbarRole, kAXTabGroupRole,
    kAXListRole, kAXOutlineRole, kAXTableRole, kAXWindowRole, kAXApplicationRole, "AXLayoutArea",
]

/// Standard window controls carry a verbose AXHelp ("this button also has an
/// action to zoom…") that would crowd out their actual identity.
let subroleNames: [String: String] = [
    "AXCloseButton": "Close window", "AXMinimizeButton": "Minimize window",
    "AXZoomButton": "Zoom window", "AXFullScreenButton": "Full screen",
    "AXToolbarButton": "Toolbar", "AXSortButton": "Sort",
]

/// The best available name for an element: its own title, its description, the
/// label element pointing at it, or — for a control that carries none — the
/// nearest static text inside it. This covers common labels, not the full
/// accessible-name algorithm.
func label(of element: AXUIElement, role: String) -> String {
    let itemName = filename(of: element, role: role)
    if !itemName.isEmpty { return itemName }
    let subrole = string(element, kAXSubroleAttribute)
    if let name = subroleNames[subrole] { return name }
    for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
        let text = string(element, name).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
    }
    if let titleElement = attr(element, kAXTitleUIElementAttribute) {
        let text = string(titleElement as! AXUIElement, kAXValueAttribute)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
    }
    for name in [kAXPlaceholderValueAttribute, "AXHelp"] {
        var text = string(element, name).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            if text.count > 80 { text = String(text.prefix(77)) + "..." }
            return text
        }
    }
    if role == kAXScrollAreaRole, !secureField(element) {
        for child in children(element) where [kAXOutlineRole, kAXTableRole, kAXListRole].contains(string(child, kAXRoleAttribute)) {
            let name = string(child, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
    }
    if role != kAXStaticTextRole {
        let spoken = containedText(element)
        if !spoken.isEmpty { return spoken }
    }
    return ""
}

/// The words a screen reader would read out for a container with no name.
///
/// Chromium names very little. A chat row, a message bubble, a list item each
/// arrive as an unnamed group whose words live in static text nodes some way
/// below it — in Lark, two or three levels below. Looking only at direct
/// children finds nothing, and the element reaches the model as "Group", one of
/// a hundred identical rows that cannot be told apart and therefore cannot be
/// chosen between. Reading the text underneath is what turns one of them into
/// "HJDM 17:01 Justin Sun".
///
/// Bounded on every side, because this runs for each unnamed element in the
/// window and a message list is both deep and wide.
func containedText(_ element: AXUIElement, depth: Int = 3, pieces: Int = 4) -> String {
    var found: [String] = []
    func gather(_ node: AXUIElement, _ remaining: Int) {
        guard remaining >= 0, found.count < pieces, !secureField(node) else { return }
        for child in children(node).prefix(8) {
            if found.count >= pieces { return }
            let role = string(child, kAXRoleAttribute)
            if role == kAXStaticTextRole {
                let text = string(child, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { found.append(text) }
            } else if remaining > 0 {
                gather(child, remaining - 1)
            }
        }
    }
    gather(element, depth)
    let joined = found.joined(separator: " ")
    return joined.count > 80 ? String(joined.prefix(77)) + "..." : joined
}

/// Options of a popup button, when its menu is exposed while closed.
func popupOptions(_ element: AXUIElement, index: String) -> [Option] {
    var pool = children(element)
    if pool.count == 1, string(pool[0], kAXRoleAttribute) == kAXMenuRole { pool = children(pool[0]) }
    var out: [Option] = []
    for (i, item) in pool.enumerated() where string(item, kAXRoleAttribute) == kAXMenuItemRole {
        let title = string(item, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { continue }
        out.append(Option(index: "\(index):\(out.count + 1)", label: title, child: i))
        if out.count >= 60 { break }
    }
    return out
}

/// Scroll the observed area's native page controls. Area-level scroll actions
/// can be advertised but unimplemented, and content bounds can be clipped.
func scrollControls(_ area: AXUIElement) -> (bar: AXUIElement, position: Double, buttons: [String: AXUIElement])? {
    guard !secureField(area) else { return nil }
    let bars = children(area).filter {
        string($0, kAXRoleAttribute) == kAXScrollBarRole
            && string($0, kAXOrientationAttribute) == "AXVerticalOrientation"
    }
    guard bars.count == 1, let bar = bars.first, !secureField(bar),
          let value = attr(bar, kAXValueAttribute) as? NSNumber else { return nil }
    let position = value.doubleValue
    guard position.isFinite, (0...1).contains(position) else { return nil }
    var buttons: [String: AXUIElement] = [:]
    for child in children(bar) where string(child, kAXRoleAttribute) == kAXButtonRole {
        guard bool(child, kAXEnabledAttribute) ?? true, actionNames(child).contains(kAXPressAction) else { continue }
        switch string(child, kAXSubroleAttribute) {
        case "AXIncrementPage" where position < 1: buttons["SCROLL_DOWN"] = child
        case "AXDecrementPage" where position > 0: buttons["SCROLL_UP"] = child
        default: break
        }
    }
    return (bar, position, buttons)
}

func operations(for element: AXUIElement, role: String, surface: AXUIElement?, enabled: Bool, named: Bool = false) -> [String] {
    guard enabled else { return [] }
    if !filename(of: element, role: role).isEmpty { return ["CLICK"] }
    var out: [String] = []
    let available = Set(actionNames(element))
    if role == kAXScrollAreaRole {
        if let controls = scrollControls(element) { out += controls.buttons.keys.sorted() }
    }
    if available.contains(kAXPressAction), role != kAXPopUpButtonRole, role != "AXMenuButton" {
        out.append("PRESS")
    }
    if textEditor(element, role: role, surface: surface) {
        if settable(element, kAXValueAttribute) { out.append("TYPE_TEXT") }
        if settable(element, kAXFocusedAttribute) { out += ["PASTE_TEXT", "KEY_CHORD"] }
        if !secureField(element), settable(element, kAXSelectedTextRangeAttribute) { out.append("SELECT_TEXT") }
    }
    if role == kAXPopUpButtonRole || role == "AXMenuButton" { out.append("SELECT") }
    if out.isEmpty, named, clickableContentRoles.contains(role) { out.append("CLICK") }
    // AXShowMenu is deliberately not offered. It works, but showing a menu
    // requires macOS to activate the app, so the one operation that opens a
    // context menu without aiming a right-click also takes the screen.
    // Open menus are observable, but this focus-taking action stays opt-in.
    // See "What is not offered".
    return out
}

/// Selecting a containing row is the native equivalent of a single click.
/// Stop at the nearest row: an outer row would select a different target.
func backgroundClickTarget(_ element: AXUIElement) -> (element: AXUIElement, attribute: String, value: CFTypeRef)? {
    var node = element
    for _ in 0..<16 {
        let role = string(node, kAXRoleAttribute)
        if role == kAXRowRole {
            if settable(node, kAXSelectedAttribute) {
                return (node, kAXSelectedAttribute, kCFBooleanTrue)
            }
            if let parent = attr(node, kAXParentAttribute) {
                let container = parent as! AXUIElement
                let containerRole = string(container, kAXRoleAttribute)
                if (containerRole == kAXOutlineRole || containerRole == kAXTableRole),
                    settable(container, kAXSelectedRowsAttribute) {
                    return (container, kAXSelectedRowsAttribute, [node] as CFArray)
                }
            }
            return nil
        }
        if role == kAXWindowRole || role == kAXApplicationRole { return nil }
        guard let parent = attr(node, kAXParentAttribute) else { return nil }
        node = parent as! AXUIElement
    }
    return nil
}

/// Resolve only observed CLICK targets, sharing child reads across their paths.
/// Large lists can contain over a thousand titles under the same ancestors.
func backgroundClickIndices(_ snap: Snapshot) -> Set<String> {
    Set(snap.elements.filter { item in
        item.identityProven && item.operations.contains("CLICK")
            && snap.targets[item.path].map { backgroundClickTarget($0.element) != nil } == true
    }.map { $0.index })
}

struct Snapshot {
    var app: String
    var pid: pid_t
    var bundle: String
    var window: String
    var windowFrame: CGRect
    var elements: [Element]
    var menus: [MenuEntry]
    var text: String
    var fingerprint: String
    var truncated: Bool
    var active: Bool
    var instance: String
    var targets: [String: ObservedTarget]
    var surfaces: [[String: Any]]
    var truncations: [[String: Any]]
    var complete: Bool
    var nodesObserved: Int
}

final class Walker {
    var elements: [Element] = []
    var texts: [String] = []
    var bounds: CGRect
    let limit: Int
    let contentLimit: Int
    var actionable = 0
    var content = 0
    var truncated = false
    var complete = true
    var targets: [String: ObservedTarget] = [:]
    var truncations: [[String: Any]] = []
    var scope: AXUIElement?
    var scopeName = ""
    var scopePath = ""
    var seen: Set<AXUIElement> = []
    var counts: [String: [TargetIdentity: Int]] = [:]
    var incomplete: Set<String> = []
    var unreadIDs: [String: Set<TargetIdentity>] = [:]
    var unknownNames: [String: Set<String>] = [:]

    func truncate(_ path: String, _ reason: String, identity: Bool = false) {
        truncated = true
        truncations.append(["path": path, "reason": reason])
        if identity { complete = false; incomplete.insert(scopePath) }
    }

    init(bounds: CGRect, limit: Int, contentLimit: Int) {
        self.bounds = bounds
        self.limit = limit
        self.contentLimit = contentLimit
    }

    func walk(_ element: AXUIElement, path: String, depth: Int, maxDepth: Int) {
        guard axReadFailure == nil, !seen.contains(element) else { return }
        if depth > maxDepth || seen.count >= 30000 {
            truncate(path, depth > maxDepth ? "depth" : "node_budget", identity: true)
            return
        }
        seen.insert(element)
        let secure = secureField(element)
        let role = string(element, kAXRoleAttribute)
        if role == kAXMenuBarRole { return }
        let rect = frame(element)
        var name = label(of: element, role: role)
        if name.isEmpty, role == kAXStaticTextRole {
            name = string(element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let identity = TargetIdentity(role: role, identifier: string(element, kAXIdentifierAttribute), label: name)
        if metadata(element).unreadName { unknownNames[scopePath, default: []].insert(role) }
        counts[scopePath, default: [:]][identity, default: 0] += 1
        // A failed read may hide any identifier. One the app reports as absent is a
        // fact: that node is not the one carrying an identifier.
        if identity.identifier.isEmpty, metadata(element).unreadIdentifier {
            unreadIDs[scopePath, default: []].insert(identity.unnamedID)
        } else if !identity.identifier.isEmpty {
            counts[scopePath, default: [:]][identity.unnamedID, default: 0] += 1
        }
        if let scope {
            targets[path] = ObservedTarget(element: element, surface: scope, identity: identity)
        }
        // Offscreen and zero-size elements do not fill the model's context.
        let visible = rect.width > 0 && rect.height > 0 && (depth == 0 || rect.intersects(bounds))
        if visible {
            if role == kAXStaticTextRole {
                let text = string(element, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, texts.count < 400 { texts.append(text) }
            }
            let enabled = bool(element, kAXEnabledAttribute) ?? true
            let ops = operations(for: element, role: role, surface: scope, enabled: enabled, named: !name.isEmpty)
            if !ops.isEmpty || (role == kAXTextAreaRole) {
                // Two budgets, because they compete and one of them is a list.
                // Sharing a single budget means a library with four thousand
                // song titles spends it before the walk reaches the toolbar,
                // and the controls that actually drive the app fall off the end
                // of a table that looks full. Whichever runs out, the snapshot
                // says it was truncated.
                let clickOnly = Set(ops).isSubset(of: ["CLICK"])
                if clickOnly ? content >= contentLimit : actionable >= limit {
                    truncate(path, clickOnly ? "content_budget" : "control_budget")
                } else {
                    if clickOnly { content += 1 } else { actionable += 1 }
                    let index = String(elements.count + 1)
                    var options: [Option] = []
                    if ops.contains("SELECT") { options = popupOptions(element, index: index) }
                    var value = string(element, kAXValueAttribute)
                    if value.count > 200 { value = String(value.prefix(197)) + "..." }
                    var checked: Bool?
                    if checkableRoles.contains(role), let number = attr(element, kAXValueAttribute) as? NSNumber {
                        checked = number.intValue != 0
                    }
                    elements.append(
                        Element(
                            index: index,
                            path: path,
                            role: role,
                            identifier: string(element, kAXIdentifierAttribute),
                            label: name,
                            value: checked == nil ? value : "",
                            enabled: enabled,
                            secure: secure,
                            checked: checked,
                            selected: bool(element, kAXSelectedAttribute),
                            frame: rect,
                            operations: ops,
                            options: options,
                            window: scopeName,
                            identityProven: false,
                            selection: !secure && editableRoles.contains(role)
                                ? textRange(element).map { [$0.location, $0.length] } : nil
                        ))
                }
            }
        }
        // A collapsed or offscreen container still hides no children worth reading.
        guard !secure else { return }
        for (i, child) in children(element).enumerated() {
            walk(child, path: path.isEmpty ? "\(i)" : "\(path).\(i)", depth: depth + 1, maxDepth: maxDepth)
        }
    }
}

/// Menu-bar items are readable while the menus are closed, and they are a real
/// part of a desktop action space. Reading them costs a second traversal, so a
/// snapshot reuses the last read until an operation invalidates it.
///
/// An inactive app does not validate its menus: every item comes back disabled,
/// and titles that depend on document state go stale. The app must be active
/// for this list to mean anything.
var menuCache: [pid_t: (titles: [MenuEntry], read: Date)] = [:]

func menuItems(_ app: NSRunningApplication, limit: Int) -> [MenuEntry] {
    if let cached = menuCache[app.processIdentifier], Date().timeIntervalSince(cached.read) < 5 {
        return cached.titles
    }
    var out: [MenuEntry] = []
    guard let bar = children(appElement(app)).first(where: { string($0, kAXRoleAttribute) == kAXMenuBarRole })
    else { return out }
    // Submenus that list the system's services or the user's file history are
    // never the goal and would crowd out the app's own commands.
    let skipped: Set<String> = ["Services", "Open Recent", "Share", "Speech", "Substitutions", "Transformations"]
    for top in children(bar) {
        let menuTitle = string(top, kAXTitleAttribute)
        // The Apple menu carries system-wide entries that are never the goal.
        guard !menuTitle.isEmpty, menuTitle != "Apple" else { continue }
        var pool = children(top)
        if pool.count == 1, string(pool[0], kAXRoleAttribute) == kAXMenuRole { pool = children(pool[0]) }
        for item in pool {
            guard string(item, kAXRoleAttribute) == kAXMenuItemRole else { continue }
            let title = string(item, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, !skipped.contains(title), bool(item, kAXEnabledAttribute) ?? true else { continue }
            let sub = children(item)
            let submenu = sub.count == 1 && string(sub[0], kAXRoleAttribute) == kAXMenuRole ? children(sub[0]) : []
            if submenu.isEmpty {
                out.append(MenuEntry(index: "m\(out.count + 1)", path: "\(menuTitle)>\(title)", label: "\(menuTitle) > \(title)"))
            } else {
                for leaf in submenu {
                    guard string(leaf, kAXRoleAttribute) == kAXMenuItemRole else { continue }
                    let leafTitle = string(leaf, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !leafTitle.isEmpty, bool(leaf, kAXEnabledAttribute) ?? true else { continue }
                    out.append(MenuEntry(index: "m\(out.count + 1)", path: "\(menuTitle)>\(title)>\(leafTitle)",
                                    label: "\(menuTitle) > \(title) > \(leafTitle)"))
                    if out.count >= limit { break }
                }
            }
            if out.count >= limit { break }
        }
        if out.count >= limit { break }
    }
    menuCache[app.processIdentifier] = (out, Date())
    return out
}

func digest(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
}

/// Electron keeps most of its window out of the accessibility tree until an assistive app
/// asks for it (electronjs.org/docs/latest/tutorial/accessibility). The app never says that
/// it has been asked, so a file per app process remembers when: Slack takes 2 s to build the
/// tree, and until 3 s have passed every observation waits for it.
func exposeElectron(_ app: NSRunningApplication, instance: String) {
    guard let framework = app.bundleURL?.appendingPathComponent("Contents/Frameworks/Electron Framework.framework"),
        FileManager.default.fileExists(atPath: framework.path) else { return }
    let marker = "/private/tmp/open-computer-use-\(getuid())-electron-\(instance)"
    func asked() -> Date? { (try? FileManager.default.attributesOfItem(atPath: marker))?[.modificationDate] as? Date }
    if asked() == nil {
        let root = appElement(app)
        AXUIElementSetMessagingTimeout(root, axWriteTimeout)
        defer { AXUIElementSetMessagingTimeout(root, 0) }
        let result = AXUIElementSetAttributeValue(root, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        recordRead(result)  // unanswered, the table would be short without saying so
        guard result == .success else { return }
        close(open(marker, O_CREAT | O_EXCL | O_NOFOLLOW, 0o600))
    }
    let left = 3 - Date().timeIntervalSince(asked() ?? .distantPast)
    if left > 0 { sleepMs(Int(min(left, 3) * 1000)) }
}

/// How far down to walk before giving up on a branch.
///
/// This is the difference between seeing an app and not seeing it. A native
/// window puts its controls within a dozen levels of the window, so any limit
/// past that costs nothing. A Chromium window does not: the web area itself
/// sits nine levels down, and the interface rendered inside it — the message
/// list, the composer, the send button — starts around twenty and runs past
/// thirty. Measured on this machine, Feishu at depth 18 reports 2 characters
/// and nothing to type into, and at depth 30 reports 2279 characters and a
/// composer. Nothing was wrong with those windows; the walk stopped early.
///
/// 40 is where growth stops rather than a round number: Lark and Feishu report
/// exactly the same tree at 40 and at 60. It costs the apps that need it about
/// 100 ms a snapshot (Lark 34 ms to 169 ms, Feishu 43 ms to 132 ms) and costs
/// the apps that do not nothing measurable (Calculator and Finder are flat
/// from 18 to 60). Against a decision that takes the model most of a second,
/// that is a good trade for reading the window instead of photographing it.
let DEFAULT_MAX_DEPTH = 40

func snapshot(app query: String, windowIndex: Int?, includeMenus: Bool, limit: Int, maxDepth: Int) throws -> Snapshot {
    if screenLocked() { throw BridgeError(message: "screen is locked") }
    let app = try runningApp(query)
    let instance = try processInstance(app.processIdentifier)
    exposeElectron(app, instance: instance)
    census = [:]
    let root = appElement(app)
    let pool = children(root)
    var surfaces: [(element: AXUIElement, path: String)] = []
    func add(_ element: AXUIElement, _ path: String) {
        guard !surfaces.contains(where: { CFEqual($0.element, element) }) else { return }
        surfaces.append((element, path))
    }
    for (i, element) in pool.enumerated() where string(element, kAXRoleAttribute) == kAXWindowRole {
        if windowIndex == nil || windowIndex == i { add(element, String(i)) }
    }
    if windowIndex == nil {
        for element in (attr(root, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
            add(element, "w\(surfaces.count)")
        }
        // Open menus can be separate surfaces, including menus outside the focused window.
        func menus(_ element: AXUIElement, path: String, depth: Int) {
            guard depth < 8 else { return }
            let role = string(element, kAXRoleAttribute)
            if role == kAXMenuRole, frame(element).width > 0 {
                add(element, path)
                return
            }
            if role == kAXWindowRole { return }
            for (i, child) in children(element).enumerated() {
                menus(child, path: "\(path).\(i)", depth: depth + 1)
            }
        }
        menus(root, path: "menu", depth: 0)
    }
    try requireReadable()
    guard let first = surfaces.first else { throw BridgeError(message: "the app has no accessible surface") }
    let walker = Walker(bounds: frame(first.element), limit: limit, contentLimit: max(limit, 1200))
    var windows: [[String: Any]] = []
    for surface in surfaces {
        walker.scope = surface.element
        walker.scopePath = surface.path
        walker.scopeName = string(surface.element, kAXTitleAttribute)
        if walker.scopeName.isEmpty { walker.scopeName = string(surface.element, kAXRoleAttribute) }
        walker.bounds = frame(surface.element)
        windows.append(["path": surface.path, "title": walker.scopeName,
                        "frame": [Int(walker.bounds.minX), Int(walker.bounds.minY), Int(walker.bounds.width), Int(walker.bounds.height)]])
        let textStart = walker.texts.count
        walker.walk(surface.element, path: surface.path, depth: 0, maxDepth: maxDepth)
        windows[windows.count-1]["text"] = walker.texts.dropFirst(textStart).joined(separator: "\n")
    }
    // Unknown names only threaten uniqueness when another node of that role exists.
    // Each node contributes exactly once to the identifier-free count, including
    // nodes with IDs. Reuse the full census rather than trusting the published table.
    var competingRoles: [String: Set<String>] = [:]
    for (scope, roles) in walker.unknownNames {
        competingRoles[scope] = Set(roles.filter { role in
            walker.counts[scope, default: [:]].filter { $0.key.role == role && $0.key.identifier.isEmpty }
                .values.reduce(0, +) > 1
        })
    }
    for i in walker.elements.indices {
        let item = walker.elements[i]
        if let target = walker.targets[item.path],
            let scope = surfaces.first(where: { CFEqual($0.element, target.surface) }) {
            walker.elements[i].identityProven = !walker.incomplete.contains(scope.path)
                && !competingRoles[scope.path, default: []].contains(target.identity.role)
                && walker.counts[scope.path]?[target.identity] == 1
                && (target.identity.identifier.isEmpty || !walker.unreadIDs[scope.path, default: []].contains(target.identity.unnamedID))
        }
        walker.elements[i].subtreeTruncated = walker.truncations.contains {
            let cut = $0["path"] as? String ?? ""
            return cut == item.path || cut.hasPrefix(item.path + ".")
        }
    }
    let active = frontmostPID() == app.processIdentifier
    let menus = includeMenus && active ? menuItems(app, limit: 200) : []
    try requireReadable()
    guard try processInstance(app.processIdentifier) == instance else {
        throw BridgeError(message: "stale: the app restarted during observation")
    }
    let text = String(walker.texts.joined(separator: "\n").prefix(6000))
    let title = surfaces.map { string($0.element, kAXTitleAttribute) }.joined(separator: " | ")
    let material = instance + title + walker.elements.map {
        "\($0.role)|\($0.label)|\($0.value)|\($0.selection ?? [])|\($0.enabled)|\($0.checked.map(String.init) ?? "")|\($0.selected.map(String.init) ?? "")"
    }.joined(separator: "\u{2}") + text
    return Snapshot(app: app.localizedName ?? query, pid: app.processIdentifier, bundle: app.bundleIdentifier ?? "",
        window: title, windowFrame: frame(first.element), elements: walker.elements, menus: menus, text: text,
        fingerprint: digest(material), truncated: walker.truncated, active: active, instance: instance,
        targets: walker.targets, surfaces: windows, truncations: walker.truncations,
        complete: walker.complete, nodesObserved: walker.seen.count)
}

// MARK: - Execution

func sleepMs(_ ms: Int) { usleep(useconds_t(ms * 1000)) }

/// The name of an AXError, because the number is not a diagnosis.
///
/// `AXError -25200` reached the operator, the history and the model's next
/// decision as a bare integer. The names are not much, but the difference
/// between "this element does not implement this action" and "the app would
/// not do it just now" is the difference between choosing something else and
/// trying the same thing again.
func describe(_ error: AXError) -> String {
    let names: [AXError: String] = [
        .failure: "the app refused it",
        .illegalArgument: "illegal argument",
        .invalidUIElement: "the element is gone",
        .invalidUIElementObserver: "invalid observer",
        .cannotComplete: "the app did not answer",
        .attributeUnsupported: "attribute unsupported",
        .actionUnsupported: "this element does not offer this action",
        .notificationUnsupported: "notification unsupported",
        .notImplemented: "not implemented by the app",
        .notEnoughPrecision: "not enough precision",
        .apiDisabled: "accessibility is not permitted for this process",
        .noValue: "no value",
    ]
    return "\(names[error] ?? "AXError") (\(error.rawValue))"
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
    "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
    "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
    ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51, "backspace": 51, "esc": 53, "escape": 53,
    "home": 115, "pageup": 116, "forwarddelete": 117, "end": 119, "pagedown": 121,
    "left": 123, "right": 124, "down": 125, "up": 126,
]

func pressKey(_ combo: String, pid: pid_t) throws {
    var flags = CGEventFlags()
    var name = ""
    for part in combo.lowercased().split(separator: "+") {
        switch part {
        case "cmd", "command": flags.insert(.maskCommand)
        case "shift": flags.insert(.maskShift)
        case "alt", "opt", "option": flags.insert(.maskAlternate)
        case "ctrl", "control": flags.insert(.maskControl)
        default: name = String(part)
        }
    }
    guard let code = keyCodes[name] else { throw BridgeError(message: "unknown key \"\(name)\"") }
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
        let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
    else { throw BridgeError(message: "could not build a key event") }
    down.flags = flags
    up.flags = flags
    try requireReadable()
    try post(down, pid: pid)
    sleepMs(20)
    try post(up, pid: pid)
}

// MARK: - Text editing

func focus(_ element: AXUIElement, pid: pid_t) throws {
    if focusedElement(pid).map({ CFEqual($0, element) }) == true { return }
    // AppKit ignores field focus in a non-main window while reporting success.
    // Select its native window first, without activating the application.
    var ancestor = element
    for _ in 0..<40 {
        guard let parent = attr(ancestor, kAXParentAttribute) else { break }
        ancestor = parent as! AXUIElement
        if string(ancestor, kAXRoleAttribute) == kAXWindowRole {
            if bool(ancestor, kAXMainAttribute) != true, settable(ancestor, kAXMainAttribute) {
                let result = try setAttribute(ancestor, kAXMainAttribute, kCFBooleanTrue)
                guard result == .success else { throw mutationError(result, "window focus failed: \(describe(result))") }
            }
            break
        }
    }
    try requireReadable()
    let result = try setAttribute(element, kAXFocusedAttribute, kCFBooleanTrue)
    guard result == .success else { throw mutationError(result, "field focus failed: \(describe(result))") }
    guard focusedElement(pid).map({ CFEqual($0, element) }) == true else {
        throw BridgeError(message: "the app did not focus the observed field", delivery: .deliveredUnverified)
    }
}

/// Whether a browser engine draws the field.
func isWebField(_ element: AXUIElement) -> Bool {
    var names: CFArray?
    recordRead(AXUIElementCopyAttributeNames(element, &names))
    return (names as? [String])?.contains("AXDOMIdentifier") == true
}

let menuKeys: Set = ["cmd+a", "cmd+c", "cmd+x", "cmd+v", "cmd+z", "cmd+shift+z"]

/// AppKit leaves these to the menu bar, which an app in the background does not run: the key does
/// nothing and the Mac beeps. A browser engine handles them itself.
func requireMenuKey(_ key: String, in element: AXUIElement, pid: pid_t) throws {
    guard menuKeys.contains(key), frontmostPID() != pid else { return }
    let isWeb = isWebField(element)
    try requireReadable()
    guard isWeb else { throw BridgeError(message: "\(key) is a menu command, which this app runs only in front") }
}

func textRange(_ element: AXUIElement) -> CFRange? {
    guard let raw = attr(element, kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID(),
        AXValueGetType(raw as! AXValue) == .cfRange else { return nil }
    var range = CFRange()
    return AXValueGetValue(raw as! AXValue, .cfRange, &range) ? range : nil
}

func selectText(_ element: AXUIElement, start: Int, length: Int, pid: pid_t) throws -> [String: Any] {
    try focus(element, pid: pid)
    var range = CFRange(location: start, length: length)
    guard let raw = AXValueCreate(.cfRange, &range) else { throw BridgeError(message: "could not prepare selection") }
    let result = try setAttribute(element, kAXSelectedTextRangeAttribute, raw)
    guard result == .success else { throw mutationError(result, "selection failed: \(describe(result))") }
    let after = textRange(element)
    return ["detail": "text selection delivered", "mechanism": "AXSelectedTextRange",
            "verified": after?.location == start && after?.length == length]
}

func selectAll(_ element: AXUIElement, pid: pid_t) throws -> [String: Any] {
    try selectText(element, start: 0, length: (string(element, kAXValueAttribute) as NSString).length, pid: pid)
}

func pasteText(_ text: String, into element: AXUIElement, pid: pid_t) throws -> String {
    try focus(element, pid: pid)
    if settable(element, kAXSelectedTextAttribute) {
        let result = try setAttribute(element, kAXSelectedTextAttribute, text as CFString)
        guard result == .success else { throw mutationError(result, "text insertion failed: \(describe(result))") }
        return "AXSelectedText"
    }
    try requireMenuKey("cmd+v", in: element, pid: pid)
    let pasteboard = NSPasteboard.general
    let saved = (pasteboard.pasteboardItems ?? []).map { item in
        item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
    }
    pasteboard.clearContents()
    let prepared = pasteboard.setString(text, forType: .string)
    let revision = pasteboard.changeCount
    defer {
        // Another application may copy while the paste is in flight.
        if pasteboard.changeCount == revision {
            pasteboard.clearContents()
            let items = saved.map { values -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { pasteboard.writeObjects(items) }
        }
    }
    guard prepared else { throw BridgeError(message: "could not prepare paste text") }
    try pressKey("cmd+v", pid: pid)
    sleepMs(180)
    return "pasteboard→CGEvent→pid"
}

func pressMenuPath(_ app: NSRunningApplication, _ path: String) throws -> String {
    guard frontmostPID() == app.processIdentifier else {
        throw BridgeError(message: "menu commands require an already-active app; activation is unavailable")
    }
    let titles = path.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }
    guard let bar = children(appElement(app)).first(where: { string($0, kAXRoleAttribute) == kAXMenuBarRole })
    else { throw BridgeError(message: "no menu bar exposed") }
    var element = bar
    for title in titles {
        var pool = children(element)
        if pool.count == 1, string(pool[0], kAXRoleAttribute) == kAXMenuRole { pool = children(pool[0]) }
        let matches = pool.filter { string($0, kAXTitleAttribute) == title }
        guard matches.count == 1, let next = matches.first else {
            throw BridgeError(message: "menu item \(title) is missing or ambiguous")
        }
        element = next
    }
    guard bool(element, kAXEnabledAttribute) ?? true else {
        throw BridgeError(message: "menu item \(path) is disabled")
    }
    try perform(element, kAXPressAction)
    return describe(element)
}

func execute(_ action: Action, on page: Page, text: String?) throws -> [String: Any] {
    guard let app = NSRunningApplication(processIdentifier: page.pid), try processInstance(page.pid) == page.instance else {
        throw BridgeError(message: "stale: the observed process restarted")
    }
    if screenLocked() { throw BridgeError(message: "screen is locked — no operation can reach the app") }
    dispatchProcess = (page.pid, page.instance)
    dispatchStarted = false
    defer { dispatchProcess = nil }
    let (result, focus) = watchingFocus(of: page.pid) {
        // An app can come forward a moment after it has answered, so keep watching while it settles.
        defer { if dispatchStarted { sleepMs(settleMilliseconds(action.operation)) } }
        let result = try executeAction(action, on: page, app: app, text: text)
        try requireProcess()
        return result
    }
    do {
        return try result.get().merging(focus.fields) { _, fact in fact }
    } catch var error as BridgeError {
        error.focus = focus
        throw error
    }
}

func executeAction(_ action: Action, on page: Page, app: NSRunningApplication, text: String?) throws -> [String: Any] {
    let pid = page.pid
    // Menu titles and enabled states are revalidated by the app itself; any
    // operation can change them ("Make Rich Text" becomes "Make Plain Text").
    menuCache[pid] = nil

    if action.op == "MENU" {
        guard let path = action.menu else { throw BridgeError(message: "MENU needs a menu path") }
        return ["ok": true, "detail": try pressMenuPath(app, path), "mechanism": "AXPress(menu)"]
    }
    if action.op == "KEY" {
        guard let key = action.key, ["return", "esc"].contains(key) else {
            throw BridgeError(message: "only Return and Escape are available as untargeted keys")
        }
        try pressKey(key, pid: pid)
        return ["ok": true, "detail": "key \(key)", "mechanism": "CGEvent→pid"]
    }
    // The table offers an operation only on a target this same census proved, so
    // nothing about the target is judged a second time here.
    guard let element = action.path.flatMap({ page.targets[$0] }) else {
        throw BridgeError(message: "stale: a proven observed element is required")
    }
    let secure = secureField(element)
    let current = describe(element)
    try requireReadable()

    switch action.op {
    case "SCROLL_UP", "SCROLL_DOWN":
        guard let controls = scrollControls(element), let button = controls.buttons[action.op] else {
            throw BridgeError(message: "the observed area has no native page control for this direction")
        }
        try perform(button, kAXPressAction)
        let actual = (attr(controls.bar, kAXValueAttribute) as? NSNumber)?.doubleValue
        return ["detail": current, "mechanism": "AXPress(scrollbar page)",
                "verified": actual.map { $0 != controls.position } ?? false]
    case "PRESS":
        let checkedBefore = checkableRoles.contains(string(element, kAXRoleAttribute))
            ? attr(element, kAXValueAttribute) as? NSNumber : nil
        try perform(element, kAXPressAction)
        let checkedAfter = checkedBefore == nil ? nil : attr(element, kAXValueAttribute) as? NSNumber
        let verified: Bool
        if let checkedBefore, let checkedAfter {
            verified = checkedBefore.boolValue != checkedAfter.boolValue
        } else {
            verified = false
        }
        return ["ok": true, "detail": current, "mechanism": "AXPress", "verified": verified]
    case "CLICK":
        guard let target = backgroundClickTarget(element) else {
            throw BridgeError(message: "refused: this element has no native background selection")
        }
        let result = try setAttribute(target.element, target.attribute, target.value)
        guard result == .success else {
            throw mutationError(result, "background click failed: \(describe(result))")
        }
        return ["detail": current, "mechanism": target.attribute]
    case "KEY_CHORD":
        guard let key = action.key else { throw BridgeError(message: "KEY_CHORD needs a key") }
        guard editingKeys.contains(key) else { throw BridgeError(message: "unsupported field editing key") }
        // Native selection also works in the background, where Edit > Select All does not.
        if key == "cmd+a", !secure, settable(element, kAXSelectedTextRangeAttribute) {
            return try selectAll(element, pid: pid)
        }
        try requireMenuKey(key, in: element, pid: pid)
        try focus(element, pid: pid)
        try pressKey(key, pid: pid)
        return ["detail": "key delivered to observed field", "mechanism": "CGEvent→pid"]
    case "SELECT_TEXT":
        guard !secure, let start = action.start, let length = action.length,
            start >= 0, length >= 0 else { throw BridgeError(message: "SELECT_TEXT needs a nonnegative UTF-16 range") }
        let value = string(element, kAXValueAttribute) as NSString
        guard start <= value.length, length <= value.length-start else { throw BridgeError(message: "the selection leaves the text") }
        return try selectText(element, start: start, length: length, pid: pid)
    case "PASTE_TEXT":
        guard let text else { throw BridgeError(message: "PASTE_TEXT needs text") }
        let before = secure ? "" : string(element, kAXValueAttribute)
        let range = secure ? nil : textRange(element)
        var expected: String?
        if let range, range.location >= 0, range.length >= 0,
            range.location <= (before as NSString).length, range.length <= (before as NSString).length-range.location {
            expected = (before as NSString).replacingCharacters(in: NSRange(location: range.location, length: range.length), with: text)
        }
        let mechanism = try pasteText(text, into: element, pid: pid)
        sleepMs(40)
        let after = string(element, kAXValueAttribute)
        let verified = axReadFailure == nil && after == expected
        return ["detail": "text insertion delivered", "mechanism": mechanism, "verified": verified]
    case "TYPE_TEXT":
        guard let text else { throw BridgeError(message: "TYPE_TEXT needs text") }
        let wanted = withoutScaffolding(text)
        try requireReadable()
        var focused = AXError.failure
        do {
            try focus(element, pid: pid)
            focused = .success
        } catch let failure as BridgeError {
            if failure.delivery == .uncertain { throw failure }
        }

        // This operation means "replace the whole value", and writing the value
        // does not mean that everywhere. A native text field replaces. A rich
        // text composer — Lark's, and anything else built on a Chromium
        // contenteditable — inserts a paragraph and keeps what was there, so
        // writing "beta" over "alpha" leaves a field holding both. Setting it
        // to the empty string does not clear that field either: the attribute
        // reads back empty while the content is still in the editor, and the
        // next write brings it back into view.
        //
        // So a web field's old contents are erased first, through the keyboard.
        // It is done whether or not the field looks occupied, because on this
        // composer an empty field does not look empty: with nothing in it the
        // value reads back as the placeholder, "Message HJDM", and no attribute
        // distinguishes that from someone having typed those words. Erasing
        // either way costs one key pair and removes the question.
        //
        // Erasing first is also what makes the read-back below worth anything
        // there. Reading the value on its own proves nothing when the field already
        // happened to hold what was about to be written — the check passes
        // whether or not the write did anything. Against a field that was just
        // emptied, a match means the text arrived.
        //
        // The keys go only to an element this process has just confirmed is the
        // one the app is focused on. A select-all and a delete aimed anywhere
        // else would destroy something nobody asked about.
        var delivered = focused == .success
        do {
            let isWeb = isWebField(element)
            try requireReadable()
            if isWeb, focused == .success, focusedElement(pid).map({ CFEqual($0, element) }) == true {
                try pressKey("cmd+a", pid: pid)
                delivered = true
                sleepMs(20)
                try pressKey("delete", pid: pid)
                sleepMs(40)
            }

            var mechanism = "AXValue"
            try requireReadable()
            let result = try setAttribute(element, kAXValueAttribute, text as CFTypeRef)
            if result != .success {
                let failure = mutationError(result, "value write failed: \(describe(result))")
                if failure.delivery == .uncertain { throw failure }
                guard focused == .success,
                    focusedElement(pid).map({ CFEqual($0, element) }) == true else {
                    throw BridgeError(
                        message: "the field refused both the value (\(describe(result))) and focus "
                            + "(\(describe(focused))); typing now would go somewhere unknown")
                }
                if !isWeb, !secure, settable(element, kAXSelectedTextRangeAttribute) {
                    _ = try selectAll(element, pid: pid)
                }
                try requireReadable()
                mechanism = try pasteText(text, into: element, pid: pid)
            }
            delivered = true

            // Read back and require the value to actually be the value. A field
            // that truncated, decorated or ignored the write is not a success, and
            // a substring test would call two of those three a success.
            //
            // A native field holds the new value the instant the write returns and
            // matches on the first read, paying nothing for this loop. A web
            // composer applies the write through its own render and is still
            // showing the old contents 25 ms later, so reading once would call a
            // write that worked a write that failed.
            if secure {
                return ["detail": current, "mechanism": mechanism, "verified": false,
                        "unverified": "secure field values are never read back"]
            }
            var after = string(element, kAXValueAttribute)
            var settled = withoutScaffolding(after)
            var waited = 0
            while settled != wanted, waited < 400 {
                sleepMs(25)
                waited += 25
                after = string(element, kAXValueAttribute)
                settled = withoutScaffolding(after)
            }
            if axReadFailure != nil {
                throw BridgeError(message: "the value was sent but its read-back failed", delivery: .deliveredUnverified)
            }
            if settled == wanted {
                return ["ok": true, "detail": describe(element), "mechanism": mechanism, "verified": true]
            }
            // Some fields expose no readable value at all. That is not a failure,
            // but it is not confirmation either, and the caller must be told which.
            if after.isEmpty, !settable(element, kAXValueAttribute) {
                return [
                    "ok": true, "detail": describe(element), "mechanism": mechanism, "verified": false,
                    "unverified": "this field exposes no readable value, so the write could not be confirmed",
                ]
            }
            // The field was emptied on the way in, so this failure is about a
            // field this call has already changed, not a pre-flight refusal.
            throw BridgeError(
                message: "the field did not take the value: wanted \"\(wanted)\", holds \"\(settled)\"",
                delivery: .deliveredUnverified)
        } catch let error as BridgeError {
            throw BridgeError(message: error.message, delivery: delivered ? .deliveredUnverified : error.delivery)
        }
    case "SELECT":
        guard let option = action.option else { throw BridgeError(message: "SELECT needs an option") }
        var pool = children(element)
        if pool.count == 1, string(pool[0], kAXRoleAttribute) == kAXMenuRole { pool = children(pool[0]) }
        guard pool.indices.contains(option.child) else { throw BridgeError(message: "stale: the observed option is gone") }
        let item = pool[option.child]
        let choiceTitle = string(item, kAXTitleAttribute)
        if string(element, kAXValueAttribute) == choiceTitle {
            return ["detail": "the popup already has this choice", "mechanism": "read-back",
                    "verified": true, "disposition": Delivery.notDelivered.disposition]
        }
        try perform(item, kAXPressAction)
        var verified = false
        for attempt in 0..<17 {
            verified = !choiceTitle.isEmpty && (string(element, kAXValueAttribute) == choiceTitle
                || string(element, kAXTitleAttribute) == choiceTitle)
            if verified || axReadFailure != nil { break }
            if attempt < 16 { sleepMs(25) }
        }
        return ["ok": true, "detail": "popup choice delivered", "mechanism": "AXPress(option)", "verified": verified]
    default:
        throw BridgeError(message: "unsupported background operation \(action.op)")
    }
}

// MARK: - Entry points

/// libsystem_sandbox's check, which has no public header. With no operation it
/// answers whether the process runs under Seatbelt at all.
@_silgen_name("sandbox_check")
private func sandbox_check(_ pid: pid_t, _ operation: UnsafePointer<CChar>?, _ type: Int32) -> Int32

func statusJSON() -> [String: Any] {
    let front = frontmostApp()
    return [
        // A sandbox denies the accessibility and window-server lookups, so inside
        // one `accessibility` reads false even when the host app has the permission
        // (Codex's workspace-write shell, 2026-11-12).
        "sandboxed": sandbox_check(getpid(), nil, 0) != 0,
        "accessibility": AXIsProcessTrusted(),
        "locked": screenLocked(),
        "frontmost": front?.localizedName ?? "",
        "frontmost_pid": Int(front?.processIdentifier ?? 0),
    ]
}

/// One observed window, and the proven elements `act` may use in it.
package struct Page {
    package let app: String
    package let bundle: String
    package let window: String
    package let active: Bool
    package let fingerprint: String
    package let complete: Bool
    package let truncated: Bool
    package let truncations: [[String: Any]]
    package let elements: [Element]
    package let menus: [MenuEntry]
    package let backgroundClicks: Set<String>
    package let windows: Int
    package let text: String
    package let instance: String
    let pid: pid_t
    let targets: [String: AXUIElement]
}

func begin() {
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), axReadTimeout)
    axReadFailure = nil
}

/// Observe the app; with `instance`, refuse if the process is no longer the one observed before.
package func observe(_ app: String, instance: String? = nil) throws -> Page {
    begin()
    if let instance, try processInstance(runningApp(app).processIdentifier) != instance {
        throw BridgeError(message: "stale: the observed process restarted")
    }
    let snap = try snapshot(app: app, windowIndex: nil, includeMenus: true, limit: 250, maxDepth: DEFAULT_MAX_DEPTH)
    return Page(app: snap.app, bundle: snap.bundle, window: snap.window, active: snap.active,
                fingerprint: snap.fingerprint, complete: snap.complete, truncated: snap.truncated,
                truncations: snap.truncations, elements: snap.elements, menus: snap.menus,
                backgroundClicks: backgroundClickIndices(snap), windows: snap.surfaces.count, text: snap.text,
                instance: snap.instance, pid: snap.pid,
                targets: Dictionary(uniqueKeysWithValues: snap.elements.filter(\.identityProven).compactMap { item in
                    snap.targets[item.path].map { (item.path, $0.element) }
                }))
}

/// Keep every other `act` out from before the observation it runs on until this command
/// exits, which is when the kernel drops the lock.
package func holdInput() throws {
    let lease = open("/private/tmp/open-computer-use-\(getuid()).lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard lease >= 0 else { throw BridgeError(message: "could not open the input lease") }
    guard flock(lease, LOCK_EX | LOCK_NB) == 0 else { throw BridgeError(message: "another agent is delivering input") }
}

/// Give the app a moment, watching for it to come forward late from an earlier operation.
package func settle(on page: Page) -> FocusFacts {
    watchingFocus(of: page.pid) { sleepMs(settleMilliseconds("WAIT")) }.focus
}

/// Execute one action the caller chose from this page, the observation just made.
package func act(_ action: Action, on page: Page, text: String?) -> Result<[String: Any], BridgeError> {
    begin()
    do {
        var result = try execute(action, on: page, text: text)
        if result["disposition"] == nil {
            result["disposition"] = (result["verified"] as? Bool == true ? Delivery.deliveredVerified
                                     : .deliveredUnverified).disposition
        }
        return .success(result)
    } catch var error as BridgeError {
        // Input already left for the app: whatever went wrong after it cannot be a refusal.
        if dispatchStarted, error.delivery == .notDelivered { error.delivery = .deliveredUnverified }
        return .failure(error)
    } catch {
        return .failure(BridgeError(message: "\(error)", delivery: .uncertain))
    }
}

package func status() -> [String: Any] {
    begin()
    return statusJSON()
}

package func runningApps() -> [[String: Any]] {
    let front = frontmostPID()
    return NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map {
        ["pid": Int($0.processIdentifier), "name": $0.localizedName ?? "", "bundle": $0.bundleIdentifier ?? "",
         "frontmost": $0.processIdentifier == front]
    }
}
