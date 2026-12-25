// Watches the whole of one operation for the target app coming to the front, and hands
// the front back to the app the user was in. This is the only activation in this module:
// it can only undo one, never bring the target forward, and the operation still reports
// `took_focus`, because the user may have seen it and typed into it.

import AppKit
import Core

/// Run one operation while watching who is in front. macOS announces an activation only to
/// a running main run loop, so the operation has its own thread and this one runs the loop.
func watchingFocus<T>(of target: pid_t, _ operation: @escaping () throws -> T) -> (result: Result<T, Error>, focus: FocusFacts) {
    let front = frontmostPID()
    var user = front == target ? nil : front  // the app to hand back to
    var taken = false, handedBack = false
    var commandHeld = Date.distantPast
    /// A click or Command-Tab just now: the user may have gone to the target themselves, and
    /// taking them back out would be the theft. Typing, Shift included, is no such sign.
    func userSwitched() -> Bool {
        commandHeld.timeIntervalSinceNow > -0.5
            || CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .leftMouseDown) < 0.5
    }
    func handBack(to user: pid_t) {
        taken = true
        handedBack = false
        guard !userSwitched(), NSWorkspace.shared.frontmostApplication?.processIdentifier == target else { return }
        handedBack = NSRunningApplication(processIdentifier: user)?.activate() == true
    }
    let center = NSWorkspace.shared.notificationCenter
    let observer = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { note in
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        // Any other app is where the user went meanwhile; that one is theirs now.
        if app.processIdentifier != target { user = app.processIdentifier } else if let user { handBack(to: user) }
    }
    defer { center.removeObserver(observer) }

    var result: Result<T, Error>!
    let running = DispatchGroup()
    DispatchQueue.global(qos: .userInitiated).async(group: running) { result = Result(catching: operation) }
    func listen() {
        if CGEventSource.flagsState(.hidSystemState).contains(.maskCommand) { commandHeld = Date() }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }
    while running.wait(timeout: .now() + 0.001) == .timedOut { listen() }
    listen()  // what came in during the last tick

    guard let user else { return (result, FocusFacts()) }
    // Once more, for an activation nothing announced.
    if !taken, frontmostPID() == target { handBack(to: user) }
    let deadline = Date().addingTimeInterval(1)
    while handedBack, frontmostPID() == target, Date() < deadline { listen() }
    return (result, FocusFacts(taken: taken, restored: taken && frontmostPID() == user))
}
