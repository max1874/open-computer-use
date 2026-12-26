// The visual fallback, for windows the accessibility tree cannot read (Chromium/CEF
// surfaces such as Steam). It is a separate module on purpose: the background
// bridge keeps no activation, pointer or screenshot path and does not depend on
// this one. Only a caller who chose it reaches it, one command at a time:
//
//   shot <app> <png> [window-id] [--front]   capture one window, print its geometry
//   click <app> <shot> <x> <y> [--right] [--double]
//   scroll <app> <shot> <x> <y> <lines>      positive scrolls down
//   drag <app> <shot> <x1> <y1> <x2> <y2>
//   type <app> <shot> --text <text> | --key <chord>
//
// Coordinates are pixels of the capture. Each command moves the real pointer and
// brings the app forward as needed, then puts both back. The shot token binds it to
// the geometry the caller looked at: a moved, resized or vanished window is stale,
// and a point another window covers is refused, so input lands where the caller saw
// it or not at all.

import AppKit
import CoreGraphics

/// A refusal: nothing was sent.
struct Failure: Error { let message: String }

func emit(_ object: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
}

func refuse(_ message: String) -> Failure { Failure(message: message) }

func resolve(_ name: String) throws -> NSRunningApplication {
    let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }
    let match = Int32(name).flatMap { NSRunningApplication(processIdentifier: $0) }
        ?? apps.first { $0.bundleIdentifier?.caseInsensitiveCompare(name) == .orderedSame }
        ?? apps.first { $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }
    guard let app = match else { throw refuse("no running app named \(name)") }
    return app
}

struct Window {
    let id: Int, pid: pid_t, owner: String, layer: Int, alpha: Double, title: String, bounds: CGRect
    var json: [String: Any] {
        ["id": id, "title": title,
         "bounds": [Int(bounds.minX), Int(bounds.minY), Int(bounds.width), Int(bounds.height)]]
    }
}

/// On-screen windows, front to back.
func windows() -> [Window] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    return list.compactMap { info in
        guard let id = info[kCGWindowNumber as String] as? Int,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t,
              let raw = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: raw) else { return nil }
        return Window(id: id, pid: pid, owner: info[kCGWindowOwnerName as String] as? String ?? "another app",
                      layer: info[kCGWindowLayer as String] as? Int ?? 0,
                      alpha: info[kCGWindowAlpha as String] as? Double ?? 1,
                      title: info[kCGWindowName as String] as? String ?? "", bounds: bounds)
    }
}

/// The app's ordinary windows a person can see, front to back. Chromium-based apps draw
/// them from helper processes inside their own bundle (Steam Helper owns Steam's windows).
func appWindows(_ app: NSRunningApplication) -> [Window] {
    let pids = processes(of: app)
    return windows().filter { pids.contains($0.pid) && $0.layer == 0 && $0.alpha > 0
        && $0.bounds.width > 1 && $0.bounds.height > 1 }
}

/// The app's process and the helper processes inside its bundle.
func processes(of app: NSRunningApplication) -> Set<pid_t> {
    let bundle = app.bundleURL.map { $0.standardizedFileURL.path + "/" }
    return Set(NSWorkspace.shared.runningApplications.filter { other in
        other == app || bundle.map { other.bundleURL?.standardizedFileURL.path.hasPrefix($0) == true } == true
    }.map(\.processIdentifier))
}

/// Keystrokes go to the frontmost app's key window: the app must be frontmost and this
/// window its front-most ordinary window.
func hasKeyboard(_ app: NSRunningApplication, _ window: Window) -> Bool {
    guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
          processes(of: app).contains(front) else { return false }
    return windows().first { $0.layer == 0 && $0.alpha > 0 && processes(of: app).contains($0.pid) }?.id == window.id
}

func screenLocked() -> Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
}

func token(_ w: Window) -> String {
    "\(w.id):\(Int(w.bounds.minX)),\(Int(w.bounds.minY)),\(Int(w.bounds.width)),\(Int(w.bounds.height))"
}

func shot(_ app: NSRunningApplication, path: String, windowID: Int?, front: Bool) throws -> [String: Any] {
    guard CGPreflightScreenCaptureAccess() else {
        throw refuse("Screen Recording permission is missing for the app running this shell. "
            + "System Settings > Privacy & Security > Screen & System Audio Recording, then restart it.")
    }
    let candidates = appWindows(app)
    guard let window = windowID.map({ id in candidates.first { $0.id == id } }) ?? candidates.first else {
        throw refuse(windowID == nil ? "\(app.localizedName ?? "the app") has no visible window"
                                     : "window \(windowID!) is not one of its visible windows")
    }
    let previous = NSWorkspace.shared.frontmostApplication
    if front {
        bringForward(app, window, at: CGPoint(x: window.bounds.midX, y: window.bounds.midY))
        usleep(300_000)  // a window that was covered repaints only once it shows
    }
    let capture = Process()
    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    capture.arguments = ["-x", "-o", "-l\(window.id)", path]
    try capture.run()
    capture.waitUntilExit()
    let restored = front ? restore(previous, app: app, pointer: nil) : [:]
    guard capture.terminationStatus == 0, let data = FileManager.default.contents(atPath: path),
          let image = NSBitmapImageRep(data: data) else {
        throw refuse("screencapture could not capture window \(window.id)")
    }
    var result: [String: Any] = ["app": app.localizedName ?? "", "window": window.json, "windows": candidates.map(\.json),
                                 "image": path, "scale": backingScale(of: window), "shot": token(window),
                                 "took_focus": front]
    if front { result["restored"] = restored }
    if blank(image) {
        result["blank"] = true
        result["detail"] = front ? "The window drew nothing even in front." :
            "The window drew nothing: Chromium-based apps stop painting a covered window. Shoot again with --front."
    }
    return result
}

/// One colour everywhere, sampled on a grid: the app did not paint the window.
func blank(_ image: NSBitmapImageRep) -> Bool {
    let first = image.colorAt(x: 0, y: 0)
    return stride(from: 0, to: image.pixelsWide, by: max(1, image.pixelsWide / 16)).allSatisfy { x in
        stride(from: 0, to: image.pixelsHigh, by: max(1, image.pixelsHigh / 16)).allSatisfy { y in
            image.colorAt(x: x, y: y) == first
        }
    }
}

/// Activate the app until this window is the one on top at that point.
@discardableResult
func bringForward(_ app: NSRunningApplication, _ window: Window, at point: CGPoint) -> Bool {
    if topWindow(at: point)?.id == window.id { return true }
    app.activate()
    return waitUntil(1) { topWindow(at: point)?.id == window.id }
}

/// The front-most visible window under a point, of any app or layer.
func topWindow(at point: CGPoint) -> Window? {
    windows().first { $0.alpha > 0 && $0.bounds.contains(point) && !isClearDock($0, at: point) }
}

/// The Dock keeps a transparent window over its whole display (seen on macOS 27.3.1) that clicks fall
/// through. It covers a point only where the system's own hit test finds the Dock there.
func isClearDock(_ window: Window, at point: CGPoint) -> Bool {
    guard NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier == "com.apple.dock" else { return false }
    var hit: AXUIElement?
    var pid: pid_t = 0
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
          let hit, AXUIElementGetPid(hit, &pid) == .success else { return false }
    return pid != window.pid
}

func waitUntil(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { return false }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    return true
}

/// Check the shot, bring its window to the top under the first point, run the input,
/// then restore the pointer and the previously frontmost app.
func deliver(_ app: NSRunningApplication, shot: String, at pixels: [CGPoint], keyboard: Bool = false,
             _ input: ([CGPoint]) throws -> Void) throws -> [String: Any] {
    let parts = shot.split(separator: ":")
    guard parts.count == 2, let id = Int(parts[0]) else {
        throw refuse("\(shot) is not a shot token from a screenshot")
    }
    guard let window = appWindows(app).first(where: { $0.id == id }), token(window) == shot else {
        throw refuse("stale: the window moved, resized or closed since that shot; nothing was sent. Take a new shot.")
    }
    // Capture pixels back to global points (top-left origin, like the window list).
    let scale = backingScale(of: window)
    let points = pixels.map { CGPoint(x: window.bounds.minX + $0.x / scale, y: window.bounds.minY + $0.y / scale) }
    if let outside = points.firstIndex(where: { !window.bounds.insetBy(dx: 1, dy: 1).contains($0) }) {
        throw refuse("(\(pixels[outside].x), \(pixels[outside].y)) is outside the captured window")
    }
    let previous = NSWorkspace.shared.frontmostApplication
    let pointer = CGEvent(source: nil)?.location
    let target = points.first ?? CGPoint(x: window.bounds.midX, y: window.bounds.midY)
    if !bringForward(app, window, at: target) {
        let cover = topWindow(at: target)?.owner ?? "another window"
        restore(previous, app: app, pointer: nil)
        throw refuse("\(cover) covers that point and the app could not be brought forward; nothing was sent")
    }
    if keyboard, !hasKeyboard(app, window) {
        app.activate()
        if !waitUntil(1, { hasKeyboard(app, window) }) {
            restore(previous, app: app, pointer: nil)
            throw refuse("keystrokes would not reach this window (another app or window has the keyboard); "
                + "click into the field first. Nothing was sent.")
        }
    }
    try input(points)
    usleep(150_000)
    let tookFocus = NSWorkspace.shared.frontmostApplication != previous
    let restored = restore(previous, app: app, pointer: pointer)
    return ["outcome": "delivered", "delivery": "delivered_unverified", "took_focus": tookFocus,
            "points": points.map { [Int($0.x), Int($0.y)] }, "restored": restored,
            "detail": "Sent once. Take a new shot to read the result."]
}

func post(_ event: CGEvent?) {
    event?.post(tap: .cghidEventTap)
    usleep(30_000)
}

func mouse(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton = .left, clicks: Int64 = 1) {
    let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
    event?.setIntegerValueField(.mouseEventClickState, value: clicks)
    post(event)
}

func click(_ point: CGPoint, right: Bool, double: Bool) {
    let (down, up, button): (CGEventType, CGEventType, CGMouseButton) =
        right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
    mouse(.mouseMoved, point)
    for clicks in double ? [1, 2] : [1] as [Int64] {
        mouse(down, point, button, clicks: clicks)
        mouse(up, point, button, clicks: clicks)
    }
}

func scroll(_ point: CGPoint, lines: Int32) {
    mouse(.mouseMoved, point)
    post(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -lines, wheel2: 0, wheel3: 0))
}

func drag(from start: CGPoint, to end: CGPoint) {
    mouse(.mouseMoved, start)
    mouse(.leftMouseDown, start)
    for step in 1...12 {
        let t = CGFloat(step) / 12
        mouse(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
    }
    mouse(.leftMouseUp, end)
}

func type(_ text: String) {
    let units = Array(text.utf16)
    for start in stride(from: 0, to: units.count, by: 20) {  // a keyboard event carries at most 20 UTF-16 units
        var chunk = Array(units[start..<min(start + 20, units.count)])
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
            post(event)
        }
    }
}

let namedKeys: [String: CGKeyCode] = [
    "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "forwarddelete": 117,
    "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126,
]
// ANSI virtual key codes 0-47, indexed by code ("\0" marks codes that are not characters).
let ansiKeys = Array("asdfhgzxcv\0bqweryt123465=97-80]ou[ip\0lj'k;\\,/nm.")
let modifierFlags: [String: CGEventFlags] = [
    "cmd": .maskCommand, "shift": .maskShift, "option": .maskAlternate, "alt": .maskAlternate,
    "ctrl": .maskControl, "control": .maskControl,
]

/// A chord such as `cmd+a`, `shift+tab` or `return`, parsed before anything is sent.
func chord(_ text: String) throws -> (CGKeyCode, CGEventFlags) {
    var names = text.lowercased().split(separator: "+").map(String.init)
    guard let key = names.popLast(), !key.isEmpty else { throw refuse("empty key chord") }
    var flags = CGEventFlags()
    for name in names {
        guard let flag = modifierFlags[name] else { throw refuse("unknown modifier \(name) in \(text)") }
        flags.insert(flag)
    }
    let character = key.count == 1 && key != "\0" ? ansiKeys.firstIndex(of: Character(key)) : nil
    guard let code = namedKeys[key] ?? character.map({ CGKeyCode($0) }) else { throw refuse("unknown key \(key)") }
    return (code, flags)
}

func press(_ code: CGKeyCode, _ flags: CGEventFlags) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        event?.flags = flags
        post(event)
    }
}

/// Pixels per point of the display holding the window's centre, which is the scale screencapture used.
func backingScale(of window: Window) -> Double {
    let centre = CGPoint(x: window.bounds.midX, y: window.bounds.midY)
    let screen = NSScreen.screens.first { screen in
        let frame = screen.frame  // bottom-left origin; flip against the primary display
        let top = NSScreen.screens[0].frame.maxY - frame.maxY
        return CGRect(x: frame.minX, y: top, width: frame.width, height: frame.height).contains(centre)
    }
    return Double(screen?.backingScaleFactor ?? 2)
}

/// Put the pointer and the previously frontmost app back, reporting whether each came back.
@discardableResult
func restore(_ previous: NSRunningApplication?, app: NSRunningApplication, pointer: CGPoint?) -> [String: Bool] {
    var restored: [String: Bool] = [:]
    if let pointer {
        CGWarpMouseCursorPosition(pointer)
        CGAssociateMouseAndMouseCursorPosition(1)
        restored["pointer"] = true
    }
    if let previous, previous != app {
        previous.activate()
        restored["frontmost"] = waitUntil(1) { NSWorkspace.shared.frontmostApplication == previous }
    }
    return restored
}

/// Run one fallback command; prints its JSON outcome and returns the exit code
/// (0 captured or delivered, 1 refused). Positional arguments, boolean flags and
/// `--name value` options come in any order.
package func pointer(_ arguments: [String]) -> Int32 {
    var positional: [String] = [], flags: Set<String> = [], values: [String: String] = [:]
    var rest = arguments[...]
    while let argument = rest.popFirst() {
        if ["--text", "--key"].contains(argument), let value = rest.popFirst() { values[argument] = value }
        else if argument.hasPrefix("--") { flags.insert(argument) }
        else { positional.append(argument) }
    }
    func number(_ index: Int) throws -> Double {
        guard index < positional.count, let value = Double(positional[index]) else {
            throw refuse("argument \(index + 1) must be a number")
        }
        return value
    }
    do {
        guard !screenLocked() else { throw refuse("the screen is locked") }
        let (command, count) = (positional.first ?? "", positional.count)
        let app = count > 1 ? try resolve(positional[1]) : nil
        switch (command, count, app) {
        case ("shot", 3...4, let app?):
            let id = count == 4 ? Int(positional[3]) : nil
            if count == 4, id == nil { throw refuse("window id must be a number") }
            emit(try shot(app, path: positional[2], windowID: id, front: flags.contains("--front")))
        case ("click", 5, let app?):
            let point = CGPoint(x: try number(3), y: try number(4))
            emit(try deliver(app, shot: positional[2], at: [point]) {
                click($0[0], right: flags.contains("--right"), double: flags.contains("--double"))
            })
        case ("scroll", 6, let app?):
            let point = CGPoint(x: try number(3), y: try number(4))
            guard let lines = Int32(exactly: try number(5)), lines != 0 else { throw refuse("lines must be a non-zero integer") }
            emit(try deliver(app, shot: positional[2], at: [point]) { scroll($0[0], lines: lines) })
        case ("drag", 7, let app?):
            let points = [CGPoint(x: try number(3), y: try number(4)), CGPoint(x: try number(5), y: try number(6))]
            emit(try deliver(app, shot: positional[2], at: points) { drag(from: $0[0], to: $0[1]) })
        case ("type", 3, let app?):
            switch (values["--text"], values["--key"]) {
            case (let text?, nil):
                emit(try deliver(app, shot: positional[2], at: [], keyboard: true) { _ in type(text) })
            case (nil, let key?):
                let (code, modifiers) = try chord(key)
                emit(try deliver(app, shot: positional[2], at: [], keyboard: true) { _ in press(code, modifiers) })
            default:
                throw refuse("type needs exactly one of --text or --key")
            }
        default:
            throw refuse("usage: shot|click|scroll|drag|type <app> ... (see the header of Pointer.swift)")
        }
        return 0
    } catch {
        emit(["outcome": "refused", "delivery": "not_delivered", "detail": (error as? Failure)?.message ?? "\(error)"])
        return 1
    }
}
