#!/usr/bin/env python3
"""Tray icon by the clock. Hover: title + credit. Click: blurb window
(click again or Esc to close).

Cinnamon/MATE/XFCE: XApp.StatusIcon. KDE/GNOME: Ayatana AppIndicator
(click opens a one-item menu).
"""
import glob
import os
import sys

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
from gi.repository import Gdk, GLib, Gtk  # noqa: E402

APOD_DIR = os.path.dirname(os.path.realpath(__file__))
ICON = "night-light-symbolic"  # any icon-theme name, e.g. applications-astronomy
WRAP_CHARS = 62                # popup line width (chars); height fits the text
GAP = 48                       # px between popup and panel
MAX_HEIGHT = 0.8               # ...up to this fraction of the screen, then scrolls

CSS = b"""
window, scrolledwindow, viewport, label { background-color: #000; color: #fff; }
label { font-size: 1.15em; }
label.title { font-size: 1.45em; font-weight: bold; }
label.meta  { color: #aaa; }
"""


def summary_state():
    """(newest summary path, its mtime), to tell when a new blurb lands."""
    files = sorted(glob.glob(os.path.join(APOD_DIR, "apod_current_*.txt")))
    return (files[-1], os.path.getmtime(files[-1])) if files else (None, 0)


def read_summary():
    """Returns (title, [meta lines], description)."""
    files = sorted(glob.glob(os.path.join(APOD_DIR, "apod_current_*.txt")))
    if not files:
        return "APOD", [], "No description yet."
    lines = [l for l in open(files[-1], encoding="utf-8").read().splitlines()
             if l.strip() and not l.startswith("http")]
    if len(lines) < 2:
        return (lines or ["APOD"])[0], [], ""
    return lines[0], lines[1:-1], lines[-1]


def tooltip():
    title, meta, _ = read_summary()
    return "\n".join([title] + meta)


class Popup:
    def __init__(self):
        self.win = None
        self.on_update = None   # called after a check finds a newer blurb
        self.checking = False
        style = Gtk.CssProvider()
        style.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_screen(
            Gdk.Screen.get_default(), style,
            Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

    def toggle(self, *_):
        if self.win:
            self.win.destroy()
            return
        self._check_update()
        title, meta, desc = read_summary()

        labels = []
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_margin_start(18)
        box.set_margin_end(18)
        box.set_margin_top(14)
        box.set_margin_bottom(16)
        for text, cls in [(title, "title"), ("\n".join(meta), "meta"), (desc, None)]:
            if not text:
                continue
            lbl = Gtk.Label(label=text, xalign=0, wrap=True, selectable=True)
            lbl.set_width_chars(WRAP_CHARS)
            lbl.set_max_width_chars(WRAP_CHARS)
            if cls:
                lbl.get_style_context().add_class(cls)
            box.add(lbl)
            labels.append(lbl)

        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroll.set_propagate_natural_height(True)
        screen_h = Gdk.Screen.get_default().get_height()
        scroll.set_max_content_height(int(screen_h * MAX_HEIGHT))
        scroll.add(box)

        win = Gtk.Window(title=title)
        win.set_resizable(False)  # shrink-wrap to the text
        win.set_keep_above(True)
        win.connect("destroy", self._closed)
        win.connect("key-press-event",
                    lambda w, e: e.keyval == Gdk.KEY_Escape and w.destroy())
        win.add(scroll)
        win.show_all()
        for lbl in labels:      # GTK selects the first label's text on show
            lbl.select_region(0, 0)
        win.set_focus(None)
        self._place(win)
        self.win = win

    @staticmethod
    def _place(win):
        """Above the pointer (bottom panel) or below it (top panel), on screen."""
        disp = Gdk.Display.get_default()
        _, px, py = disp.get_default_seat().get_pointer().get_position()
        geo = disp.get_monitor_at_point(px, py).get_geometry()
        w, h = win.get_size()
        x = min(max(px - w // 2, geo.x + 8), geo.x + geo.width - w - 8)
        if py > geo.y + geo.height / 2:
            y = py - h - GAP
        else:
            y = py + GAP
        y = min(max(y, geo.y + 8), geo.y + geo.height - h - 8)
        win.move(x, y)

    def _check_update(self):
        """Run apod.sh in the background; refresh if it brought a new blurb."""
        if self.checking:
            return
        before = summary_state()
        try:
            pid, *_ = GLib.spawn_async(
                ["/usr/bin/env", "bash", os.path.join(APOD_DIR, "apod.sh")],
                flags=GLib.SpawnFlags.DO_NOT_REAP_CHILD
                | GLib.SpawnFlags.STDOUT_TO_DEV_NULL
                | GLib.SpawnFlags.STDERR_TO_DEV_NULL)
        except GLib.Error:
            return
        self.checking = True

        def done(pid, _status):
            GLib.spawn_close_pid(pid)
            self.checking = False
            if summary_state() == before:
                return
            if self.on_update:
                self.on_update()
            if self.win:            # reopen with the new blurb
                self.win.destroy()
                self.toggle()
        GLib.child_watch_add(GLib.PRIORITY_DEFAULT, pid, done)

    def _closed(self, *_):
        self.win = None


def main():
    popup = Popup()

    try:
        gi.require_version("XApp", "1.0")
        from gi.repository import XApp
        icon = XApp.StatusIcon()
        icon.set_icon_name(ICON)
        icon.connect("activate", lambda *a: popup.toggle())
        set_tip = icon.set_tooltip_text
    except (ValueError, ImportError):
        try:
            gi.require_version("AyatanaAppIndicator3", "0.1")
            from gi.repository import AyatanaAppIndicator3 as AI
        except (ValueError, ImportError):
            sys.exit("apod_tray: need gir1.2-xapp-1.0 or gir1.2-ayatanaappindicator3-0.1")
        ind = AI.Indicator.new("apod-wallpaper", ICON,
                               AI.IndicatorCategory.APPLICATION_STATUS)
        ind.set_status(AI.IndicatorStatus.ACTIVE)
        menu = Gtk.Menu()
        item = Gtk.MenuItem(label="APOD description")
        item.connect("activate", popup.toggle)
        menu.append(item)
        menu.show_all()
        ind.set_menu(menu)
        ind.set_secondary_activate_target(item)  # middle click opens directly
        set_tip = ind.set_title                  # KDE shows the title on hover

    def refresh():
        set_tip(tooltip())
        return True

    popup.on_update = refresh
    refresh()
    GLib.timeout_add_seconds(300, refresh)
    Gtk.main()


if __name__ == "__main__":
    main()
