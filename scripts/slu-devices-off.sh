#!/usr/bin/env bash
# Kitchen-sink unload test: nvidia + audio + camera + SD + wifi/BT off, then
# one s2idle measurement.  Wake with power/lid after it sleeps >=2 min.
# Log: /home/kylepzak/slu-devices-off-test.txt
set -u
echo "starting slu-devices-off (1 suspend; GNOME stops, then comes back)"
echo "log -> /home/kylepzak/slu-devices-off-test.txt"
sudo systemd-run --unit=slu-devices-off --collect --service-type=oneshot \
    /run/current-system/sw/bin/bash /home/kylepzak/dotfiles/scripts/slu-devices-off-test.sh
