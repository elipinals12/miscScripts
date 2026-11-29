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
WIDTH = 560                    # popup width (px); height fits the text
MAX_HEIGHT = 0.8               # ...up to this fraction of the screen, then scrolls

CSS = b"""
window, scrolledwindow, viewport, label { background-color: #000; color: #fff; }
label.title { font-size: 1.3em; font-weight: bold; }
label.meta  { color: #aaa; }
"""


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
        style = Gtk.CssProvider()
        style.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_screen(
            Gdk.Screen.get_default(), style,
            Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)

    def toggle(self, *_):
        if self.win:
            self.win.destroy()
            return
        title, meta, desc = read_summary()

        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=8)
        box.set_margin_start(18)
        box.set_margin_end(18)
        box.set_margin_top(14)
        box.set_margin_bottom(16)
        for text, cls in [(title, "title"), ("\n".join(meta), "meta"), (desc, None)]:
            if not text:
                continue
            lbl = Gtk.Label(label=text, xalign=0, wrap=True, selectable=True)
            lbl.set_max_width_chars(1)  # wrap to the window width, not the text
            if cls:
                lbl.get_style_context().add_class(cls)
            box.add(lbl)

        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroll.set_propagate_natural_height(True)
        screen_h = Gdk.Screen.get_default().get_height()
        scroll.set_max_content_height(int(screen_h * MAX_HEIGHT))
        scroll.add(box)

        win = Gtk.Window(title=title)
        win.set_default_size(WIDTH, -1)
        win.set_size_request(WIDTH, -1)
        win.set_position(Gtk.WindowPosition.MOUSE)
        win.set_keep_above(True)
        win.connect("destroy", self._closed)
        win.connect("key-press-event",
                    lambda w, e: e.keyval == Gdk.KEY_Escape and w.destroy())
        win.add(scroll)
        win.show_all()
        self.win = win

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

    refresh()
    GLib.timeout_add_seconds(300, refresh)
    Gtk.main()


if __name__ == "__main__":
    main()
