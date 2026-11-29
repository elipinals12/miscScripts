#!/usr/bin/env python3
"""Tray icon by the clock; click it to read today's APOD blurb.

Cinnamon/MATE/XFCE: XApp.StatusIcon (left click opens it).
KDE/GNOME: Ayatana AppIndicator (click opens a one-item menu).
"""
import glob
import os
import sys

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import GLib, Gtk  # noqa: E402

APOD_DIR = os.path.dirname(os.path.realpath(__file__))
ICON = "weather-clear-night"


def summary_path():
    files = sorted(glob.glob(os.path.join(APOD_DIR, "apod_current_*.txt")))
    return files[-1] if files else None


def summary_title():
    p = summary_path()
    if not p:
        return "APOD"
    with open(p, encoding="utf-8") as f:
        return f.readline().strip() or "APOD"


class Popup:
    def __init__(self):
        self.win = None

    def toggle(self, *_):
        if self.win:
            self.win.destroy()
            return
        p = summary_path()
        text = open(p, encoding="utf-8").read() if p else "No APOD description yet."
        title, _, body = text.partition("\n")

        win = Gtk.Window(title=title or "APOD")
        win.set_default_size(560, 420)
        win.set_position(Gtk.WindowPosition.MOUSE)
        win.set_keep_above(True)
        win.connect("destroy", self._closed)
        win.connect("key-press-event",
                    lambda w, e: e.keyval == 0xff1b and w.destroy())  # Esc

        label = Gtk.Label(xalign=0, yalign=0, wrap=True, selectable=True)
        label.set_markup("<b><big>%s</big></b>\n%s" % (
            GLib.markup_escape_text(title), GLib.markup_escape_text(body)))
        label.set_margin_start(16)
        label.set_margin_end(16)
        label.set_margin_top(12)
        label.set_margin_bottom(12)

        scroll = Gtk.ScrolledWindow()
        scroll.set_policy(Gtk.PolicyType.NEVER, Gtk.PolicyType.AUTOMATIC)
        scroll.add(label)
        win.add(scroll)
        win.show_all()
        label.select_region(0, 0)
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

        def set_tip(t):
            item.set_label(t)
            ind.set_title(t)

    def refresh():
        set_tip(summary_title())
        return True

    refresh()
    GLib.timeout_add_seconds(600, refresh)
    Gtk.main()


if __name__ == "__main__":
    main()
