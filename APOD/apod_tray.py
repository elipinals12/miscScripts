#!/usr/bin/env python3
"""Tray icon by the clock; hover it to read today's APOD blurb.

Cinnamon/MATE/XFCE: XApp.StatusIcon. KDE/GNOME: Ayatana AppIndicator.
"""
import glob
import os
import sys
import textwrap

import gi

gi.require_version("Gtk", "3.0")
from gi.repository import GLib, Gtk  # noqa: E402

APOD_DIR = os.path.dirname(os.path.realpath(__file__))
ICON = "night-light-symbolic"  # any icon-theme name, e.g. applications-astronomy
WRAP = 70                     # tooltip line width (chars)


def tooltip():
    files = sorted(glob.glob(os.path.join(APOD_DIR, "apod_current_*.txt")))
    if not files:
        return "APOD: no description yet"
    lines = open(files[-1], encoding="utf-8").read().splitlines()
    keep = [l for l in lines if l.strip() and not l.startswith("http")]
    # keep = title, date, credit..., description
    head, body = keep[:-1], keep[-1] if keep else ""
    return "\n".join(head) + "\n\n" + textwrap.fill(body, WRAP)


def main():
    try:
        gi.require_version("XApp", "1.0")
        from gi.repository import XApp
        icon = XApp.StatusIcon()
        icon.set_icon_name(ICON)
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
        ind.set_menu(Gtk.Menu())  # required by AppIndicator
        set_tip = ind.set_title   # KDE shows the title on hover

    def refresh():
        set_tip(tooltip())
        return True

    refresh()
    GLib.timeout_add_seconds(300, refresh)
    Gtk.main()


if __name__ == "__main__":
    main()
