# open-computer-use ⌘

**Agents use your Mac's apps in the background, while you keep using yours.**
No screenshots, no pointer, no app brought to the front. Apps inside an [iOS Simulator](#ios-simulator) are driven through the simulator itself, also in the background. For the windows the accessibility tree cannot read, a separate [visual fallback](#visual-fallback) does take them, briefly, and says so.

<img src="docs/demo.gif" width="800" alt="An agent reads System Settings as an indexed control table while an editor stays in front, then presses Light: delivered, took_focus false">

<sub>Replayed from one real <code>observe</code> and <code>act</code> on System Settings › Appearance. Indices, labels, states and results are the tool's own output; the window geometry is drawn. The run predates the <code>--machine-wide</code> gate below.</sub>

Most computer-use agents look at the screen and move the mouse, so the Mac is theirs while they work. open-computer-use reads an app through the macOS accessibility tree instead, turns it into a numbered table of the controls the app actually exposes, and acts on one of them through a native bridge that never activates the app.

| Problem | What happens here |
| --- | --- |
| The agent needs your screen and your pointer | Observation is the accessibility tree; execution is `AXPress`, `AXValue` and keys addressed to the app's process. No screenshot, mouse event or activation path exists in the bridge |
| The UI moved between looking and clicking | A target is a reference from one observation, bound to the process instance and re-identified against a fresh census before any input |
| A retry presses the button twice | Each decision executes at most once. Delivery is recorded before the result is read, and an uncertain delivery stops instead of replaying |
| "Done" is only the model's opinion | Acceptance is the requested result read back from the app, plus an independent record of zero app activations for the whole task |
| Passwords end up in logs | Secure fields are classified before any value is read; their values are omitted and typed input is redacted from history |

## How it fits together

```text
 the app, left in the background
   │ accessibility tree             ▲ AXPress · AXValue · keys to its pid
   ▼                                │
 observe ──► indexed table ──► guarded act ──► observe again
                   │                ▲
                   ▼                │
   decision: one operation on one observed target
   ├─ a coding agent:     open-computer-use observe / act
   └─ the built-in Agent: one model request per step
```

`axbridge` (Swift) does both ends: it reads the tree and executes the guarded operation.

Requires macOS, Python 3.11+, [uv](https://docs.astral.sh/uv/), the Swift toolchain (Xcode Command Line Tools), and Accessibility permission for the app that launches the bridge (your terminal, or the agent's host app). Screen Recording is used only by the visual fallback's `screenshot`.

## Drive it from a coding agent

Claude Code, Codex or any agent with a shell can be the decision model itself. No model backend or API key is involved, and the CLI has no Python runtime dependencies.

```sh
curl -fsSL https://raw.githubusercontent.com/max1874/open-computer-use/main/install.sh | sh
```

That fetches the latest release into `~/.local/share/open-computer-use/repo` and runs its [`install.sh`](install.sh); rerun the same line to update, add `-s -- v0.1.0` to pin a release, and check with `open-computer-use --version`. To work on it, clone the repository and run `install.sh` from the clone instead; the tool then follows the clone, so a `git pull` is the update.

`install.sh` is idempotent. It compiles the bridge, installs `open-computer-use` as an editable uv tool and copies [the skill](skills/open-computer-use/SKILL.md) into `~/.claude/skills` (Claude Code) and `~/.agents/skills` (Codex and other agents) when they exist. Then enable the agent's host app under System Settings › Privacy & Security › Accessibility and check:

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

`act` starts a fresh bridge, observes again and sends nothing unless the fingerprint still matches the observation the operation was chosen from. It then executes through the same guards and prints the outcome followed by the next observation. Text goes in with `--text`, keys with `--key`, selections with `--start` and `--length`; `observe --text` adds the window's visible text.

Exit codes: `0` delivered, `1` refused or stale (nothing sent), `2` uncertain or unconfirmed delivery (read the window, never resend blind), `3` `focus_violation` (the app came forward: stop). None of them establishes that the whole task succeeded.

## Or give the built-in agent a goal

One app, one natural-language goal. Each step is one model request that chooses the operation, its observed target, any text to enter and a risk rating.

```sh
uv sync --extra agent
uv run --extra agent --env-file .env python examples/run.py \
  --app TextEdit --goal 'Replace the document text with a haiku about rain.'
```

Configure an OpenAI-compatible decision backend in the ignored `.env`:

```dotenv
DECISION_BASE_URL=https://api.deepseek.com/v1
DECISION_MODEL=deepseek-flash
DECISION_API_KEY=your-key
```

From Python, with the result checked in the app rather than taken from the model:

```python
from open_computer_use import Agent

sentence = "A small task, completed in the background."

def reached(page):
    return any(e.get("value") == sentence for e in page["elements"])

with Agent("TextEdit", f"Replace the document with exactly '{sentence}'.", verify=reached) as agent:
    for state in agent.run():
        print(state["status"])
    print(agent.state["verified"])
```

`verify` receives the final observation: `True` confirms the goal, `False` rejects `DONE`, and `None` means the result could not be judged. Without it, `DONE` is the model's claim. `verified` covers the goal only, not the background interval: an optional `focus_check` callback connects your own full-task activation monitor (`True` clear so far, `False` an activation was recorded, `None` unavailable), and a violation or an unavailable configured monitor stops before further input. Keep monitoring through cleanup before accepting the task.

Operations rated `risk >= 0.5` are held. Inspect the decision before calling `agent.approve_pending()`, or pass an `approve(decision)` callback. The rating comes from the same request and the same model; it is not an independent safety reviewer.

`uv run --extra agent --env-file .env open-computer-use inspect` serves a local inspector at `http://127.0.0.1:8767` with the element table, the pending decision, its risk and the executed history. It binds to loopback and requires its startup token for changes.

<details>
<summary>More backend settings</summary>

- **Jev** answers structured choice heads instead of writing JSON: set `JEV_API_KEY`, optionally `JEV_BASE_URL` and `JEV_MODEL`. Jev cannot write field values; `TEXT_MODEL_API_KEY`, `TEXT_MODEL_BASE_URL` and `TEXT_MODEL` configure that helper and fall back to the decision backend's settings.
- The chat backend uses JSON schema or JSON object responses. `DECISION_RESPONSE_FORMAT=json_schema` or `json_object` overrides provider detection; `DECISION_REASONING=default` keeps the provider's reasoning behaviour. No token logprobs are requested.
- The built-in agent and the inspector live in the optional `agent` extra (`pip install "open-computer-use[agent]"` or `uv sync --extra agent`).
- The product reads only environment variables the user configured.

</details>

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
| `DONE`, `BLOCKED` | Built-in agent only: the model's verdict |

**System Settings changes the whole Mac, not one app**, so only navigation (`CLICK`, scrolling, `PRESS_ESCAPE`, `WAIT`) runs there by default. Anything else is refused before dispatch as `not_delivered` until the caller passes `--machine-wide` (`machine_wide=True` in Python), which states that the user agreed to that change.

File names identified by `AXFilename` offer selection only, never editing or renaming; other editable table cells keep their editing operations. The background executor has no activation flags, host-specific execution, mouse input, dragging or screenshots. A window it cannot read stops there; taking the screen does not make it a background task, which is why the visual fallback is a separate route the caller chooses.

## Visual fallback

Some windows publish no accessibility tree: Chromium/CEF surfaces such as Steam's client answer `observe` with an error or an empty table. After `observe` has shown that, a caller can switch to pixels:

```console
$ open-computer-use screenshot Steam --front
{"app": "Steam", "image": "/tmp/open-computer-use-….png", "scale": 2, "shot": "SHOT", "took_focus": true, "restored": {"frontmost": true}, "window": {...}, "windows": [...]}
$ open-computer-use click Steam SHOT X Y
{"outcome": "delivered", "delivery": "delivered_unverified", "took_focus": true, "points": [...], "restored": {"frontmost": true}, ...}
```

| Command | Does |
| --- | --- |
| `screenshot <app> [--window ID] [--front]` | Capture one window and print its geometry, its `shot` token and the app's other windows |
| `click <app> <shot> <x> <y> [--right] [--double]` | Click, secondary-click or double-click a pixel of that image |
| `scroll <app> <shot> <x> <y> <lines>` | Scroll at a pixel; positive lines scroll down |
| `drag <app> <shot> <x1> <y1> <x2> <y2>` | Press at one pixel, move to the other, release |
| `type <app> <shot> --text <text>` / `--key <chord>` | Type text, or press one chord such as `return`, `cmd+a`, `shift+tab`, into that window |

This is not background work. Input moves the real pointer and brings the app forward when the window is covered (keystrokes always need it in front), then puts the pointer and the previously frontmost app back. `screenshot` alone takes nothing, but Chromium stops painting a covered window, so a capture that drew nothing reports `"blank": true`; `--front` brings the app forward for the capture and back. The `shot` token binds input to the window geometry the caller looked at: a moved, resized or closed window is stale, a point another window still covers after activation is refused, and typing is refused unless that window has the keyboard, so nothing is sent in those cases. Input can only claim `delivered_unverified`; read the result with a new screenshot. Exit codes: `0` captured or delivered, `1` refused. Text passes through process arguments, so never type a secret.

The fallback is its own helper (`pointer.swift`), not part of the bridge, and the built-in agent never calls it.

## iOS Simulator

The app inside a simulator is iOS, not a Mac app. Device Hub mirrors part of its screen into the Mac accessibility tree, enough to read it and press Device Hub's own controls (device list, posture buttons), but not enough to drive it: pressing an iOS menu button opens the menu, and its items then ignore `AXPress`, as do mouse events posted to Device Hub. `sim` hands the simulator to [AXe](https://github.com/cameroncooke/AXe) instead, which injects touches and keys into the simulator itself. No Mac window, pointer or activation is involved, so this stays background work.

```console
$ open-computer-use sim Ferry tap --label "Attach file"
{"command":"tap","data":{"result":{"outcome":"completed"}, ...},"didError":false, ...}
$ open-computer-use sim Ferry screenshot --output screen.png
$ open-computer-use sim "iPhone Duo" hinge set closed
```

The first argument is a booted simulator's name or UDID; a name two booted simulators share is refused. The rest is one AXe command, passed through unchanged: `describe-ui`, `displays`, `screenshot`, `tap`, `touch`, `swipe`, `drag`, `draw`, `gesture`, `type`, `key`, `key-sequence`, `key-combo`, `button`, `slider`, `hinge`, `rotate` or `batch` (see `axe help <command>`). Coordinates are points; `displays` gives the screen size. Out-of-process screens such as the photo picker are not in `describe-ui`, so they take coordinates from a screenshot. AXe's other commands (its own AI agent, remote serving, physical devices, shutdown) are not reachable here. Output is AXe's JSON; exit `1` is a failure or a refusal, and `"didError": false` means the input was sent, not that the task is done: read the screen back. AXe is a separate install (`brew install cameroncooke/axe/axe`, GPL-3.0) that open-computer-use calls as a program.

## Guarantees

Every action result and bridge exception carries a `disposition`. A reply that lacks or contradicts it is a protocol failure: the bridge is reset, the in-flight mutation stays uncertain and nothing is replayed. An `AXBRIDGE_BIN` override must speak the current protocol.

| Delivery | Evidence | Retry |
| --- | --- | --- |
| `not_delivered` | Refused before any input | `safe` |
| `delivery_uncertain` | Input may have arrived; no reliable reply | `unsafe` |
| `delivered_unverified` | Input sent; outcome unconfirmed | `unsafe` |
| `delivered_verified` | The value or checkbox state read back matched | `unsafe` |

- **Once only.** A decision is consumed before input and its execution recorded before its result is read. A mutation is never replayed; unknown delivery stops the run with its history intact. Verified delivery is not the same as a finished task.
- **Identity.** Targets are bound to the process PID and start time. Role, name and optional native identifier must be unique across the captured surface, including unpublished nodes; an incomplete or ambiguous identity is not executable, and a changed child path alone cannot select another control.
- **Transport.** AX metadata is batched per traversal, with separate read and write deadlines. A broken transport discards the helper; the next request starts a new one without replaying old input. Permission probes run in a fresh process.
- **Secrets.** Secure fields are classified before value reads; their values and descendants are omitted and generated input is removed from public decisions and history. A secret the caller writes into the goal itself is not scrubbed.
- **Focus.** `took_focus` samples the endpoints of one operation; a known `true`, even one returned with a post-dispatch error, stops the built-in agent. Native APIs can still have app-specific side effects, so acceptance listens for macOS activation events across the whole task: a transient activation fails it, even if focus returns before the reply.

## Limits

- One app per run, including its accessible windows and open menus. Cross-app work needs an outer coordinator.
- Control and content publication budgets are separate from the identity census limit; an incomplete observation says so.
- The built-in agent stops at 40 operations, 80 decisions, three consecutive operations that change nothing, or before delivering the same action a third time on the same observed state (`WAIT` excepted). A stop is `blocked`, never success, and changing or unobserved state can evade the heuristic.
- A model's task success varies independently of reliable execution.

See [remaining boundaries](todo.md).

## Verification

`examples/calculator.py` runs one task through the shared acceptance runner (pass `--max-calls`, `--usage-file` and `--output` for your approved batch; `--goal` and `--expect` customise it). `examples/textedit.py` edits an already-open disposable document and reports its goal reading only. [The background acceptance runner](evals/README.md) keeps 16 task definitions, reads real app results independently and requires a complete activation-event record through cleanup; it leaves already-running user apps alone and records unavailable cases explicitly. Historical scores are not current results.

`scripts/mock_model.py` is a loopback stand-in for exercising transport and execution without paid model calls; it proves nothing about model intelligence. CI runs the Python contracts, native-source guards and the Swift build, which do not replace a real background task.

## Read the implementation

| File | Responsibility |
| --- | --- |
| `axbridge.swift` | Native observation, identity and guarded background execution |
| `desktop.py` | Long-lived bridge, delivery failures and settle policy |
| `actions.py` | Observed action table and answer schema |
| `model.py` | Decision backends and field-value helper |
| `agent.py` | Prediction, risk approval, once-only execution and history |
| `pointer.swift` | The visual fallback: window capture and guarded pointer and keyboard input that restore pointer and focus |
| `cli.py` | `observe` / `act` for an agent acting as the decision model, plus the visual-fallback commands and `sim` |
| `demo.py` | Local inspector |

The [design notes](docs/design.md) explain each boundary; [comparable projects](docs/comparison.md) covers how it differs from similar tools. Inspired by [browser-use/jev-ultrafast](https://github.com/browser-use/jev-ultrafast). MIT licensed; see [LICENSE](LICENSE).
