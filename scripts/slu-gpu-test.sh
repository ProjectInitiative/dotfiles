#!/usr/bin/env bash
# Run the GPU-unload s2idle test as a system unit so it survives the
# desktop stopping.  It does TWO suspends (nvidia loaded, then unloaded):
# wake with the power button / lid after each one.
# Results: /home/kylepzak/slu-gpu-unload-test.txt
set -u
LOG=/home/kylepzak/slu-gpu-unload-test.txt
echo "starting slu-gpu-unload (2 suspends; GNOME stops, then comes back)"
echo "log -> $LOG"
sudo systemd-run --unit=slu-gpu-unload --collect --service-type=oneshot \
    /run/current-system/sw/bin/bash /home/kylepzak/dotfiles/scripts/slu-gpu-unload-test.sh
