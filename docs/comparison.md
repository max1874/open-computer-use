# Comparable projects

Read against source, not only README. Update an entry when its project or ours changes a claim below.

## vercel-labs/agent-desktop

[agent-desktop](https://github.com/vercel-labs/agent-desktop) (Vercel Labs, Rust, Apache-2.0, started 2026-02) is the closest project: a computer-use CLI that reads the OS accessibility tree and acts on refs, with no model inside. Read at commit `b43ac4f` (2026-11-05).

**Shared design.** Both observe the accessibility tree instead of pixels, bind every target to the observation that produced it and refuse stale or ambiguous ones, act headless by default through semantic AX actions, and send keys to the target process (`CGEventPostToPid`). Both classify delivery so that only an undelivered action may be retried (`crates/core/src/actions/delivery_semantics.rs`: `NotDelivered` is `safe`, uncertain or delivered is `unsafe`). Both mark secure text fields and omit their values. Neither has a model inside: a coding agent decides each step through a skill (its `jev-desktop`, our `open-computer-use`). Its real-app acceptance (`tests/real-apps/acceptance-v1.md`, frozen 2026-09-20) uses the same method as ours: independent readback from the app, plus `NSWorkspace` activation and input-event counters recorded through each action (`tests/real-apps/headless_probe.swift`); it reports "Overall measured score: not established".

**Where it is broader.** macOS, Windows (UI Automation) and Linux (AT-SPI); about 60 commands covering windows, notifications, clipboard, waits and batches; an MCP server and a C library; npm and Homebrew distribution.

**Where the contract differs.**

| | agent-desktop | open-computer-use |
| --- | --- | --- |
| Focus | Headless is the default; `--headed` enables `screenshot` plus coordinate `mouse-click`, `hover` and `drag`, and `focus-window` and app activation exist as escape hatches | The bridge has no activation, pointer or screenshot path. Since 2026-12-01 a separate helper (`screenshot` / `click`) covers windows with no accessibility tree; it restores pointer and frontmost app and reports `took_focus` |
| Acceptance | Same method in `tests/real-apps`; no measured score published | Same method, run by hand per change; the side-by-side run below |
| Action space | Wide, one command per capability | `observe` / `act`; a new operation is measured against tasks that do not need it |
| iOS Simulator | None | `sim` reads and touches one booted simulator directly, in the background |
| Whole-Mac changes | No gate found | System Settings runs navigation only unless the caller passes `--machine-wide` |

What to watch: the method is shared, so the comparison that matters is a measured one. If agent-desktop publishes task results with zero activations, our remaining distinctions are the System Settings gate, the iOS Simulator route, focus restoration after the visual fallback and the smaller action space. Background double-click, triple-click, hover and drag need `--headed` in agent-desktop and are absent here; neither project does them without activation.

### Side-by-side run, 2026-12-01 and 12-02

Four tasks a shell cannot reach, each run once per tool by a separate Claude Code driver given the same brief: use only that tool, background route first, never send, submit or change a setting, leave each app as found. agent-desktop was 1.4.0. An `NSWorkspace` activation monitor ran through each tool's whole run, and each result was read back from the app.

| Task | open-computer-use | agent-desktop 1.4.0 |
| --- | --- | --- |
| Ferry (iOS app in the Simulator): attach a library photo to the composer, then remove it | Pass, background, through `sim` | Fail: the attach menu opened, but its Photos item ignored headless `AXPress`, and headed clicks on it did nothing in the simulator view |
| Dou (SwiftUI): open the sidebar's 定时任务 panel, read the first item, go back | Pass; the button came back `identity_proven: false`, so one visual-fallback click opened it (frontmost app restored) and `PRESS` closed it | Pass, background, headless `AXPress` |
| Home: read the first accessory and its state | Pass, background | Pass, background (Home was not running; it launched and quit it without an activation) |
| Steam (CEF, no tree): read whether "Sign in to friends when Steam starts" is on | Pass through the visual fallback; frontmost app restored after each input | Pass with three `--headed` steps; Steam's helper was left frontmost |

Both read the same answers (今天 22:00 明日天气; 灯 in 客厅, Unavailable; the Steam setting on). Completed: 4 of 4 here, 3 of 4 for agent-desktop; fully in the background: two each, not the same two. One run per task gives direction, not a score; the drivers and the apps' starting states also differed between runs. The gap found on our side was identity proof on Dou's sidebar button, which agent-desktop pressed safely in the background; since #26 `PRESS` opens it in the background here too. Evidence (logs, activation records) is kept outside the repository.

### Real-app sample, 2026-12-01

One task each, not a benchmark. In Dou (a native SwiftUI app), opening a sidebar panel: our `PRESS` delivered in the background and the panel read back, with no activation of Dou; agent-desktop 1.3.1's headless `click` refused the same button as `not actionable: live offscreen state is true` and asked for a physical route. Why it judged a visible button offscreen was not investigated. In Steam's CEF client both read nothing (ours `-25200`, agent-desktop `list-windows` empty); only a screenshot-and-click route works there, which agent-desktop had behind `--headed` and we added as the visual fallback.

### Background mouse probe, 2026-11-10

A throwaway Swift probe sent synthetic mouse events to one process while another app stayed frontmost, and read each result back from the app (window title, file on disk, `AXSelectedTextRange`) with an activation observer running.

- Window number in fields 91/92, with or without the private `CGEventSetWindowLocation`, `SLEventPostToPid`, or a HID or private-state source: no effect in any case (24 attempts), zero activations.
- Window number in field 51 plus field 58, posted with public `CGEventPostToPid`, the recipe measured in [callstack/agent-device#3213](https://github.com/callstack/agent-device/issues/3213) (item 13, credited there to cua): TextEdit triple-click selected the line, zero activations, pointer unchanged. Finder double-click to open a folder failed at the name, icon, row edge and row centre. Drags failed in both apps; #3213 measured drags as needing the private focus-without-raise call (`SLPSPostEventRecordTo`), which makes the app AppKit-active while the frontmost app stays unchanged.
- Finder's `AXOpen` on the row is unsupported (-25205); `AXConfirm` succeeds and does nothing. Selecting the row and posting Cmd-Down to Finder's pid does not open it either.

With the private focus-without-raise record (`SLPSPostEventRecordTo` to the window's process, both the desktopctl `0x0D` record and yabai's make-key pair) before the fields 51/58 post: Finder double-click opened the folder and TextEdit triple-click selected the line, each twice, with the frontmost app, menu-bar owner and window stacking unchanged and no activation notification. Drags still failed: Finder file-into-folder in four attempts, TextEdit drag-select in two (a third was invalidated when the screen locked mid-run). Not measured: where a real keystroke goes right after the focus record. The test beds (open a folder, select a line) are terminal-reachable, so these runs establish the input mechanism, not a product need; no task without a terminal route has yet been shown to need double-click.

agent-desktop does not set field 51 (`crates/macos/src/input/mouse/mod.rs` sets only the click state), which is why its double-click, triple-click and secondary click need `--headed`.
