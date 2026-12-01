// The visual fallback, for windows the accessibility tree cannot read (Chromium/CEF
// surfaces such as Steam). It is a separate executable on purpose: the background
// bridge keeps no activation, pointer or screenshot path, and the built-in agent
// never reaches this one. Only a caller who chose it does, one command at a time.
//
//   pointer shot <app> <png> [window-id] [--front]   capture one window, print its geometry
//   pointer click <app> <shot> <x> <y>               click a pixel of that capture
//
// A click moves the real pointer and brings the app forward, then puts both back.
// The shot token binds the click to the geometry the caller looked at: a moved,
// resized or vanished window is stale, and a point covered by another window is
// refused, so the click lands where the caller saw it or not at all.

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
    let bundle = app.bundleURL.map { $0.standardizedFileURL.path + "/" }
    let pids = Set(NSWorkspace.shared.runningApplications.filter { other in
        other == app || bundle.map { other.bundleURL?.standardizedFileURL.path.hasPrefix($0) == true } == true
    }.map(\.processIdentifier))
    return windows().filter { pids.contains($0.pid) && $0.layer == 0 && $0.alpha > 0
        && $0.bounds.width > 1 && $0.bounds.height > 1 }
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
    windows().first { $0.alpha > 0 && $0.bounds.contains(point) }
}

func waitUntil(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > deadline { return false }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    return true
}

func click(_ app: NSRunningApplication, shot: String, x: Double, y: Double) throws -> [String: Any] {
    let parts = shot.split(separator: ":")
    guard parts.count == 2, let id = Int(parts[0]) else {
        throw refuse("\(shot) is not a shot token from `pointer shot`")
    }
    guard let window = appWindows(app).first(where: { $0.id == id }), token(window) == shot else {
        throw refuse("stale: the window moved, resized or closed since that shot; nothing was sent. Take a new shot.")
    }
    // Capture pixels back to global points (top-left origin, like the window list).
    let scale = backingScale(of: window)
    let point = CGPoint(x: window.bounds.minX + x / scale, y: window.bounds.minY + y / scale)
    guard window.bounds.insetBy(dx: 1, dy: 1).contains(point) else {
        throw refuse("(\(x), \(y)) is outside the captured window")
    }
    let previous = NSWorkspace.shared.frontmostApplication
    let pointer = CGEvent(source: nil)?.location ?? point
    if !bringForward(app, window, at: point) {
        let cover = topWindow(at: point)?.owner ?? "another window"
        restore(previous, app: app, pointer: nil)
        throw refuse("\(cover) covers that point and the app could not be brought forward; nothing was sent")
    }
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.setIntegerValueField(.mouseEventClickState, value: 1)
        event?.post(tap: .cghidEventTap)
        usleep(40_000)
    }
    usleep(150_000)
    let restored = restore(previous, app: app, pointer: pointer)
    return ["outcome": "delivered", "delivery": "delivered_unverified", "took_focus": true,
            "point": [Int(point.x), Int(point.y)], "restored": restored,
            "detail": "Clicked once. Take a new shot to read the result."]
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

var arguments = Array(CommandLine.arguments.dropFirst())
let front = arguments.contains("--front")
arguments.removeAll { $0 == "--front" }
do {
    guard !screenLocked() else { throw refuse("the screen is locked") }
    switch (arguments.first ?? "", arguments.count) {
    case ("shot", 3), ("shot", 4):
        let id = arguments.count == 4 ? Int(arguments[3]) : nil
        if arguments.count == 4, id == nil { throw refuse("window id must be a number") }
        emit(try shot(try resolve(arguments[1]), path: arguments[2], windowID: id, front: front))
    case ("click", 5):
        guard let x = Double(arguments[3]), let y = Double(arguments[4]) else { throw refuse("x and y must be numbers") }
        emit(try click(try resolve(arguments[1]), shot: arguments[2], x: x, y: y))
    default:
        throw refuse("usage: pointer shot <app> <png> [window-id] [--front] | pointer click <app> <shot> <x> <y>")
    }
} catch {
    let detail = (error as? Failure)?.message ?? "\(error)"
    emit(["outcome": "refused", "delivery": "not_delivered", "detail": detail])
    exit(1)
}
