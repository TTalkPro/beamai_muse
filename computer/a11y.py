#!/usr/bin/python3 -I
"""Accessibility (AT-SPI) helper of the desktop computer (M14; not in OpenMuse).

    a11y.py list            the interactive elements of the visible windows
    a11y.py verify PATH     an element of an earlier `list`, re-read

Both print one JSON object on stdout. `list` gives
{"elements": [{"role", "name", "x", "y", "w", "h", "path", "states", "text"?}],
 "truncated": bool, "apps": [names]}: screen coordinates of SHOWING and
VISIBLE elements with an interactive role, the active window's first. `path`
is the child-index path from the desktop; `verify` follows it and prints
{"ok": true, role, name, x, y, w, h} or {"ok": false, "reason"}.

The a11y bus is the one at-spi-bus-launcher announces on the X root window
(desktop-init); there is no session bus. Text values are read for editable
fields only, capped, and never for password fields. Everything read is
untrusted screen content: the caller hands it to the model as data.
"""
import json
import sys
import time

MAX_ELEMENTS = 150
MAX_VISITS = 4000
BUDGET_S = 8.0
TEXT_MAX = 80
NAME_MAX = 120

try:
    import pyatspi
except Exception as e:  # pragma: no cover - image problem
    print(json.dumps({"error": "pyatspi unavailable: %s" % e}))
    sys.exit(5)

INTERACTIVE = {
    "button", "push button", "document text", "toggle button", "check box", "radio button", "menu item",
    "check menu item", "radio menu item", "menu", "combo box", "text", "entry",
    "password text", "spin button", "slider", "page tab", "link", "list item",
    "tree item", "table cell", "icon", "push button menu", "toggle", "switch",
}
CONTEXT = {"dialog", "alert", "file chooser"}
TEXT_ROLES = {"text", "entry", "combo box", "spin button"}
FLAGS = (("focused", "STATE_FOCUSED"), ("checked", "STATE_CHECKED"),
         ("selected", "STATE_SELECTED"), ("expanded", "STATE_EXPANDED"))


def state_has(states, name):
    s = getattr(pyatspi, name, None)
    return s is not None and states.contains(s)


def extents(acc):
    try:
        e = acc.queryComponent().getExtents(pyatspi.DESKTOP_COORDS)
        return e.x, e.y, e.width, e.height
    except Exception:
        return None


def placed(acc, delta, parent):
    """(box, delta): the screen box of `acc` corrected by `delta`, and the
    delta for its children. LibreOffice's GTK3 root pane reports its screen
    position off by the menu bar while its size equals its parent panel's;
    a child of the same size as its parent that lies outside it is snapped
    onto the parent, and the shift carries over to its descendants."""
    raw = extents(acc)
    if raw is None:
        return None, delta
    x, y, w, h = raw[0] + delta[0], raw[1] + delta[1], raw[2], raw[3]
    if parent is not None:
        px, py, pw, ph = parent
        inside = px <= x and py <= y and x + w <= px + pw and y + h <= py + ph
        if (w, h) == (pw, ph) and (x, y) != (px, py) and not inside:
            delta = (delta[0] + px - x, delta[1] + py - y)
            x, y = px, py
    return (x, y, w, h), delta


def clip(s, n):
    s = " ".join((s or "").split())
    return s if len(s) <= n else s[: n - 1] + "\u2026"


def label(acc):
    """The name, else the description (toolbar buttons often only have a tooltip)."""
    try:
        return acc.name or acc.description or ""
    except Exception:
        return ""


def field_text(acc, role):
    if role not in TEXT_ROLES:
        return None
    try:
        states = acc.getState()
        if not state_has(states, "STATE_EDITABLE") and role != "combo box":
            return None
        t = acc.queryText()
        return clip(t.getText(0, min(t.characterCount, TEXT_MAX * 2)), TEXT_MAX)
    except Exception:
        return None


def describe(acc, path, box):
    role = acc.getRoleName()
    if box is None:
        return None
    x, y, w, h = box
    if w <= 0 or h <= 0 or x + w <= 0 or y + h <= 0:
        return None
    states = acc.getState()
    el = {"role": role, "name": clip(label(acc), NAME_MAX), "x": x, "y": y, "w": w, "h": h,
          "path": path}
    flags = [f for f, s in FLAGS if state_has(states, s)]
    if not state_has(states, "STATE_ENABLED") and not state_has(states, "STATE_SENSITIVE"):
        flags.append("disabled")
    if flags:
        el["states"] = flags
    if role != "password text":
        text = field_text(acc, role)
        if text:
            el["text"] = text
    return el


def windows(desktop):
    """(active?, app name, window, path) of every showing top-level window."""
    out = []
    for ai in range(desktop.childCount):
        try:
            app = desktop.getChildAtIndex(ai)
            if app is None:
                continue
            for wi in range(app.childCount):
                win = app.getChildAtIndex(wi)
                if win is None:
                    continue
                st = win.getState()
                if not state_has(st, "STATE_SHOWING"):
                    continue
                out.append((state_has(st, "STATE_ACTIVE"), app.name, win, [ai, wi]))
        except Exception:
            continue
    out.sort(key=lambda t: not t[0])
    return out


def list_elements():
    deadline = time.monotonic() + BUDGET_S
    desktop = pyatspi.Registry.getDesktop(0)
    elements, apps, visits, truncated = [], [], 0, False
    seen = set()
    for _active, app_name, win, wpath in windows(desktop):
        if app_name and app_name not in apps:
            apps.append(app_name)
        stack = [(win, wpath, (0, 0), None)]
        while stack:
            if len(elements) >= MAX_ELEMENTS or visits >= MAX_VISITS or time.monotonic() > deadline:
                truncated = True
                break
            acc, path, delta, parent = stack.pop()
            visits += 1
            try:
                st = acc.getState()
                if not state_has(st, "STATE_SHOWING") or state_has(st, "STATE_DEFUNCT"):
                    continue
                role = acc.getRoleName()
                box, delta = placed(acc, delta, parent)
                if role in INTERACTIVE or (role in CONTEXT and label(acc)):
                    el = describe(acc, path, box)
                    # LibreOffice keeps a second, hidden menu bar with the same menus
                    dup = role == "menu" and el is not None and (role, el["name"]) in seen
                    if el is not None and not dup and (role in CONTEXT or el["name"] or "text" in el
                                                       or role in TEXT_ROLES or role == "password text"):
                        elements.append(el)
                        seen.add((role, el["name"]))
                # big grids (Calc cells, long lists) manage their own children
                if state_has(st, "STATE_MANAGES_DESCENDANTS"):
                    continue
                n = min(acc.childCount, 500)
                for i in reversed(range(n)):
                    c = acc.getChildAtIndex(i)
                    if c is not None:
                        stack.append((c, path + [i], delta, box))
            except Exception:
                continue
        if truncated:
            break
    return {"elements": elements, "truncated": truncated, "apps": apps}


def verify(path):
    """Follow `path` with the same corrections as `list` (from the window)."""
    acc = pyatspi.Registry.getDesktop(0)
    delta, box = (0, 0), None
    for depth, i in enumerate(path):
        if not isinstance(i, int) or i < 0 or i >= acc.childCount:
            return {"ok": False, "reason": "gone"}
        acc = acc.getChildAtIndex(i)
        if acc is None:
            return {"ok": False, "reason": "gone"}
        if depth >= 1:  # path[0] is the application, path[1] the window
            box, delta = placed(acc, delta, box)
    st = acc.getState()
    if not state_has(st, "STATE_SHOWING") or state_has(st, "STATE_DEFUNCT"):
        return {"ok": False, "reason": "hidden"}
    el = describe(acc, path, box)
    if el is None:
        return {"ok": False, "reason": "hidden"}
    el["ok"] = True
    return el


def main(argv):
    if len(argv) == 2 and argv[1] == "list":
        out = list_elements()
    elif len(argv) == 3 and argv[1] == "verify":
        out = verify(json.loads(argv[2]))
    else:
        print(json.dumps({"error": "usage: a11y.py list | verify PATH"}))
        return 2
    sys.stdout.write(json.dumps(out, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
