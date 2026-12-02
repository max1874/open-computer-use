# Remaining boundaries

- **One app per run.** Accessible windows and open menus are included; in a simulator, a system sheet from another process is detected but not read, so it is worked by screenshot and coordinates; cross-app workflows require an outer coordinator.
- **Native background capabilities vary.** `CLICK` selects an observed native row where supported. Dragging is outside the product scope. A window with no accessibility tree has only the visual fallback, which takes focus and the pointer by design; a background capability must still complete its task without taking focus, and the fallback is not equivalent.
- **App actions can affect focus.** The bridge never activates an app or moves the pointer. A full-run activation-event record is still required alongside the intended application result. Endpoint `took_focus` alone cannot prove absence of transient focus theft.
- **The caller's planning varies.** Reliable delivery does not establish good planning by the coding agent that chooses each step.

Identity proof, process binding, batched metadata, deadlines, one process per command, secure-field redaction and native field editing remain part of the supported execution path. CI covers their declared contracts, the Swift build and the Swift contract tests; actual background task completion is verified in the running product.
