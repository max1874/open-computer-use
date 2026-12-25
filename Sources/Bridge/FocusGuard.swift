// Watches the whole of one operation for the target app coming to the front, and hands
// the front back to the app the user was in. This is the only activation in this module:
// it can only undo one, never bring the target forward, and the operation still reports
// `took_focus`, because the user may have seen it and typed into it.

import AppKit
import Core

final class FocusGuard {
    private let target: pid_t
    private let lock = NSLock()
    private var front: pid_t
    private var taken = false
    private var handedBack = false
    private var observer: NSObjectProtocol?

    init(target: pid_t) {
        self.target = target
        front = frontmostPID()
        guard front != target else { return }
        // Its own queue: a command has no main run loop to deliver on.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: queue
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.activated(app.processIdentifier)
        }
    }

    private func activated(_ pid: pid_t) {
        lock.withLock {
            guard pid == target else { front = pid; return }  // the user moved on; that app is theirs now
            taken = true
            if !userSwitched() { handedBack = NSRunningApplication(processIdentifier: front)?.activate() == true }
        }
    }

    /// Stop watching. The front is read once more, for an activation nothing announced.
    func finish() -> FocusFacts {
        guard let observer else { return FocusFacts() }
        if frontmostPID() == target { activated(target) }
        NSWorkspace.shared.notificationCenter.removeObserver(observer)
        guard lock.withLock({ taken }) else { return FocusFacts() }
        for _ in 0..<50 where handedBack && frontmostPID() == target { sleepMs(20) }
        return FocusFacts(taken: true, restored: frontmostPID() != target)
    }
}

/// A click or a modifier key on the real hardware within the last second: the user may
/// have switched to the target themselves, and taking them back out would be the theft.
/// Keys this module posts go to a process and never reach the hardware state.
private func userSwitched() -> Bool {
    [CGEventType.leftMouseDown, .rightMouseDown, .flagsChanged].contains {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < 1
    }
}
