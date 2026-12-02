# open-computer-use

Read README.md and docs/design.md before editing. Keep one loop:
window → indexed elements → operation + target → guarded execution → observe.

- Essential variables: the requested result is observed in the target app, and the entire task takes foreground focus zero times. Neither the caller's own verdict nor an inactive endpoint proves acceptance. Observe macOS app-activation events independently across the same task interval; a transient activation followed by restoration still fails. The bar is what the user can perceive (Max, 2026-11-11): the frontmost app, menu-bar owner, window stacking above the user's windows, pointer position and where real keystrokes go must all stay unchanged. App-internal key or active state that changes none of these is allowed.
- One app per `observe` / `act`; the caller (a coding agent through the skill) is the decision model. There is no built-in model loop (removed 2026-12-02, Max: "删"); do not add one back. No per-app scripts, invented coordinates or generated executable code.
- The native bridge is the only background executor. Do not add activation, pointer movement, HID-level mouse input, screenshots or host-specific execution loops to it. The one exception is `pointer.swift`, the visual fallback for windows with no accessibility tree (Max, 2026-12-01, after Steam's CEF client defeated both this bridge and agent-desktop): a separate helper reached only through the CLI's `screenshot` / `click`, which restores the pointer and the frontmost app, reports `took_focus: true`, and never counts as background evidence. Apps inside an iOS Simulator run through AXe instead (Max, 2026-12-01, after Device Hub's accessibility mirror opened an iOS menu but could not press its items): the CLI's `sim` runs one AXe command from a closed list on one booted simulator, as a separate program; it injects into the simulator, so it stays background work. Mouse events posted to the target process are allowed when they meet the perception bar above (measured recipe in docs/comparison.md). Unsupported surfaces stop explicitly.
- Keep app-local field focus and selection separate from activating an application. Keyboard events go only to the target process. Native row CLICK must refuse when its capability disappears; no physical fallback.
- The caller may choose only observed targets and supported operations, on the fingerprint it observed.
- Never replay a mutation. Unknown delivery exits without retry. Preserve returned focus facts even if read-back fails.
- Capture-time uniqueness and a fresh target census guard execution. Unknown identities, incomplete reads and process replacement refuse input. Preserve secure classification before value reads, separate AX deadlines and bridge replacement after transport failure.
- Computer use is for work a shell command, URL scheme, AppleScript or browser-harness cannot reach (Max, 2026-11-11). Add a task or operation only for such work, and do not count a terminal-reachable task as product evidence. Keep the action space small. Measure any new operation against tasks that do not need it.
- Preserve separate content/control publication budgets. A content-heavy window must not hide its toolbar. Static text names come from their values. Inspect traversal depth before declaring an Electron app inaccessible.
- SELECT needs observed options. Do not expand it based on an unmeasured assumption that closed menus expose choices. Popup/menu-opening presses can activate apps and stay withheld.
- No planner or new compatibility framework without a concrete product requirement.
- Read the requested result back from the real app. Unit tests, source contracts and builds supplement that reading; they do not replace it.
- Keep README claims and measured evidence in sync. Task windows and temporary services close in finally; never quit or close another user's documents to clean up an example.
- Local verification runs the product; test/check suites run in CI only.

Build: `scripts/build.sh`. The existing CI runs Python contracts, native-source regression guards and the Swift build. Do not change CI definitions without Max's explicit request.
