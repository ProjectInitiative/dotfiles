# Surface Laptop Ultra: Windows migration and NixOS storage/boot runbook

**Status: Windows clone booted successfully with the original drive disconnected (owner-reported). Linux p5/p6 are created; p6 is LUKS2 → Bcachefs; nested `home/kylepzak`, `void`, and `nix` subvolumes exist. NixOS config uses systemd-boot on p5; Windows stays on p1-p4 and will be selected from the UEFI firmware boot menu. Build/install, quota enforcement, firmware discovery, and boot tests remain pending.** This runbook is not authorization to write to a disk. Windows p1-p4 must remain untouched.

## Goals and agreed direction

- Preserve the existing Windows installation (~1 TB) on the larger target drive without shrinking its Windows data partition.
- Keep Windows' EFI System Partition (ESP) and Microsoft boot files separate from Linux's ESP. Windows updates should not overwrite Linux bootloader files.
- Boot Linux by default with systemd-boot on the Linux-owned ESP; choose Windows from the UEFI firmware boot menu. Firmware boot-order changes are acceptable and can be repaired.
- Use Linux data space as LUKS2 → one Bcachefs filesystem mounted at `/`, with nested `home/kylepzak`, `void`, and `nix` subvolumes and project quotas. Do not add LVM unless a concrete block-volume requirement emerges.
- Keep the original Windows drive intact as rollback until migration and both boot paths are verified.

## Important platform/configuration facts

- `systems/aarch64-linux/surface-ultra/hardware-configuration.nix` records the observed p5 ESP UUID `6E24-FDD2` and p6 LUKS UUID `b4f60827-7450-4356-8035-8eee36aef711`; the Bcachefs UUID is `7ee77fd4-c824-44c2-baf9-ed4b7af421cc`. `/` mounts the Bcachefs top level; `home/kylepzak`, `void`, and `nix` are nested subvolumes, not independent block-device mounts.
- The host config uses systemd-boot on p5 and does not add a Windows chainloader. Windows remains on its separate p1 ESP (`7E14-B625`) and is selected from the firmware boot menu. NixOS mounts only p5 at `/boot`.
- The SLU hardware module defaults to GRUB, but the host overrides it to systemd-boot. `boot.loader.efi.canTouchEfiVariables = false` remains set because Project Mu NVRAM writes are unreliable; set systemd-boot as the default using firmware settings. The expected ARM64 removable fallback is `EFI/BOOT/BOOTAA64.EFI`; firmware discovery still needs bare-metal validation.
- Linux ESP separation protects Linux loader files from ordinary Windows servicing. It cannot prevent firmware from changing boot order, and does not by itself guarantee Windows cannot write to other partitions. Keep backups and recovery media.

## Target layout (clone first; Linux partitions afterward)

**Observed target inventory:** `/dev/nvme1n1` is a SanDisk Optimus GX Pro 8100 4TB (4,000,787,030,016 bytes), GPT; `/dev/nvme0n1` is the laptop's internal drive. Windows p1-p4 were preserved. The owner repaired the backup GPT with `sgdisk -e`, created p5 (1 GiB Linux ESP, UUID `6E24-FDD2`) and p6 (remaining ~2.7 TB, LUKS2 UUID `b4f60827-7450-4356-8035-8eee36aef711`), then created Bcachefs UUID `7ee77fd4-c824-44c2-baf9-ed4b7af421cc` inside mapper `slu-root`. A fresh read-only `lsblk` check confirms Windows p1 ESP UUID `7E14-B625` and Linux p5 ESP UUID `6E24-FDD2`; these UUIDs are distinct.

Partition order is not boot priority. This layout preserves the cloned Windows partition map and adds Linux in free space at the end. Exact order/placement depends on the actual source GPT and target capacity.

```text
/dev/nvme1n1 (GPT)
├─ p1 Windows ESP (UUID 7E14-B625; preserve; select from firmware boot menu)
├─ p2 Microsoft Reserved (preserve)
├─ p3 BitLocker Windows OS (preserve)
├─ p4 Windows Recovery (preserve)
├─ p5 Linux ESP (UUID 6E24-FDD2; mounted at /boot)
└─ p6 LUKS2 (UUID b4f60827-7450-4356-8035-8eee36aef711)
   └─ /dev/mapper/slu-root → Bcachefs (UUID 7ee77fd4-c824-44c2-baf9-ed4b7af421cc)
      ├─ filesystem top level → /
      ├─ home/kylepzak → /home/kylepzak
      ├─ void → /void
      └─ nix → /nix
```

The Linux ESP must remain unencrypted and be mounted by NixOS as its boot filesystem. Do not mount the Windows ESP at `/boot` or configure NixOS bootloader installation to write there. There is no Linux boot-menu entry for Windows: select the existing Windows Boot Manager from the UEFI firmware menu. Confirm firmware can boot the Linux ESP's removable fallback while preserving the Windows boot entry.

If the target's free space is insufficient for the full source partition layout plus a useful Linux allocation, stop and revisit capacity/clone strategy; do not shrink Windows implicitly. A raw whole-disk clone requires the target to have at least as many usable sectors as the source, not merely the same marketed capacity.

## Phase 0 — inventory and decisions (read-only)

1. Identify source and target by model, serial, and capacity; never rely on `/dev/nvmeXnY` numbering alone.
2. Record source and target exact sector counts, logical/physical sector sizes, GPT partition table, partition GUIDs, filesystem UUIDs, used space, and Windows recovery layout.
3. Confirm Windows is UEFI/GPT and record BitLocker/device-encryption status. Save and test access to the recovery key. Suspend BitLocker protection before a migration if Windows prompts/recovery policy requires it; do not decrypt unless intentionally chosen.
4. Confirm the new drive's usable capacity can hold every source partition at its current size plus a separately sized Linux ESP and adequate Linux data space.
5. Decide whether target is internal replacement or second drive. With whole-disk clone, do the initial boot test with the original disconnected to avoid duplicate GPT disk/partition identifiers and ambiguous firmware selection.
6. Make an independent, verified backup of important Windows data and record recovery media. A clone is not the only backup.
7. Confirm SLU firmware supports systemd-boot from the Linux ESP independently of Windows ESP, including removable/fallback-path behavior with NVRAM writes disabled. Confirm the firmware boot menu can still select Windows Boot Manager on p1.

**Inventory and partition planning are complete.** Remaining firmware and installation checks are listed in Phases 3–4.

## Phase 1 — clone and validate Windows

**Progress:** Owner reports the cloned drive booted successfully with the original drive disconnected. Continue with the remaining validation below.

1. Connect source and target and positively identify both again by model/serial/capacity.
2. Clone the entire source disk to the target (including GPT and all Windows partitions) using a trusted cloning method appropriate to source/target sizes. This overwrites the target completely. Do not pre-create a Linux ESP: the whole-disk clone overwrites the target partition table and its beginning.
3. Disconnect the original drive before first boot of the clone. Boot Windows from the clone; verify login, files, recovery environment, networking, and activation/BitLocker state. Resolve any recovery prompt before proceeding.
4. Shut down cleanly. Keep the original untouched/offline as rollback.

**Stop if clone does not boot reliably. Do not repartition either disk.**

## Phase 2 — add Linux partitions without disturbing Windows

**Completed (owner-reported and read-only verified):** the original Windows drive remains disconnected. p5 is the 1 GiB Linux ESP; p6 is the Linux LUKS2 data partition. p1-p4 remain the cloned Windows partitions. Do not repeat partitioning or formatting commands.

The target is `/dev/nvme1n1`; the laptop's internal drive is `/dev/nvme0n1`. Keep p1-p4 unchanged. The exact UUIDs and filesystem layout are recorded above and in `hardware-configuration.nix`.

## Phase 3 — build/install NixOS and establish Linux-owned boot files

**Configuration present:** `hardware-configuration.nix` uses systemd initrd, FIDO2 LUKS unlock, Bcachefs root, and only p5 at `/boot`; the host selects systemd-boot with a five-generation ESP limit and disables GRUB. Windows remains on p1 and is selected through firmware settings. The host is pinned to the reviewed kernel/NVIDIA stack. `bcachefs-tools`, `e2fsprogs`, and `quota` are included for filesystem/project-quota administration.

**Remaining before installation:** build the updated toplevel on Chronometer with `BUILD_ARM_NATIVE=true` and `--impure`; verify generated systemd-boot files target only p5; establish project IDs and conservative limits on `home/kylepzak`, `void`, and `nix` (limits are not yet chosen/applied); review the migration inventory and copy only approved data. Docker/AI cache subvolumes and swap remain deferred.

Run `nixos-install --system` from a native ARM64 environment: its chroot invokes the target's AArch64 activation shell. An x86_64 host without validated qemu-aarch64 binfmt fails with misleading “No such file or directory” errors even when the closure is present. Install only after the updated build succeeds and the mount/UUID mappings are rechecked. Preserve p1-p4. Then verify systemd-boot's fallback path, FIDO2 unlock with passphrase recovery, Windows selection from firmware, and sleep/wake behavior on bare metal.

## Phase 4 — acceptance tests and recovery

- Cold boot defaults to NixOS via systemd-boot on the Linux ESP; firmware boot settings select the Linux removable fallback.
- NixOS boots with the Linux ESP as its only ESP mounted for bootloader writes; Windows ESP remains separate and intact.
- Selecting Windows Boot Manager from the UEFI firmware menu boots the cloned Windows installation.
- Boot NixOS again after Windows shutdown; test after a Windows update when convenient.
- Verify firmware boot order can be repaired manually if reset, and document the SLU firmware menu steps. Do not claim firmware updates cannot reset NVRAM order.
- Test a recovery-USB boot and restoration of systemd-boot/Linux files onto the Linux ESP. Keep a copy of the Linux ESP contents and partition metadata off-device.
- Test LUKS unlock, Bcachefs mount, snapshot creation/rollback procedure, and quota enforcement on disposable test data before trusting it.
- Only after all tests pass should the original Windows drive be considered for reuse. Prefer retaining it as rollback for an agreed period.

## Rollback principles

- Before clone validation: source is authoritative; target may be destroyed.
- After clone validation: original remains untouched; target is the migration/test copy.
- Before Phase 2/3 writes: capture target GPT metadata and verified Windows backup.
- If Linux boot fails: use recovery media to repair the Linux ESP/systemd-boot only; do not “fix” by formatting the Windows ESP.
- If Windows fails: disconnect target and boot original; preserve evidence and reassess clone/firmware state.

## Open questions for iteration

- What project IDs and hard limits should be assigned to `home/kylepzak`, `void`, and `nix`? The filesystem was formatted with project quota support, but IDs/limits have not been applied. Quotas do not cover Bcachefs snapshot subvolumes.
- Which home-directory data should be copied? The read-only inventory found roughly 831 GiB of top-level allocated directory totals, including large `development` (225 GiB), `Downloads` (195 GiB), `.local` (89 GiB), `Documents` (66 GiB), `.cache` (48 GiB), and `quickemu` (46 GiB). Treat browser/mail profiles, credentials, and private keys as separate explicit decisions; skip ordinary caches unless specifically needed.
- Does SLU firmware discover systemd-boot via the Linux second ESP's removable fallback with NVRAM writes disabled, and can firmware still select the Windows Boot Manager on p1?
- Which snapshot/retention and recovery policy should be used? Docker/AI cache quotas and swap remain intentionally deferred.
