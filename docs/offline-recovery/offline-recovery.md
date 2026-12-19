# OFFLINE RECOVERY — <HOSTNAME>

**KEEP THIS OFF THE NETWORK.** This document contains the keys to your digital life. Print it, fill it in by hand, seal it, and store it offline. Never keep a filled-in copy on a networked machine, in git, or in cloud storage. The digital copy lives only on the offline recovery USB (Section 13).

| Field | Value |
| --- | --- |
| Document revision | ________ |
| Written on (date) | ________ |
| Written by | ________ |
| Sealed paper copy stored at | ________ |
| Offline USB stored at | ________ |
| Next review due | ________ |

## 1. What this document is for

Use this document when you cannot reach a running system: a lost or bricked laptop, a forgotten disk passphrase, a dead or lost YubiKey, a corrupted bootloader, an unreachable password manager, or a family member locked out of a shared account. Work top to bottom. Prefer the least destructive step that restores access.

| Situation | Go to |
| --- | --- |
| Cannot unlock the disk at boot | Section 3 — LUKS |
| Lost or dead YubiKey | Section 7 — YubiKeys |
| Lost a FIDO2 / passkey login | Section 8 — FIDO2 / passkeys |
| Cannot reach Bitwarden | Section 5 — Bitwarden |
| Keybase device or account lost | Section 6 — Keybase |
| Cannot sign or decrypt email or git commits | Section 9 — GPG |
| Cannot reach SSH hosts | Section 9 — GPG / SSH |
| Locked out of an online account | Section 10 — 2FA backup codes |
| Disk or data loss | Section 11 — Backups |
| Machine will not boot at all | Section 12 — Emergency procedure |
| Need a file from the offline USB | Section 13 — Offline USB bundle |

## 2. Host identity

| Field | Value |
| --- | --- |
| Hostname | ________ |
| Model / serial number | ________ |
| Root filesystem | ________ |
| Root device (LUKS UUID) | ________ |
| EFI system partition (UUID) | ________ |
| Bootloader | ________ |
| Boot entry name | ________ |
| Kernel / NixOS generation at time of writing | ________ |

## 3. LUKS / disk encryption

Volume: `/dev/disk/by-uuid/____________________` → mapped name `______________`

| Keyslot | Type | What unlocks it | Who holds a copy | Notes |
| --- | --- | --- | --- | --- |
| 0 | passphrase (static offline) | Human passphrase | ________ | ________ |
| 1 | FIDO2 | YubiKey serial ________ | ________ | PIN required: ________ |
| 2 | | | | |
| 3 | | | | |
| 4 | | | | |
| 5 | | | | |
| 6 | | | | |
| 7 | | | | |

### Offline static passphrases

One per slot, written once, never typed on a networked machine except at the boot prompt. Do not reuse a passphrase across slots or machines.

| Slot | Passphrase | Written on | Last verified |
| --- | --- | --- | --- |
| 0 | ________________________________ | ________ | ________ |
| 2 | ________________________________ | ________ | ________ |
| 3 | ________________________________ | ________ | ________ |
| 4 | ________________________________ | ________ | ________ |

### LUKS recovery key

Write the full recovery key or the static passphrase here. A recovery key is long: write it in blocks of four characters per group and check each block twice.

```
________________________________________________________________

________________________________________________________________
```

### Commands

| Task | Command |
| --- | --- |
| Inspect slots | `cryptsetup luksDump /dev/disk/by-uuid/________` |
| Unlock by hand | `cryptsetup open /dev/disk/by-uuid/________ ________` |
| Add a passphrase slot | `cryptsetup luksAddKey /dev/disk/by-uuid/________ --key-slot ________` |
| Add or replace a FIDO2 slot | `systemd-cryptenroll --fido2-device=auto /dev/disk/by-uuid/________` |
| Remove a slot | `systemd-cryptenroll --wipe-slot=________ /dev/disk/by-uuid/________` |

> **NEVER REMOVE THE LAST PASSPHRASE SLOT.** Always leave one working passphrase slot and test it before wiping any other slot. If a family member holds a slot, tell them before wiping it.

## 4. Family and trusted contacts

Who can be called, who holds a copy of this document, and what each person is able to unlock.

| Name | Relationship | Phone | Email | Holds | Can unlock |
| --- | --- | --- | --- | --- | --- |
| ________ | ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ | ________ |

### Distribution matrix

One row per copy of this document and of the offline USB.

| Copy | Holder | Format | Where it is kept | Given on |
| --- | --- | --- | --- | --- |
| Original | ________ | paper | ________ | ________ |
| Copy 1 | ________ | ________ | ________ | ________ |
| Copy 2 | ________ | ________ | ________ | ________ |
| Copy 3 | ________ | ________ | ________ | ________ |

### Instructions for family

- [ ] Call the people in the table above before changing anything.
- [ ] Use the sealed paper copy first; the USB is the backup to the paper.
- [ ] If a step asks for a password you do not have, stop and call the next person.
- [ ] Record who did what and when in the verification log (Section 15).

## 5. Bitwarden

| Field | Value |
| --- | --- |
| Account email | ________ |
| Server (bitwarden.com or self-hosted URL) | ________ |
| Master password | ________ |
| Master password hint | ________ |
| Two-step login method | ________ |
| Recovery code | ________ |
| Emergency access contacts | ________ |
| Emergency access type (view / takeover) | ________ |
| Emergency access wait time | ________ |
| Organization / family plan name | ________ |
| Admin recovery role holder | ________ |

### Emergency access

Each trusted contact must accept the invitation before it works. Record who accepted and when.

| Contact | Email | Access type | Accepted on | Wait time |
| --- | --- | --- | --- | --- |
| ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ |

### Recovery steps

| Task | Where |
| --- | --- |
| Log in with the recovery code | Web vault → two-step login → use recovery code |
| Take over a vault | Emergency access → contact → Takeover |
| Export the vault | Tools → Export vault (store the export offline, not in cloud storage) |
| Rotate the master password | Account settings → Security → Master password |

## 6. Keybase

| Field | Value |
| --- | --- |
| Keybase username | ________ |
| Account email | ________ |
| Paper key | ________ |
| Paper key stored at | ________ |
| Recovery token / device revocation password | ________ |
| Devices (names) | ________ |
| Team / shared folders | ________ |
| PGP key fingerprint | ________ |

### Recovery steps

| Task | Command or place |
| --- | --- |
| Recover an account | `keybase account recover` |
| Provision a new device | `keybase device add` |
| Revoke a lost device | `keybase device remove ________` |
| Change the password | Keybase app → Settings → Password |
| Export the paper key again | `keybase paperkey` |

> **THE PAPER KEY IS THE LAST WAY BACK IN.** Keep the Keybase paper key offline with this document and never paste it into a chat or a web form.

## 7. YubiKeys and hardware tokens

| Serial | Model | Firmware | LUKS FIDO2 | OpenPGP | PIV | OATH | Holder | Location |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| ________ | ________ | ________ | yes / no | yes / no | yes / no | yes / no | ________ | ________ |
| ________ | ________ | ________ | yes / no | yes / no | yes / no | yes / no | ________ | ________ |
| ________ | ________ | ________ | yes / no | yes / no | yes / no | yes / no | ________ | ________ |
| ________ | ________ | ________ | yes / no | yes / no | yes / no | yes / no | ________ | ________ |

### PINs and PUKs

Keep these in the sealed envelope, separate from this page if you can.

| Device (serial) | User PIN | Admin PIN | PUK | Notes |
| --- | --- | --- | --- | --- |
| ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ |

### Commands

| Task | Command |
| --- | --- |
| Check a key | `ykman info` |
| List devices | `ykman list` |
| Unlock PIV PIN | `ykman piv access unblock-pin` |
| List OATH accounts | `ykman oath accounts list` |
| Read the OpenPGP card | `gpg --card-status` |

> **PIN RETRY COUNTERS ARE SMALL (3 BY DEFAULT).** Two wrong tries in a row: stop and read the counter with `gpg --card-status` or `ykman info` before trying again. Three wrong PINs lock the key and it needs the PUK or admin PIN to unblock.

## 8. FIDO2 / passkeys

Passkeys (FIDO2 resident credentials) live on the key, not in a file. Record which key holds which login and which key is the backup. A FIDO2 key can be reset, but a reset wipes every passkey on it — so the backup key must be enrolled before the primary is lost.

### FIDO2 PINs

| Device (serial) | FIDO2 PIN | Retry counter seen | Notes |
| --- | --- | --- | --- |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |

### Passkey inventory

| Service | Account | Username | Primary key | Backup key | Notes |
| --- | --- | --- | --- | --- | --- |
| ________ | ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ | ________ |

Primary key = the key you carry. Backup key = the key kept offline with this document. If the two are the same key, you have no backup.

### Commands

| Task | Command |
| --- | --- |
| List passkeys on a key | `ykman fido credentials list` |
| Delete one passkey | `ykman fido credentials delete` |
| Change the FIDO2 PIN | `ykman fido access change-pin` |
| Reset FIDO2 (wipes all passkeys) | `ykman fido reset` |
| Info about the FIDO2 applet | `ykman fido info` |

> **A FIDO2 RESET IS FOREVER.** `ykman fido reset` erases every passkey on that key with no recovery. Only run it after confirming the other key still has the logins you need.

## 9. GPG and SSH

| Item | Value |
| --- | --- |
| Primary key fingerprint | ________ |
| Encryption subkey | ________ |
| Signing subkey | ________ |
| Authentication subkey (SSH) | ________ |
| Key created on | ________ |
| Key expiry | ________ |
| Revocation certificate stored at | ________ |
| paperkey backup stored at | ________ |
| Offline master key stored at | ________ |
| SSH host keys backup | ________ |
| SSH user keys backup | ________ |

### Commands

| Task | Command |
| --- | --- |
| Revoke a key | `gpg --import ________` |
| Recover a key from paperkey | `gpg --import ________.asc` |
| List keys on a YubiKey | `gpg --card-status` |
| List secret keys | `gpg --list-secret-keys --keyid-format long` |
| SSH via gpg-agent | `export SSH_AUTH_SOCK=$(gpgconf --list-dirs agent-ssh-socket)` |
| List SSH keys | `ssh-add -L` |

## 10. 2FA backup codes

Write codes as they are shown; they are single-use.

| Service | Account | Backup codes | Stored where |
| --- | --- | --- | --- |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |

## 11. Backups

| What | Where | How to restore | Encryption key or passphrase | Last verified |
| --- | --- | --- | --- | --- |
| ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ | ________ |

## 12. Emergency procedure

- [ ] Stay calm. Do not wipe or reinstall anything until you have copied the data off.
- [ ] Read Section 4 and call the people listed before changing anything.
- [ ] Boot a live USB. Do not use the broken system to repair itself.
- [ ] Identify the disks: `lsblk -o NAME,FSTYPE,SIZE,UUID,MOUNTPOINT`
- [ ] Unlock the LUKS volume with a static passphrase from Section 3.
- [ ] Mount the filesystem read-only first and copy the data you need.
- [ ] Only then attempt repair, restore from backup, or reinstall.
- [ ] Record what happened and what you changed in the verification log (Section 15).

### Useful live-USB commands

| Task | Command |
| --- | --- |
| List disks | `lsblk -o NAME,FSTYPE,SIZE,UUID,MOUNTPOINT` |
| Inspect LUKS header | `cryptsetup luksDump /dev/disk/by-uuid/________` |
| Unlock LUKS | `cryptsetup open /dev/disk/by-uuid/________ ________` |
| Mount read-only | `mount -o ro /dev/mapper/________ /mnt` |
| Check filesystem | `bcachefs fsck /dev/mapper/________` |
| Reinstall bootloader | `nixos-install --root /mnt` |

## 13. Offline USB bundle

The offline USB holds the digital copy of this document and the tools needed to read it. Keep it offline. Label it. Do not mount it on a networked machine.

| Item | File | Notes |
| --- | --- | --- |
| This document (PDF) | `offline-recovery.pdf` | Print from this |
| This document (DOCX) | `offline-recovery.docx` | Editable source |
| Key inventory (XLSX) | `keys.xlsx` | GridCraft inventory |
| Checksums | `SHA256SUMS` | Verify with `sha256sum -c SHA256SUMS` |
| Readme | `README.txt` | What is on this USB and how to use it |

### USB layout

```
offline-recovery/
  README.txt
  offline-recovery.pdf
  offline-recovery.docx
  keys.xlsx
  SHA256SUMS
```

### Verify the USB

`sha256sum -c SHA256SUMS`

| Field | Value |
| --- | --- |
| USB device label | ________ |
| USB serial / ID | ________ |
| Stored at | ________ |

## 14. Accounts and passwords

| Account | Username | Password or reference | Notes |
| --- | --- | --- | --- |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |

## 15. Verification log

Test the recovery path before you need it. A backup that has never been restored is a hope, not a backup.

| Date | Verified by | What was tested | Result |
| --- | --- | --- | --- |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
| ________ | ________ | ________ | ________ |
