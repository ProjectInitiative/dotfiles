# Local Voice Dictation Plan — NVIDIA Parakeet-TDT-0.6B-v2

Add low-latency, system-wide local voice dictation powered by NVIDIA Parakeet-TDT-0.6B-v2 (`nvidia/parakeet-tdt-0.6b-v2`) to my NixOS and Home Manager dotfiles. It should work cleanly on both `aarch64-linux` (Surface Laptop Ultra / N1X) and `x86_64-linux` (ThinkPad T16), and target Wayland terminals like Tern and `omp`.

## Step 1: Inspect Environment & Repo Conventions
1. Inspect the existing flake structure, NixOS modules, Home Manager modules, and desktop/compositor keybindings in this repo. Follow existing naming, module option, and `sops-nix` / overlay conventions.
2. Check available acceleration on the current host:
   - Inspect `/dev/accel*`, `/dev/nvidia*`, `lsmod`, and `uname -m` to determine if NPU or CUDA/Vulkan execution providers are actually usable in Linux right now.
   - If no Linux NPU driver/EP is usable (expected on N1X Linux if unsupported), configure `sherpa-onnx` with CPU execution using quantized INT8 ONNX weights (`num_threads` tuned for performance cores, utilizing ARM NEON / x86 AVX2). Leave a clear commented toggle in the module for enabling CUDA/ONNXRuntime-GPU later if needed.

## Step 2: Packages & Model Provisioning (Keep Weights Out of `/nix/store`)
1. Add or verify these packages in the appropriate module:
   - `sherpa-onnx` (or a small Python venv via `uv`/`python3Packages` with `sherpa-onnx`, `soundfile`, `numpy`—whichever builds cleanly on both `aarch64-linux` and `x86_64-linux` in the pinned `nixpkgs`)
   - `pipewire` (`pw-record` for 16 kHz mono capture so Bluetooth headsets and internal mics work without ALSA locks)
   - `wl-clipboard` (`wl-copy`, `wl-paste`)
   - `ydotool` (for kernel-level `/dev/uinput` paste injection on Wayland)
   - `libnotify` (`notify-send` for subtle recording/transcription state feedback)
2. Do NOT put multi-hundred-MB model weights into `/nix/store`. Instead, add a oneshot `systemd.user.services` or activation helper script (`fetch-parakeet-model`) that downloads the INT8 `sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8` archive into `$XDG_DATA_HOME/dictation/parakeet-tdt-0.6b-v2-int8/` if missing, verifying expected `.onnx` and `tokens.txt` files exist.

## Step 3: Persistent Dictation Daemon (Zero Cold-Start)
Create a lightweight Python daemon (`parakeet-dictate-daemon`) managed by a `systemd.user.services.parakeet-dictate` unit:
- Loads `sherpa_onnx.OfflineRecognizer.from_transducer(...)` with the Parakeet-TDT-0.6B-v2 INT8 encoder/decoder/joiner and `tokens.txt` **once at startup** and stays resident in memory.
- Listens on a Unix domain socket (`$XDG_RUNTIME_DIR/parakeet-dictate.sock`) for simple commands:
  - `TOGGLE`: If idle, start `pw-record --rate 16000 --channels 1 --format s16` to a temp WAV in `$XDG_RUNTIME_DIR` and send a brief notification. If recording, stop `pw-record`, run Parakeet inference, delete the temp WAV, and inject the text.
  - `START` / `STOP` (for push-to-talk bindings).
  - `STATUS`: Return `idle`, `recording`, or `transcribing`.
- **Reliable Terminal Text Injection:** Do NOT type character-by-character with `ydotool type` (which can drop characters or trigger bindings in Tern/terminals). Instead:
  1. Save current clipboard (`wl-paste --no-newline`, handling empty/non-text gracefully).
  2. Copy transcribed text via `wl-copy`.
  3. Trigger paste via `ydotool key 29:1 42:1 47:1 47:0 42:0 29:0` (`Ctrl+Shift+V`)—or make the paste chord configurable so GUI apps (`Ctrl+V`) vs. terminals (`Ctrl+Shift+V`) work cleanly.
  4. Sleep ~150 ms and restore the previous clipboard.
- Add a tiny CLI wrapper (`dictate-toggle`) that writes `TOGGLE` to the Unix socket via `socat` or Python `socket`.

## Step 4: NixOS System Prerequisites & Compositor Binding
1. At the NixOS level (in the shared desktop/laptop module):
   - Enable `programs.ydotool.enable = true;`.
   - Ensure my user is in the `input` and `uinput` groups (check existing `extraGroups`).
2. At the Home Manager / compositor level:
   - Wire a hotkey (e.g., `Super+.` or whatever is free in the current config) to run `dictate-toggle`.
3. Optionally check if `omp` has an existing keybinding conflict and note it in the summary.

## Step 5: Verify
1. Run `nix flake check` (or `nixos-rebuild build --flake .#<host>` for the current host) to confirm the configuration evaluates and builds cleanly on this architecture.
2. Verify `parakeet-dictate.service` syntax, `ydotoold` permissions, and `dictate-toggle` socket handling.
3. Summarize the files changed, the exact command to download the model on first run, the hotkey bound, and whether the host fell back to CPU INT8 or enabled hardware acceleration.
