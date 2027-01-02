<img src="docs/icon/icon.png" width="96" alt="">

# open-computer-use

**Agents use your Mac's apps in the background, while you keep using yours.**
No screenshots, no pointer, no app brought to the front. Apps inside an [iOS Simulator](#ios-simulator) or on a USB-connected [physical iOS / iPadOS device](#physical-ios-and-ipados-devices) are driven directly over Apple's developer services, also in the background. For the windows the accessibility tree cannot read, a separate [visual fallback](#visual-fallback) does take them, briefly, and says so.

<img src="docs/demo.gif" width="800" alt="An agent reads System Settings as an indexed control table while an editor stays in front, then presses Light: delivered, took_focus false">

<sub>Replayed from one real <code>observe</code> and <code>act</code> on System Settings › Appearance. Indices, labels, states and results are the tool's own output; the window geometry is drawn. The run predates the <code>--machine-wide</code> gate below.</sub>

Most computer-use agents look at the screen and move the mouse, so the Mac is theirs while they work. open-computer-use reads an app through the macOS accessibility tree instead, turns it into a numbered table of the controls the app actually exposes, and acts on one of them through a native bridge that never activates the app.

| Problem | What happens here |
| --- | --- |
| The agent needs your screen and your pointer | Observation is the accessibility tree; execution is `AXPress`, `AXValue` and keys addressed to the app's process. The bridge has no screenshot or mouse event path, and activates nothing except to give you back the app you were in |
| The UI moved between looking and clicking | A target is a reference from one observation, bound to the process instance and re-identified against a fresh census before any input |
| A retry presses the button twice | Each `act` sends its operation at most once and classifies the delivery; an uncertain one exits `2` instead of replaying |
| "Done" is only the model's opinion | Acceptance is the requested result read back from the app, plus an independent record of zero app activations for the whole task |
| Passwords end up in logs | Secure fields are classified before any value is read, and their values are never printed |

## How it fits together

```text
 the app, left in the background
   │ accessibility tree             ▲ AXPress · AXValue · keys to its pid
   ▼                                │
 observe ──► indexed table ──► guarded act ──► observe again
                   │                ▲
                   ▼                │
   a coding agent chooses one operation on one observed target
```

One Swift executable does both ends: its `Bridge` module reads the tree and executes the guarded operation.

Requires macOS 13+, the Swift toolchain (Xcode Command Line Tools, Swift 5.9+), and Accessibility permission for the app that launches the bridge (your terminal, or the agent's host app). Screen Recording is used only by the visual fallback's `screenshot`.

## Drive it from a coding agent

Claude Code, Codex or any agent with a shell can be the decision model itself. No model backend or API key is involved, and the command has no dependencies beyond the system frameworks.

```sh
curl -fsSL https://raw.githubusercontent.com/max1874/open-computer-use/main/install.sh | sh
```

That fetches the latest release into `~/.local/share/open-computer-use/repo` and runs its [`install.sh`](install.sh); rerun the same line to update, add `-s -- v0.1.0` to pin a release, and check with `open-computer-use --version`. To work on it, clone the repository and run `install.sh` from the clone instead; the tool then follows the clone, so a `git pull` is the update.

`install.sh` is idempotent. It compiles `open-computer-use` from the checkout (rebuilt automatically when a source is newer than the binary), puts a launcher in `~/.local/bin`, removes the Python version's uv tool if one is installed, and copies [the skill](skills/open-computer-use/SKILL.md) into `~/.claude/skills` (Claude Code) and `~/.agents/skills` (Codex and other agents) when they exist. Then enable the agent's host app under System Settings › Privacy & Security › Accessibility and check:

```console
$ open-computer-use status
{"accessibility": true, "frontmost": "Otty", "frontmost_pid": 2544, "locked": false, "sandboxed": false}
```

The loop is observe, act, read back:

```console
$ open -g -a TextEdit note.txt              # launch without bringing it forward
$ open-computer-use observe TextEdit
{"app": "TextEdit", "window": "note.txt", "active": false, "fingerprint": "9ff54a0e5b69", "controls": [...]}
{"index": "e1", "role": "TextArea", "operations": ["TYPE_TEXT", "PASTE_TEXT", "KEY_CHORD", "SELECT_TEXT"], "value": "draft\n", "selection": [0, 0]}
...
$ open-computer-use act TextEdit 9ff54a0e5b69 TYPE_TEXT e1 --text '后台写入，没抢焦点。'
{"operation": "TYPE_TEXT", "label": "TextArea", "outcome": "delivered", "delivery": "delivered_verified", "verified": true, "took_focus": false, "mechanism": "AXValue", ...}
{"app": "TextEdit", "window": "note.txt", "active": false, "fingerprint": "a8330d0065a4", ...}
```

`act` runs in a fresh process, observes again and sends nothing unless the fingerprint still matches the observation the operation was chosen from. It then executes through the same guards and prints the outcome followed by the next observation. Text goes in with `--text`, keys with `--key`, selections with `--start` and `--length`; `observe --text` adds the window's visible text.

Exit codes: `0` delivered, `1` refused or stale (nothing sent), `2` uncertain or unconfirmed delivery (read the window, never resend blind), `3` `focus_violation` (the app came forward: stop; `restored` says whether the front was handed back). None of them establishes that the whole task succeeded.

## Operations

| Operation | What it does, in the background |
| --- | --- |
| `PRESS` | `AXPress` on a button, checkbox, row, tab, link or disclosure. Popup and menu-button presses are withheld, because AppKit can activate an app to show a menu |
| `TYPE_TEXT` | Replace a field's contents |
| `PASTE_TEXT` | Insert at the field's selection. Unicode goes in through `AXSelectedText`, falling back to a temporary clipboard that is restored only if no other app changed it meanwhile |
| `SELECT_TEXT` | Select a UTF-16 range in a field |
| `KEY_CHORD` | Send a whitelisted editing key to the target process only. Field focus stays internal to that app |
| `SELECT` | Choose an observed option of a pop-up button |
| `CLICK` | Native row selection where the app supports it, never a mouse click. It has moved through System Settings' sidebar; it does not open an arbitrary Finder file |
| `MENU` | Run a menu-bar command. Offered only when the app is already active: the bridge never raises it to read a menu. Already-open menus are always observable |
| `SCROLL_UP` / `SCROLL_DOWN` | Page an observed scroll area, such as a sidebar or document, through its native scroll bar's page control |
| `PRESS_RETURN`, `PRESS_ESCAPE`, `WAIT` | Targetless controls |

**System Settings changes the whole Mac, not one app**, so only navigation (`CLICK`, scrolling, `PRESS_ESCAPE`, `WAIT`) runs there by default. Anything else is refused before dispatch as `not_delivered` until the caller passes `--machine-wide`, which states that the user agreed to that change.

File names identified by `AXFilename` offer selection only, never editing or renaming; other editable table cells keep their editing operations. The background executor has no activation flags, host-specific execution, mouse input, dragging or screenshots. A window it cannot read stops there; taking the screen does not make it a background task, which is why the visual fallback is a separate route the caller chooses.

## Visual fallback

Some windows publish no accessibility tree: Chromium/CEF surfaces such as Steam's client answer `observe` with an error or an empty table. After `observe` has shown that, a caller can switch to pixels:

```console
$ open-computer-use screenshot Steam --front
{"app": "Steam", "image": "/tmp/open-computer-use-….png", "scale": 2, "shot": "<shot>", "took_focus": true, "restored": {"frontmost": true}, "window": {...}, "windows": [...]}
$ open-computer-use click Steam <shot> <x> <y>
{"outcome": "delivered", "delivery": "delivered_unverified", "took_focus": true, "points": [...], "restored": {"frontmost": true}, ...}
```

| Command | Does |
| --- | --- |
| `screenshot <app> [--window ID] [--front]` | Capture one window and print its geometry, its `shot` token and the app's other windows |
| `click <app> <shot> <x> <y> [--right] [--double]` | Click, secondary-click or double-click a pixel of that image |
| `scroll <app> <shot> <x> <y> <lines>` | Scroll at a pixel; positive lines scroll down |
| `drag <app> <shot> <x1> <y1> <x2> <y2>` | Press at one pixel, move to the other, release |
| `type <app> <shot> --text <text>` / `--key <chord>` | Type text, or press one chord such as `return`, `cmd+a`, `shift+tab`, into that window |

This is not background work. Input moves the real pointer and brings the app forward when the window is covered (keystrokes always need it in front), then puts the pointer and the previously frontmost app back. `screenshot` alone takes nothing, but Chromium stops painting a covered window, so a capture that drew nothing reports `"blank": true`; `--front` brings the app forward for the capture and back. The `shot` token binds input to the window geometry the caller looked at: a moved, resized or closed window is stale, a point another window still covers after activation is refused, and typing is refused unless that window has the keyboard, so nothing is sent in those cases. Input can only claim `delivered_unverified`; read the result with a new screenshot. On real Steam the refusals, the capture, clicking and scrolling were exercised (December 2026); dragging and typing into it were not. Exit codes: `0` captured or delivered, `1` refused. Text passes through process arguments, so never type a secret.

The fallback is its own module (`Sources/Pointer`); the bridge module does not depend on it, so it cannot reach it.

## iOS Simulator

The app inside a simulator is iOS, not a Mac app. Device Hub mirrors part of its screen into the Mac accessibility tree, enough to read it and press Device Hub's own controls (device list, posture buttons), but not enough to drive it: pressing an iOS menu button opens the menu, and its items then ignore `AXPress`, as do mouse events posted to Device Hub. `sim` speaks to the simulator itself instead, over the services Device Hub uses: it reads the simulated app's own accessibility tree and sends touches, keys and buttons into the simulator. No Mac window, pointer or activation is involved, so this stays background work, and it needs nothing installed beside Xcode.

`sim <device> observe` and `sim <device> act` give the simulated screen the same table, fingerprint and outcome contract as a Mac window:

```console
$ open-computer-use sim Ferry observe
{"app": "FerryDrop", "device": "Ferry", "fingerprint": "66f9dff61ddf", "controls": ["WAIT"]}
{"index": "e1", "role": "Button", "label": "Change Server", "operations": ["PRESS"]}
{"index": "e3", "role": "Button", "label": "Attach file", "operations": ["PRESS"]}
{"index": "e4", "role": "TextArea", "label": "Message", "operations": ["PASTE_TEXT"]}
$ open-computer-use sim Ferry act 66f9dff61ddf PASTE_TEXT e4 --text 'Ferry 42'
{"operation": "PASTE_TEXT", "label": "Message", "outcome": "delivered", "delivery": "delivered_verified", "verified": true, "took_focus": false, ...}
```

The table follows the same identity rules as a Mac window: an element that shares its role, name and identifier with another is listed but offers nothing. `PRESS` taps the centre of the element's frame in the tree the fingerprint was just checked against, or the switch at the end of a row that carries its label; `PASTE_TEXT` taps the field, moves the cursor to the end of its text (Command-Down) and types there, then reads the field back, so iOS autocorrection or capitalisation shows up as `verified: false` with what the field now reads. An empty field may report its placeholder as its value; the read-back accepts either the text alone or the old value followed by it. A password field is recognised by its subrole as well as its role, and its value is never shown or read back. The tree is only the app's own, while a touch lands on whatever is on top, so before every touch `act` asks what lies at that point: if it belongs to another process (the photo picker, an alert) or to anything other than that element and what it contains (an open menu over the control, another button inside a cell), the touch is refused and nothing is sent. `observe` also says in the header when another process covers the app. Typing presses the keys of a US keyboard, so a text with any other character in it is refused before the field is touched.

Any other first word is one command from a closed list:

```console
$ open-computer-use sim Ferry screenshot --output screen.png
$ open-computer-use sim "iPhone Duo" hinge set closed
```

The first argument is a booted simulator's name or UDID; a name two booted simulators share is refused. One command at a time reads a simulator and one touches it; a second is refused at once rather than queued, so a script that runs away cannot pile up work on the Mac. Coordinates are points of the screen as it is held.

| Command | Takes |
| --- | --- |
| `describe-ui` | `--minimal-keys`, `--point x,y` |
| `displays` | nothing |
| `screenshot` | `--output PATH` |
| `tap` | `-x -y`, or one of `--id`, `--label`, `--value` with `--element-type`, `--wait-timeout`, `--poll-interval`; `--hold`, `--count 2`, `--touches 2` |
| `touch` | `-x -y --down --up --delay S`: a finger held that long. It lifts when its command ends, so `--down` alone is refused; run what should see it held beside it |
| `swipe`, `drag` | `--start-x --start-y --end-x --end-y --duration`; `swipe --delta`, `drag --steps --hold` |
| `draw` | two or more `x,y`, `--duration`, `--close` |
| `gesture` | `scroll-up`, `scroll-down`, `scroll-left`, `scroll-right`, `swipe-from-left-edge`, `swipe-from-right-edge`, `swipe-from-top-edge`, `swipe-from-bottom-edge`, `swipe-from-top-right-corner`, `pinch --scale`, `rotate --degrees` |
| `type` | the text, `--stdin` or `--file PATH` |
| `key`, `key-sequence`, `key-combo` | HID keycodes: `key 41`, `--keycodes 4,5 --delay`, `--modifiers 227 --key 4` |
| `button` | `home`, `lock`, `side-button`, `siri`, `apple-pay` |
| `slider` | `--id` or `--label`, and `--value 0-100` |
| `hinge`, `rotate` | a folding iPhone only: `hinge read`, `hinge set closed`, `tabletop`, `open` or degrees; `rotate left` or `right` |
| `batch` | `--step "tap --id Save" --step "sleep 0.5"` or `--stdin`; stops at the first failure unless `--continue-on-error` |

Each prints `{"command", "data": {"result"}, "didError"}`. `"didError": false` means the input was sent, not that the task is done: read the screen back. An error carries a `message` and its `delivery`; after `delivery_uncertain`, read the screen before anything else. `slider` reads the value back and corrects its own drag. A swipe up from the bottom edge does not go home; `button home` does. The commands in the table and the shape of their results are those of [AXe](https://github.com/cameroncooke/AXe), which this route ran as a separate program until 2026-12-24; what is not in the table is gone.

## Physical iOS and iPadOS devices

`device` drives a paired, USB-connected iPhone or iPad (Developer Mode enabled) directly over CoreDevice's RemoteXPC services — no Mac window, no pointer movement, no app activation, no VPN and no `sudo`. It connects through `usbmuxd` and `CoreDeviceProxy` over a userspace TCP/IPv6 tunnel (`device-helper`, built in Rust with [jkcoxson/idevice](https://github.com/jkcoxson/idevice)), holds the `com.apple.coredevice.displayservice` media-stream authentication gate open while sending HID events (`universalhidservice` for touch and virtual USB keyboard, `hid.indigo` for hardware buttons), and captures lossless PNG/JPEG frames through `screencaptureservice`.

```console
$ open-computer-use device list
$ open-computer-use device "iPad Pro" screenshot -o screen.png
$ open-computer-use device "iPad Pro" tap -x 1796 -y 550
$ open-computer-use device "iPad Pro" batch --step "tap -x 1000 -y 1130" --step "sleep 0.5" --step "type 'hello'" --step "screenshot -o after.png"
```

`<device>` is a connected device's unique name or UDID; an ambiguous name is refused. Only one command runs against a given physical device at a time; a second is refused immediately rather than queued. Coordinates default to pixels of the current oriented screenshot (`--space pixels`); the helper queries `com.apple.coredevice.devicecontrol` orientation, checks it against the screenshot aspect ratio, and maps display pixels into the touchscreen's native portrait digitizer space (`0..65535`). Pass `--space normalized` (`0.0..1.0`) or `--space raw` (`0..65535`) when needed. `batch` runs every step over one `CoreDeviceProxy` and `displayservice` session. Exit codes match `act`: `0` completed, `1` refused (`not_delivered`), `2` uncertain delivery (`delivery_uncertain`, read the screen before retrying).

| Command | Takes |
| --- | --- |
| `list` | nothing; lists connected physical devices with UDID, name, OS version and USB/network transport |
| `info` | nothing; returns pixel dimensions, orientation and registered HID surfaces |
| `screenshot` | `-o` / `--output PATH`, `--format png\|jpeg` |
| `tap` | `-x -y`, `--space pixels\|normalized\|raw` (`--normalized`), `--hold S`, `--count 1\|2`, `--touches 1\|2` |
| `touch` | `-x -y --down --up --delay S` (long press) |
| `swipe`, `drag` | `--start-x --start-y --end-x --end-y --duration S --steps N` (`drag --hold S`) |
| `type` | US-keyboard text, `--stdin` or `--file PATH` (checked before any key is pressed) |
| `key`, `key-combo` | named key (`return`, `esc`, `backspace`, `tab`, `up`, …) or HID usage (`0x28`), `--chord cmd+a` or `--modifiers --key` |
| `button` | `home`, `lock`, `power`, `side-button`, `volume-up`, `volume-down`, `mute`, `siri`, `--duration S` |
| `rotate` | `left` or `right` |
| `batch` | `--step "..."` or `--stdin`, `--continue-on-error`; supports `sleep S` and all commands above in one session |

Requires the Rust toolchain (`cargo`) the first time `device` is invoked (rebuilt automatically by `bin/open-computer-use` when `device-helper/` changes). Verified on iPad Pro 11-inch (M4), iPadOS 27.2.1 in landscape (`2420x1668`): wake, unlock via `button home`, orientation-mapped `tap`, `swipe`, virtual keyboard `type`, `key-combo --chord cmd+a`, `key backspace` and `screenshot`, with zero Mac app activations.

## Guarantees

Every outcome carries a `delivery`. Only a refusal proven to precede any input is `not_delivered`; a bridge result without one counts as delivered, and an error after input started can never become a refusal.

| Delivery | Evidence | Retry |
| --- | --- | --- |
| `not_delivered` | Refused before any input | `safe` |
| `delivery_uncertain` | Input may have arrived; no reliable reply | `unsafe` |
| `delivered_unverified` | Input sent; outcome unconfirmed | `unsafe` |
| `delivered_verified` | The value or checkbox state read back matched | `unsafe` |

- **Once only.** `act` sends at most one operation and never replays it; an uncertain delivery exits `2` so the caller reads the window before anything else. Verified delivery is not the same as a finished task.
- **Identity.** Targets are bound to the process PID and start time. Role, name and optional native identifier must be unique across the captured surface, including unpublished nodes; an incomplete or ambiguous identity is not executable, and a changed child path alone cannot select another control.
- **One process per command.** AX metadata is batched per traversal, with separate read and write deadlines. Each `observe` or `act` is its own process, so no observation, permission reading or in-flight input outlives it, and nothing is replayed. An Electron app such as Slack is asked once per launch to publish its controls, which makes the first `observe` take 3 s longer.
- **Secrets.** Secure fields are classified before value reads; their values and descendants are omitted and their writes skip read-back. Text given with `--text` passes through process arguments and the caller's transcript, so never type a secret that way.
- **Focus.** One `act` listens for macOS activation events from before its input until the app has settled. If the target comes forward, even for a moment, the operation is a `focus_violation` (exit `3`) with `took_focus: true`, and the front goes back to the app you were in, unless you had just clicked or held Command and may have switched yourself. That shortens a theft, it does not undo it: a key typed in between can land in the wrong app, so acceptance still listens across the whole task and one activation fails it.

## Limits

- One app per run, including its accessible windows and open menus. Cross-app work needs an outer coordinator.
- Control and content publication budgets are separate from the identity census limit; an incomplete observation says so.
- The caller's task success varies independently of reliable execution.

See [remaining boundaries](todo.md).

## Verification

Acceptance is a real task in a real app: the requested result read back from the app, plus a record of macOS activation events from setup through cleanup with zero activations of the target. [Comparable projects](docs/comparison.md) has the latest such run. CI runs the native-source guards, the Swift build and the Swift contract tests, which do not replace a real background task.

## Read the implementation

| Module | Responsibility |
| --- | --- |
| `Sources/Core` | The observed action table, choice resolution, delivery outcomes and printing, shared by every executor |
| `Sources/Bridge` | Native observation, identity and guarded background execution on a Mac app |
| `Sources/Simulator` | The same table and guarded touch for an app in an iOS Simulator, over the services Device Hub uses |
| `Sources/Device` | CLI contract, device resolution, locking and validation for physical iOS / iPadOS devices |
| `device-helper` | Companion Rust helper (`ocu-device`, backed by `jkcoxson/idevice`) speaking CoreDeviceProxy, displayservice, UniversalHID, Indigo and ScreenCapture |
| `Sources/Pointer` | The visual fallback: window capture and guarded pointer and keyboard input that restore pointer and focus |
| `Sources/open-computer-use` | The command line: `observe` / `act`, the visual-fallback commands, `sim` and `device` |

The bridge depends only on Core, so the compiler keeps the pointer, the simulator and the physical-device route out of its reach.

The [design notes](docs/design.md) explain each boundary; [comparable projects](docs/comparison.md) covers how it differs from similar tools. Inspired by [browser-use/jev-ultrafast](https://github.com/browser-use/jev-ultrafast). The simulator route is derived from AXe 2.0.4 and [idb](https://github.com/facebook/idb), both MIT. The physical-device helper uses [jkcoxson/idevice](https://github.com/jkcoxson/idevice) (MIT). MIT licensed; see [LICENSE](LICENSE).
