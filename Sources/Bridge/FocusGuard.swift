// Watches the whole of one operation for the target app coming to the front, and hands
// the front back to the app the user was in. This is the only activation in this module:
// it can only undo one, never bring the target forward, and the operation still reports
// `took_focus`, because the user may have seen it and typed into it.

import AppKit
import Core

/// Run one operation while watching who is in front. macOS announces an activation only to
/// a running main run loop, so the operation has its own thread and this one runs the loop.
func watchingFocus<T>(of target: pid_t, _ operation: @escaping () throws -> T) -> (result: Result<T, Error>, focus: FocusFacts) {
    var user = frontmostPID()
    let guarded = user != target
    var taken = false, handedBack = false
    func handBack() {
        taken = true
        if !userSwitched() { handedBack = NSRunningApplication(processIdentifier: user)?.activate() == true }
    }
    let center = NSWorkspace.shared.notificationCenter
    let observer = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { note in
        guard guarded, let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        // Any other app is where the user went meanwhile; that one is theirs now.
        if app.processIdentifier == target { handBack() } else { user = app.processIdentifier }
    }
    defer { center.removeObserver(observer) }

    var result: Result<T, Error>!
    let running = DispatchGroup()
    DispatchQueue.global(qos: .userInitiated).async(group: running) { result = Result(catching: operation) }
    func listen() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    while running.wait(timeout: .now() + 0.001) == .timedOut { listen() }

    guard guarded else { return (result, FocusFacts()) }
    // Once more, for an activation nothing announced.
    if !taken, frontmostPID() == target { handBack() }
    let deadline = Date().addingTimeInterval(1)
    while handedBack, frontmostPID() == target, Date() < deadline { listen() }
    return (result, FocusFacts(taken: taken, restored: taken && frontmostPID() != target))
}

/// A click or a modifier key on the real hardware within the last second: the user may
/// have switched to the target themselves, and taking them back out would be the theft.
/// Keys this module posts go to a process and never reach the hardware state.
private func userSwitched() -> Bool {
    [CGEventType.leftMouseDown, .rightMouseDown, .flagsChanged].contains {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < 1
    }
}
