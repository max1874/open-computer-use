"""The observed action table: what the caller is shown and may choose from."""

CONTROLS = {
    "PRESS_RETURN": {"op": "KEY", "key": "return"},
    "PRESS_ESCAPE": {"op": "KEY", "key": "esc"},
    "WAIT": {"op": "WAIT"},
}

TARGETED = {"SCROLL_UP", "SCROLL_DOWN", "PRESS", "TYPE_TEXT", "PASTE_TEXT", "SELECT_TEXT", "KEY_CHORD", "SELECT",
            "MENU", "CLICK"}


def icons(candidates, gap=16):
    """Paths of icons that only repeat the label sitting next to them.

    A sidebar entry is an icon and a word, and the tree publishes both, so the
    table offered "搜索" twice — once as the picture, once as the text. The
    model split its answer between them: 0.30 on one and 0.16 on the other for
    a single control, against a runner-up on 0.25. Nothing was wrong with
    either choice and the pair still lost.

    Only a picture that shares a line and a name with its own caption is
    dropped. Three elements reading 陈奕迅 in the same window are three
    different songs, sitting in three different places, and merging by name
    alone would take two of them away. So the test is geometric: same label,
    overlapping vertical band, horizontally within `gap` points.
    """
    text = [c for c in candidates if c["role"] == "AXStaticText" and c["label"]]
    out = set()
    for candidate in candidates:
        if candidate["role"] != "AXImage" or not candidate["label"]:
            continue
        x, y, w, h = candidate["frame"]
        for other in text:
            if other["label"] != candidate["label"]:
                continue
            ox, oy, ow, oh = other["frame"]
            same_line = y < oy + oh and oy < y + h
            near = min(abs(ox - (x + w)), abs(x - (ox + ow))) <= gap
            if same_line and near:
                out.add(candidate["path"])
                break
    return out


def scaffolding(candidates):
    """Paths of the unnamed elements that exist only to contain another one.

    A Chromium interface is built out of nested anonymous containers, and the
    accessibility tree reports each one as a pressable group with no name. Laid
    out as a flat indexed table they become a hundred choices that read alike
    and differ only by number — Lark offered 143 elements of which 121 were
    these. They are not choices. Whatever they wrap is the choice, and it is in
    the table too.

    A container is dropped when something else in the table sits inside it and
    the container either has no name of its own, or has the same name as the
    thing inside it. The second case is the common one once unnamed containers
    take their name from the words underneath: a row and the single box inside
    it both come back reading "HJDM", and only the inner one should be offered.

    A group with no name and no words under it is dropped outright. A group is
    a container by definition, and one that cannot say what it contains is not
    something a model can choose: in Lark these are the 24x21 avatars inside
    chat rows that are already offered by name, and the sidebar itself. An
    unnamed *button* is kept — that is an icon-only control, and nothing else
    in the table reaches it.
    """
    drop = {
        candidate["path"]
        for candidate in candidates
        if candidate["role"] == "AXGroup" and not candidate["label"] and not candidate.get("value")
    }
    for candidate in candidates:
        if candidate["role"] == "AXScrollArea":
            continue  # Its scroll action belongs to the container, not its children.
        inside = [
            other for other in candidates if other["path"].startswith(candidate["path"] + ".")
        ]
        if not inside:
            continue
        if not candidate["label"] or any(other["label"] == candidate["label"] for other in inside):
            drop.add(candidate["path"])
    return drop


def action_space(page):
    """One index per element; each operation carries only the targets it can use.

    Returns the table shown to the caller, the per-operation target maps, and the
    targetless controls. Only native background delivery is offered.
    """
    background_clicks = set(page.get("background_clicks", []))
    candidates = []
    for source in page["elements"]:
        operations = [
            op for op in source["operations"]
            if op in TARGETED and (
                op != "CLICK" or source["index"] in background_clicks
            )
        ]
        if operations or source["role"] == "AXTextArea" or source.get("identity_proven") is False:
            candidates.append((source, operations))
    usable = [source for source, _ in candidates]
    wrappers = scaffolding(usable) | icons(usable)

    elements, targets = [], {}
    for source, operations in candidates:
        if source["path"] in wrappers:
            continue
        # References must not look like numeric control labels (Calculator digits).
        index = "e" + source["index"]
        shown = {"index": index, "role": source["role"].removeprefix("AX")}
        # No invented label. Writing the role into the label field turned a
        # hundred anonymous containers into a hundred elements all called
        # "Group", which reads as a table of real choices and is not one.
        if source["label"]:
            shown["label"] = source["label"]
        if source.get("secure"):
            shown["secure"] = True
        if len(page.get("windows", [])) > 1 and source.get("window"):
            shown["window"] = source["window"]
        if source.get("identity_proven") is False:
            shown["identity_proven"] = False
        if source.get("subtree_truncated"):
            shown["subtree_truncated"] = True
        shown["operations"] = operations
        name = source["label"] or source["role"].removeprefix("AX")
        for key in ("value", "checked", "selected", "selection"):
            value = source.get(key)
            # `checked` is about the control's own state, so False is news.
            # `selected` is False on almost everything and says nothing.
            if value in (None, "") or (key == "selected" and not value):
                continue
            shown[key] = value
        # The identity that must still hold at execution time. The identifier
        # is the strongest of these and the label the weakest, so all three go.
        expect = source["label"] or source["role"]
        identity = {"expect": expect, "expect_role": source["role"], "expect_id": source.get("identifier", "")}
        identity["secure"] = bool(source.get("secure"))
        for operation in operations:
            if operation == "SELECT":
                for position, option in enumerate(source.get("options", [])):
                    targets.setdefault("SELECT", {})["e" + option["index"]] = {
                        "operation": "SELECT",
                        "op": "SELECT",
                        "path": source["path"],
                        "option": option["child"],
                        **identity,
                        "label": f"{name} → {option['label']}",
                    }
                if source.get("options"):
                    shown["options"] = [o["label"] for o in source["options"]]
                else:
                    shown["operations"] = [o for o in operations if o != "SELECT"]
            else:
                targets.setdefault(operation, {})[index] = {
                    "operation": operation,
                    "op": operation,
                    "path": source["path"],
                    **identity,
                    "label": name,
                    "role": shown["role"],
                    "value": shown.get("value", ""),
                }
        elements.append(shown)

    for item in page.get("menus", []):
        targets.setdefault("MENU", {})[item["index"]] = {
            "operation": "MENU",
            "op": "MENU",
            "menu": item["path"],
            "label": item["label"],
        }

    controls = {name: {"operation": name, **body} for name, body in CONTROLS.items()}
    return elements, targets, controls


EDITING_KEYS = ["cmd+a", "cmd+c", "cmd+x", "cmd+v", "cmd+z", "cmd+shift+z", "cmd+left", "cmd+right",
                "left", "right", "up", "down", "shift+left", "shift+right", "alt+left", "alt+right",
                "shift+alt+left", "shift+alt+right", "delete", "forwarddelete", "tab", "shift+tab", "return", "escape"]
