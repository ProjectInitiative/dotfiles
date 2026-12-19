# Offline recovery bundle

A print-and-fill-in recovery document (WordCraft/DOCX + PDF) and a key inventory
(GridCraft/XLSX), sized for one offline USB plus a sealed paper copy.

## Files

| File | What it is |
| --- | --- |
| `offline-recovery.md` | WordCraft source (Markdown with GFM tables) |
| `build_docx.py` | Builds the styled DOCX with stdlib only (no python-docx) |
| `offline-recovery.docx` | Print-ready document with real named styles |
| `offline-recovery.pdf` | Print this one |
| `keys.csv` | GridCraft source (inventory of keys, slots, holders) |
| `keys.xlsx` | GridCraft workbook |
| `README.txt` | Copy of this file for the USB |
| `SHA256SUMS` | Checksums for the USB files |

## Build

On the thinkpad (WordCraft/GridCraft CLIs installed):

`wordcraft-cli convert offline-recovery.md offline-recovery.docx`

`wordcraft-cli convert offline-recovery.docx offline-recovery.pdf`

`gridcraft-cli convert keys.csv keys.xlsx`

On any Linux host with LibreOffice (what this repo was built with):

`python3 build_docx.py && soffice --headless --convert-to pdf --outdir . offline-recovery.docx`

`soffice --headless --infilter="CSV:44,34,76,1" --convert-to xlsx --outdir . keys.csv`

Checksums:

`sha256sum offline-recovery.pdf offline-recovery.docx keys.xlsx > SHA256SUMS`

## Filling it in

1. Print `offline-recovery.pdf`. Do not fill it in on a computer — write by hand.
2. Write the secrets in the boxes: LUKS static passphrases, LUKS recovery key,
   Bitwarden master password and recovery code, Keybase paper key and recovery
   token, YubiKey PINs/PUKs and FIDO2 PINs, passkey inventory, 2FA backup codes.
3. Record who holds which copy in Section 4 (Distribution matrix).
4. Seal the paper copy. Store it offline, away from the machine.
5. Copy the USB files to the offline USB, then verify: `sha256sum -c SHA256SUMS`
6. Test the recovery path once, and write the result in Section 15.

## Rules

- Never keep a filled-in copy on a networked machine, in git, or in cloud storage.
- Never remove the last LUKS passphrase keyslot.
- A FIDO2 reset wipes every passkey on the key — check the backup key first.
- PIN retry counters are small (3 by default). Two wrong tries: stop and read the counter.

## USB layout

```
offline-recovery/
  README.txt
  offline-recovery.pdf
  offline-recovery.docx
  keys.xlsx
  SHA256SUMS
```
