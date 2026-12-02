# One background execution path

The essential variables are the requested result in the target app and zero foreground-focus theft throughout that task. The input is one app and a caller, usually a coding agent, that chooses each step:

```text
native observation → indexed operation/target choices → one guarded execution → native read-back
```

`Sources/Core` owns the pure table, shared by the Mac bridge and the simulator. Element refs use an `e` prefix (for example `e15`) so a numeric button label such as `2` cannot be mistaken for the reference itself. The prefix never enters a native path or identity; menu refs already have their own `m` prefix. `resolve` matches the caller's operation and ref against that table and refuses anything it does not offer.

The built-in Agent (a model backend, risk approval, history, an inspector and an eval runner) was removed on 2026-12-02 (Max: "删"). Every caller was already a coding agent driving `observe` / `act` through the skill, and the measured comparison with agent-desktop that day ran through that route only. The last commit with it is `151eb18`.

The command line was Python over a long-lived Swift bridge process until 2026-12-02 (Max: "可以做", after the question why Swift). It is one Swift executable now, split into modules whose dependencies carry the boundaries the separate executables used to: `Bridge` depends only on `Core`, so the compiler, not a convention, keeps the pointer (`Pointer`) and the simulator route (`Simulator`) out of the background executor. Each command is its own process, which removed the pipe protocol and with it the lost-reply and helper-replacement cases. The last commit with Python is `26db7b5`.

## Delivery boundary

The native bridge has no app-activation, mouse-event or screenshot entry point. Retired operations are rejected before dispatch. `CLICK` can only use the captured element's native row-selection capability. A missing capability is a refusal, never permission to use HID. Dragging is outside scope.

## Visual fallback

A window with no accessibility tree (Steam's Chromium/CEF client answers with an error and no windows) cannot be a background task. Rather than stop the user's work there, `screenshot`, `click`, `scroll`, `drag` and `type` run a separate module, `Sources/Pointer`, which the bridge module does not depend on. The bridge's source guards stay as they are.

`screenshot` captures one window of the app through `screencapture -l`, which needs Screen Recording and takes no focus. Chromium stops painting a covered window, so a uniform capture is reported as `blank`; `--front` activates the app for the capture and restores the previous frontmost app. Helper processes inside the app's bundle count as the app, because Chromium apps draw their windows from them.

Every input command takes the `shot` token (window id and geometry at capture time) and pixel coordinates in that image, and goes through one `deliver` path. A window that moved, resized or closed is stale. Input is sent only when the window is the topmost one under the (first) point, activating the app if needed; a point still covered afterwards is refused as `not_delivered`. Keystrokes additionally require the app to be frontmost with that window as its front-most ordinary window, because HID keys go to the key window; otherwise they are refused. A key chord is parsed before anything is sent. After the HID-level events, `deliver` warps the pointer back and reactivates the previously frontmost app, reporting each restoration and whether the frontmost app changed (`took_focus`). Delivery is `delivered_unverified`; the caller reads the result from a new capture. None of it counts as background evidence.

## iOS Simulator

A simulated iPhone runs iOS; Device Hub only mirrors part of its accessibility into the Mac tree. Measured on 2026-12-01 with an activation monitor: `AXPress` on an iOS menu button in that mirror opened the menu without activating Device Hub, but the menu items reported success to `AXPress` and did nothing, and mouse events posted to Device Hub's process, with or without the focus-without-raise record, did nothing either. AXe's taps by label and by coordinate opened the menu, the photo picker, selected and deselected a photo and closed the picker, with zero activations and the pointer unchanged. So the simulator gets its own executor rather than a wider bridge: `sim` resolves one booted simulator by name or UDID and runs one AXe command against it as a separate program (AXe is GPL-3.0; open-computer-use does not link it). The command list is closed to input and reading; AXe's own AI agent, remote serving and physical-device commands stay out. Device Hub's own controls, such as the posture buttons, remain ordinary `act` targets.

`sim <device> observe` / `act` put that executor behind the same table: AXe's tree becomes `Element`s, unnamed controls take the name of what they contain (as a screen reader does), and the identity census is the Mac one, except that AXe reports a missing identifier as null rather than as a failed read, so no identifier is unread. A touch is a coordinate, which is weaker than `AXPress` on an element: something can lie on top. Measured the same day, a field's centre was under an open menu's Photos item, so a tap meant for the field opened the photo picker; the picker runs in another process and never appeared in `describe-ui`, so the next table described the app beneath it. Two guards came from that. Before a touch, `act` asks AXe what is at that point and sends nothing unless it belongs to the app and lies inside the chosen element's frame; and `observe` hit-tests the centre of the screen and says in the header when another process covers the app, which also enters the fingerprint. Typed text goes through the iOS keyboard, so `PASTE_TEXT` reads the field back: autocapitalisation turned `hello` into `Hello`, which is reported as `verified: false` with what the field reads. A tap leaves the cursor where it lands, the middle of any text already there, so Command-Down moves it to the end before typing. AXe reports an empty field's placeholder as its value (FerryDrop's password field read `Password (if enabled)`), which is why the read-back accepts the text alone as well as the old value followed by it. The same field had role `AXTextField` and subrole `AXSecureTextField`, so secure fields are recognised by either.

System Settings changes the whole Mac, not one app. `act` lets only navigation (`CLICK`, scrolling, Escape, `WAIT`) through there unless the caller passes `--machine-wide`; everything else is refused before dispatch as `not_delivered`. The flag records that the user approved that change; it is not a capability check.

Scroll operations target a published `AXScrollArea`. Its vertical scroll bar's enabled native page controls and current position supply the supported directions. Execution re-identifies the area and reads the controls again before `AXPress`; position read-back verifies scrolling, while the independent application check establishes navigation or task completion. Protected containers are not traversed. Container descriptions such as a native outline's Sidebar label name the area. The largest-area guess and synthesized wheel-event path are removed.

File-name fields identified by native `AXFilename` are item labels: they are named from that attribute and offer only native row selection. The executor rejects editing requests for them as well. Editing also requires a genuine `AXWindow` surface; Finder's detached rename editor, parented directly to the app, cannot become a document editor simply by appearing in `AXWindows`. This does not classify every text field inside a row as a label; ordinary editable table cells retain field editing.

App-local field focus and selection remain necessary for editing. Keyboard events are addressed to the process and restricted to the existing editing operations. Opening popup/menu buttons is withheld because AppKit can activate the app to show the menu. Already-open menus remain observable. Menu-bar commands are offered only when the target is already active; it is never activated to obtain them.

Native actions can themselves affect focus. Endpoint `took_focus` facts are diagnostic samples, not a continuous guarantee. Acceptance observes macOS activation events independently over the entire task, and reads the resulting application state independently of the caller's own verdict. A transient focus steal fails, even if focus returns before the action reply. A focus fact already returned by input must survive a failed post-action observation.

## Observation and identity

Snapshots include accessible windows and open menus. Control and content publication budgets are separate from the bounded full-surface identity census. Offscreen and zero-size controls are not offered, but unpublished competitors still count toward uniqueness. Unknown competing names and incomplete enumeration prevent identity proof. A fully enumerated surface with only one node of a role has no competing name to resolve. Optional diagnostic-description failures must not invalidate an already-proven role/ID; unknown editable security subroles still fail closed.

Each observation holds bounded references bound to PID plus process start time. Role, label and optional identifier must be unique within the same native surface. An identifier the app answers as absent (`kAXErrorNoValue`, an unsupported attribute, or any other non-fatal answer except `kAXErrorFailure`) is taken as a fact, so that node is not the one carrying an identifier; only a read that failed with `kAXErrorFailure` leaves an empty identifier that might hide any value. Before 2026-12-02 both counted as unknown, and Dou's sidebar 定时任务 button (identifier `clock`) was refused because three offscreen `定时任务.md` chips in the chat, with no identifier, counted as possible matches. Execution re-identifies against a fresh census, so reordered child indices cannot silently select another element. Process replacement invalidates the observation.

AX metadata is batched and cached only for a traversal. Secure classification precedes values and diagnostics; secure descendants are not traversed. Unknown editable subroles are treated as secure. Secure writes skip value read-back and public history excludes their input.

Freshness compares semantic state, including values and selection, without geometry: `act` refuses as `stale` unless the fingerprint the caller chose from still matches, and individual input guards its target. This scope is a heuristic about unrelated changes, not proof they are irrelevant.

## Results and failures

Delivery is `not_delivered`, `delivery_uncertain`, `delivered_unverified` or `delivered_verified`. Only proven pre-dispatch refusal is retry-safe. `act` sends one operation once; uncertain input exits `2` without replay. Window changes show progress, not causation or final task success; only the caller's read-back of the result does.

Read and write AX deadlines are separate. A read failure invalidates the observation. Each command is one process, so a late reply cannot contaminate another request and permission readings are always fresh.

Endpoint focus facts returned by input are reported as `focus_violation` (exit 3) even when the post-action observation fails. A delivered command is not a completed goal, and `took_focus: false` is not full-interval evidence; the acceptance owner observes activation through cleanup.
