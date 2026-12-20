#!/usr/bin/env bash
# Drop to a text console on tty1 (Ctrl+Alt+F2 does not work on this laptop:
# the GNOME session is already on VT 2 and no getty runs there).
# Run from a terminal:  ~/slu-tty.sh
# Then log in on tty1.  Ctrl+Alt+F2 switches back to GNOME.
set -u
sudo systemctl start getty@tty1
sudo chvt 1
