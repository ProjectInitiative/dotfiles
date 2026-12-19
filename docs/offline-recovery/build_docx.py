#!/usr/bin/env python3
"""Build offline-recovery.docx: a print-ready, fill-in-by-hand recovery document.

Standard library only (no python-docx): writes the OOXML by hand so the result
has real named styles (Title / Heading 1 / Heading 2 / Normal / Table Grid) that
Word, LibreOffice and wordcraft all show in the style gallery.

Usage: python3 build_docx.py [out.docx]
"""
import sys
import zipfile
from datetime import date

OUT = sys.argv[1] if len(sys.argv) > 1 else "offline-recovery.docx"
TODAY = date.today().isoformat()

W = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
R = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
NS = f'xmlns:w="{W}" xmlns:r="{R}"'

# ---------------------------------------------------------------- xml helpers
def esc(s: str) -> str:
    return (s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
             .replace('"', "&quot;"))


def run(text, bold=False, italic=False, mono=False, size=None, color=None, caps=False):
    props = []
    if bold:
        props.append("<w:b/>")
    if italic:
        props.append("<w:i/>")
    if caps:
        props.append("<w:caps/>")
    if mono:
        props.append('<w:rFonts w:ascii="Consolas" w:hAnsi="Consolas" w:cs="Consolas"/>')
    if size:
        props.append(f'<w:sz w:val="{size}"/><w:szCs w:val="{size}"/>')
    if color:
        props.append(f'<w:color w:val="{color}"/>')
    rpr = f"<w:rPr>{''.join(props)}</w:rPr>" if props else ""
    return f'<w:r>{rpr}<w:t xml:space="preserve">{esc(text)}</w:t></w:r>'


def para(runs, style="Normal", spacing_before=None, spacing_after=None,
         indent=None, keep_next=False):
    ppr = [f'<w:pStyle w:val="{style}"/>']
    if spacing_before is not None or spacing_after is not None:
        bits = []
        if spacing_before is not None:
            bits.append(f'w:before="{spacing_before}"')
        if spacing_after is not None:
            bits.append(f'w:after="{spacing_after}"')
        ppr.append(f"<w:spacing {' '.join(bits)}/>")
    if indent:
        ppr.append(f'<w:ind w:left="{indent}"/>')
    if keep_next:
        ppr.append("<w:keepNext/>")
    if isinstance(runs, str):
        runs = [run(runs)]
    return f"<w:p><w:pPr>{''.join(ppr)}</w:pPr>{''.join(runs)}</w:p>"


def h1(text):
    return para([run(text)], style="Heading1", keep_next=True)


def h2(text):
    return para([run(text)], style="Heading2", keep_next=True)


def p(text, style="Normal"):
    return para([run(text)], style=style)


def note(text):
    return para([run(text, italic=True, size=18, color="595959")], style="Note")


def code(text):
    return para([run(text, mono=True, size=17, color="1F3864")], style="Code")


def spacer(pts=120):
    return f'<w:p><w:pPr><w:spacing w:after="{pts}"/></w:pPr></w:p>'


def pagebreak():
    return '<w:p><w:r><w:br w:type="page"/></w:r></w:p>'


# --------------------------------------------------------------------- tables
def table(headers, rows, widths, header_fill="1F3864", header_color="FFFFFF",
          fill_blank=True, font_size=18, zebra=True, first_col_bold=False):
    """widths are relative units; converted to a 9000-twip (6.25in) table."""
    total = sum(widths)
    cols = [int(9000 * w / total) for w in widths]
    grid = "".join(f'<w:gridCol w:w="{c}"/>' for c in cols)

    def cell(text, w, bold=False, fill=None, color=None):
        shade = f'<w:shd w:val="clear" w:color="auto" w:fill="{fill}"/>' if fill else ""
        if text == "" and fill_blank:
            text = " "
        r = run(text, bold=bold, size=font_size, color=color)
        return (f'<w:tc><w:tcPr><w:tcW w:w="{w}" w:type="dxa"/>{shade}'
                f'<w:vAlign w:val="center"/></w:tcPr>'
                f'<w:p><w:pPr><w:spacing w:before="40" w:after="40"/></w:pPr>{r}</w:p></w:tc>')

    out = ['<w:tbl><w:tblPr>'
           '<w:tblW w:w="5000" w:type="pct"/>'
           '<w:tblBorders>'
           '<w:top w:val="single" w:sz="6" w:color="8EA9DB"/>'
           '<w:left w:val="single" w:sz="6" w:color="8EA9DB"/>'
           '<w:bottom w:val="single" w:sz="6" w:color="8EA9DB"/>'
           '<w:right w:val="single" w:sz="6" w:color="8EA9DB"/>'
           '<w:insideH w:val="single" w:sz="4" w:color="BFBFBF"/>'
           '<w:insideV w:val="single" w:sz="4" w:color="BFBFBF"/>'
           '</w:tblBorders>'
           '<w:tblCellMar><w:top w:w="60" w:type="dxa"/><w:left w:w="90" w:type="dxa"/>'
           '<w:bottom w:w="60" w:type="dxa"/><w:right w:w="90" w:type="dxa"/></w:tblCellMar>'
           f'</w:tblPr><w:tblGrid>{grid}</w:tblGrid>']

    if headers:
        cells = "".join(
            cell(h, cols[i], bold=True, fill=header_fill, color=header_color)
            for i, h in enumerate(headers))
        out.append('<w:tr><w:trPr><w:tblHeader/><w:cantSplit/></w:trPr>'
                   f'{cells}</w:tr>')

    for ri, row in enumerate(rows):
        fill = "F2F5FA" if (zebra and ri % 2 == 1) else None
        cells = []
        for i, v in enumerate(row):
            cells.append(cell(v, cols[i], bold=(first_col_bold and i == 0), fill=fill))
        out.append(f'<w:tr><w:trPr><w:cantSplit/></w:trPr>{"".join(cells)}</w:tr>')

    out.append("</w:tbl>")
    # a table must be followed by a paragraph
    return "".join(out) + '<w:p><w:pPr><w:spacing w:after="80"/></w:pPr></w:p>'


def callout(title, body, fill="FFF2CC", border="BF9000", title_color="7F6000"):
    """Single-cell shaded box."""
    content = (
        f'<w:p><w:pPr><w:spacing w:before="60" w:after="30"/></w:pPr>'
        f'{run(title, bold=True, size=18, color=title_color)}</w:p>'
        f'<w:p><w:pPr><w:spacing w:before="0" w:after="60"/></w:pPr>'
        f'{run(body, size=18, color="3F3F3F")}</w:p>'
    )
    return ('<w:tbl><w:tblPr><w:tblW w:w="5000" w:type="pct"/>'
            '<w:tblBorders>'
            f'<w:top w:val="single" w:sz="4" w:color="{border}"/>'
            f'<w:left w:val="single" w:sz="18" w:color="{border}"/>'
            f'<w:bottom w:val="single" w:sz="4" w:color="{border}"/>'
            f'<w:right w:val="single" w:sz="4" w:color="{border}"/>'
            '</w:tblBorders>'
            '<w:tblCellMar><w:top w:w="80" w:type="dxa"/><w:left w:w="140" w:type="dxa"/>'
            '<w:bottom w:w="80" w:type="dxa"/><w:right w:w="140" w:type="dxa"/></w:tblCellMar>'
            '</w:tblPr><w:tblGrid><w:gridCol w:w="9000"/></w:tblGrid>'
            f'<w:tr><w:tc><w:tcPr><w:tcW w:w="9000" w:type="dxa"/>'
            f'<w:shd w:val="clear" w:color="auto" w:fill="{fill}"/></w:tcPr>'
            f'{content}</w:tc></w:tr></w:tbl>'
            '<w:p><w:pPr><w:spacing w:after="80"/></w:pPr></w:p>')


def keybox(label, lines=2, chars=46):
    """A bordered box for a long key/passphrase, written by hand."""
    rows = [[("_" * chars)] for _ in range(lines)]
    return table([label], rows, [1], header_fill="1F3864", zebra=False,
                 font_size=20, first_col_bold=False)


def checklist(items):
    out = []
    for it in items:
        out.append(para([run("☐  ", size=22), run(it)], style="Normal",
                        indent=0, spacing_before=20, spacing_after=20))
    return "".join(out)


# ------------------------------------------------------------------- document
B = []
add = B.append

# ---- cover / title block
add(para([run("OFFLINE RECOVERY", bold=True, size=44, color="1F3864")],
         style="Title", spacing_after=40))
add(para([run("Host: ____________________   ·   Personal estate   ·   "
              "Print, fill in by hand, seal, store offline",
              size=20, color="595959")], style="Subtitle"))
add(callout(
    "KEEP THIS OFF THE NETWORK",
    "This document contains the keys to your digital life. Print it, fill it in "
    "by hand, seal it, and store it offline. Never keep a filled-in copy on a "
    "networked machine, in git, or in cloud storage. The digital copy lives only "
    "on the offline recovery USB (Section 13).",
    fill="FCE4E4", border="C00000", title_color="9C0006"))

add(table(
    ["Field", "Value"],
    [["Document revision", ""],
     ["Written on (date)", TODAY],
     ["Written by", ""],
     ["Sealed paper copy stored at", ""],
     ["Offline USB stored at", ""],
     ["Next review due", ""]],
    [30, 70], font_size=19, first_col_bold=True))

# ---- 1. purpose
add(h1("1.  What this document is for"))
add(p("Use this document when you cannot reach a running system: a lost or "
      "bricked laptop, a forgotten disk passphrase, a dead or lost YubiKey, a "
      "corrupted bootloader, an unreachable password manager, or a family member "
      "locked out of a shared account. Work top to bottom. Prefer the least "
      "destructive step that restores access."))
add(table(["Situation", "Go to"],
          [["Cannot unlock the disk at boot", "Section 3 — LUKS"],
           ["Lost or dead YubiKey", "Section 7 — YubiKeys"],
           ["Lost a FIDO2 / passkey login", "Section 8 — FIDO2 / passkeys"],
           ["Cannot reach Bitwarden", "Section 5 — Bitwarden"],
           ["Keybase device or account lost", "Section 6 — Keybase"],
           ["Cannot sign or decrypt email or git commits", "Section 9 — GPG"],
           ["Cannot reach SSH hosts", "Section 9 — GPG / SSH"],
           ["Locked out of an online account", "Section 10 — 2FA backup codes"],
           ["Disk or data loss", "Section 11 — Backups"],
           ["Machine will not boot at all", "Section 12 — Emergency procedure"],
           ["Need a file from the offline USB", "Section 13 — Offline USB bundle"]],
          [55, 45], font_size=19))

# ---- 2. host identity
add(h1("2.  Host identity"))
add(table(["Field", "Value"],
          [["Hostname", ""],
           ["Model / serial number", ""],
           ["Root filesystem", ""],
           ["Root device (LUKS UUID)", ""],
           ["EFI system partition (UUID)", ""],
           ["Bootloader", ""],
           ["Boot entry name", ""],
           ["Kernel / NixOS generation at time of writing", ""]],
          [42, 58], font_size=19, first_col_bold=True))

# ---- 3. LUKS
add(h1("3.  LUKS / disk encryption"))
add(p("Volume:  /dev/disk/by-uuid/____________________  →  mapped name  ______________"))
add(table(["Keyslot", "Type", "What unlocks it", "Who holds a copy", "Notes"],
          [["0", "passphrase (static offline)", "Human passphrase", "", ""],
           ["1", "FIDO2", "YubiKey serial ________", "", "PIN required: ______"],
           ["2", "", "", "", ""],
           ["3", "", "", "", ""],
           ["4", "", "", "", ""],
           ["5", "", "", "", ""],
           ["6", "", "", "", ""],
           ["7", "", "", "", ""]],
          [10, 22, 24, 18, 26], font_size=18))

add(h2("Offline static passphrases"))
add(p("One per slot, written once, never typed on a networked machine except at "
      "the boot prompt. Do not reuse a passphrase across slots or machines."))
add(table(["Slot", "Passphrase", "Written on", "Last verified"],
          [["0", "", "", ""], ["2", "", "", ""], ["3", "", "", ""], ["4", "", "", ""]],
          [8, 54, 19, 19], font_size=19))

add(h2("LUKS recovery key"))
add(keybox("Write the full recovery key or the static passphrase here", lines=2))
add(note("A recovery key is long: write it in blocks of four characters per group "
         "and check each block twice."))

add(h2("Commands"))
add(table(["Task", "Command"],
          [["Inspect slots", "cryptsetup luksDump /dev/disk/by-uuid/________"],
           ["Unlock by hand", "cryptsetup open /dev/disk/by-uuid/________ ________"],
           ["Add a passphrase slot", "cryptsetup luksAddKey /dev/disk/by-uuid/________ --key-slot ________"],
           ["Add or replace a FIDO2 slot", "systemd-cryptenroll --fido2-device=auto /dev/disk/by-uuid/________"],
           ["Remove a slot", "systemd-cryptenroll --wipe-slot=________ /dev/disk/by-uuid/________"]],
          [30, 70], font_size=17))
add(callout("NEVER REMOVE THE LAST PASSPHRASE SLOT",
            "Always leave one working passphrase slot and test it before wiping "
            "any other slot. If a family member holds a slot, tell them before "
            "wiping it.",
            fill="FFF2CC", border="BF9000", title_color="7F6000"))

# ---- 4. family
add(h1("4.  Family and trusted contacts"))
add(p("Who can be called, who holds a copy of this document, and what each person "
      "is able to unlock."))
add(table(["Name", "Relationship", "Phone", "Email", "Holds", "Can unlock"],
          [["", "", "", "", "", ""], ["", "", "", "", "", ""],
           ["", "", "", "", "", ""], ["", "", "", "", "", ""]],
          [16, 16, 16, 18, 16, 18], font_size=17))

add(h2("Distribution matrix"))
add(p("One row per copy of this document and of the offline USB."))
add(table(["Copy", "Holder", "Format", "Where it is kept", "Given on"],
          [["Original", "", "paper", "", ""],
           ["Copy 1", "", "", "", ""],
           ["Copy 2", "", "", "", ""],
           ["Copy 3", "", "", "", ""]],
          [14, 20, 16, 28, 22], font_size=19))

add(h2("Instructions for family"))
add(checklist([
    "Call the people in the table above before changing anything.",
    "Use the sealed paper copy first; the USB is the backup to the paper.",
    "If a step asks for a password you do not have, stop and call the next person.",
    "Record who did what and when in the verification log (Section 15).",
]))

# ---- 5. bitwarden
add(h1("5.  Bitwarden"))
add(table(["Field", "Value"],
          [["Account email", ""],
           ["Server (bitwarden.com or self-hosted URL)", ""],
           ["Master password", ""],
           ["Master password hint", ""],
           ["Two-step login method", ""],
           ["Recovery code", ""],
           ["Emergency access contacts", ""],
           ["Emergency access type (view / takeover)", ""],
           ["Emergency access wait time", ""],
           ["Organization / family plan name", ""],
           ["Admin recovery role holder", ""]],
          [42, 58], font_size=19, first_col_bold=True))

add(h2("Emergency access"))
add(p("Each trusted contact must accept the invitation before it works. Record "
      "who accepted and when."))
add(table(["Contact", "Email", "Access type", "Accepted on", "Wait time"],
          [["", "", "", "", ""], ["", "", "", "", ""], ["", "", "", "", ""]],
          [18, 24, 18, 18, 22], font_size=18))

add(h2("Recovery steps"))
add(table(["Task", "Where"],
          [["Log in with the recovery code", "Web vault → two-step login → use recovery code"],
           ["Take over a vault", "Emergency access → contact → Takeover"],
           ["Export the vault", "Tools → Export vault (store the export offline, not in cloud storage)"],
           ["Rotate the master password", "Account settings → Security → Master password"]],
          [34, 66], font_size=18))

# ---- 6. keybase
add(h1("6.  Keybase"))
add(table(["Field", "Value"],
          [["Keybase username", ""],
           ["Account email", ""],
           ["Paper key", ""],
           ["Paper key stored at", ""],
           ["Recovery token / device revocation password", ""],
           ["Devices (names)", ""],
           ["Team / shared folders", ""],
           ["PGP key fingerprint", ""]],
          [42, 58], font_size=19, first_col_bold=True))
add(h2("Recovery steps"))
add(table(["Task", "Command or place"],
          [["Recover an account", "keybase account recover"],
           ["Provision a new device", "keybase device add"],
           ["Revoke a lost device", "keybase device remove ________"],
           ["Change the password", "Keybase app → Settings → Password"],
           ["Export the paper key again", "keybase paperkey"]],
          [34, 66], font_size=18))
add(callout("THE PAPER KEY IS THE LAST WAY BACK IN",
            "Keep the Keybase paper key offline with this document and never paste "
            "it into a chat or a web form.",
            fill="FFF2CC", border="BF9000", title_color="7F6000"))

# ---- 7. yubikeys
add(h1("7.  YubiKeys and hardware tokens"))
add(table(["Serial", "Model", "Firmware", "LUKS FIDO2", "OpenPGP", "PIV", "OATH", "Holder", "Location"],
          [["", "", "", "yes / no", "yes / no", "yes / no", "yes / no", "", ""],
           ["", "", "", "yes / no", "yes / no", "yes / no", "yes / no", "", ""],
           ["", "", "", "yes / no", "yes / no", "yes / no", "yes / no", "", ""],
           ["", "", "", "yes / no", "yes / no", "yes / no", "yes / no", "", ""]],
          [11, 13, 10, 10, 10, 9, 9, 13, 15], font_size=16))

add(h2("PINs and PUKs"))
add(note("Keep these in the sealed envelope, separate from this page if you can."))
add(table(["Device (serial)", "User PIN", "Admin PIN", "PUK", "Notes"],
          [["", "", "", "", ""], ["", "", "", "", ""],
           ["", "", "", "", ""], ["", "", "", "", ""]],
          [20, 16, 16, 16, 32], font_size=18))

add(h2("Commands"))
add(table(["Task", "Command"],
          [["Check a key", "ykman info"],
           ["List devices", "ykman list"],
           ["Unlock PIV PIN", "ykman piv access unblock-pin"],
           ["List OATH accounts", "ykman oath accounts list"],
           ["Read the OpenPGP card", "gpg --card-status"]],
          [30, 70], font_size=18))
add(callout("PIN RETRY COUNTERS ARE SMALL (3 BY DEFAULT)",
            "Two wrong tries in a row: stop and read the counter with "
            "gpg --card-status or ykman info before trying again. Three wrong PINs "
            "lock the key and it needs the PUK or admin PIN to unblock.",
            fill="FFF2CC", border="BF9000", title_color="7F6000"))

# ---- 8. FIDO2 / passkeys
add(h1("8.  FIDO2 / passkeys"))
add(p("Passkeys (FIDO2 resident credentials) live on the key, not in a file. "
      "Record which key holds which login and which key is the backup. A FIDO2 "
      "key can be reset, but a reset wipes every passkey on it — so the backup "
      "key must be enrolled before the primary is lost."))

add(h2("FIDO2 PINs"))
add(table(["Device (serial)", "FIDO2 PIN", "Retry counter seen", "Notes"],
          [["", "", "", ""], ["", "", "", ""], ["", "", "", ""]],
          [22, 22, 20, 36], font_size=19))

add(h2("Passkey inventory"))
add(table(["Service", "Account", "Username", "Primary key", "Backup key", "Notes"],
          [["", "", "", "", "", ""], ["", "", "", "", "", ""],
           ["", "", "", "", "", ""], ["", "", "", "", "", ""],
           ["", "", "", "", "", ""], ["", "", "", "", "", ""]],
          [22, 20, 18, 14, 14, 12], font_size=17))
add(note("Primary key = the key you carry. Backup key = the key kept offline "
         "with this document. If the two are the same key, you have no backup."))

add(h2("Commands"))
add(table(["Task", "Command"],
          [["List passkeys on a key", "ykman fido credentials list"],
           ["Delete one passkey", "ykman fido credentials delete"],
           ["Change the FIDO2 PIN", "ykman fido access change-pin"],
           ["Reset FIDO2 (wipes all passkeys)", "ykman fido reset"],
           ["Info about the FIDO2 applet", "ykman fido info"]],
          [36, 64], font_size=18))
add(callout("A FIDO2 RESET IS FOREVER",
            "ykman fido reset erases every passkey on that key with no recovery. "
            "Only run it after confirming the other key still has the logins you "
            "need.",
            fill="FCE4E4", border="C00000", title_color="9C0006"))

# ---- 9. gpg / ssh
add(h1("9.  GPG and SSH"))
add(table(["Item", "Value"],
          [["Primary key fingerprint", ""],
           ["Encryption subkey", ""],
           ["Signing subkey", ""],
           ["Authentication subkey (SSH)", ""],
           ["Key created on", ""],
           ["Key expiry", ""],
           ["Revocation certificate stored at", ""],
           ["paperkey backup stored at", ""],
           ["Offline master key stored at", ""],
           ["SSH host keys backup", ""],
           ["SSH user keys backup", ""]],
          [42, 58], font_size=19, first_col_bold=True))
add(h2("Commands"))
add(table(["Task", "Command"],
          [["Revoke a key", "gpg --import ________"],
           ["Recover a key from paperkey", "gpg --import ________.asc"],
           ["List keys on a YubiKey", "gpg --card-status"],
           ["List secret keys", "gpg --list-secret-keys --keyid-format long"],
           ["SSH via gpg-agent", "export SSH_AUTH_SOCK=$(gpgconf --list-dirs agent-ssh-socket)"],
           ["List SSH keys", "ssh-add -L"]],
          [34, 66], font_size=17))

# ---- 10. 2FA
add(h1("10.  2FA backup codes"))
add(p("Write codes as they are shown; they are single-use."))
add(table(["Service", "Account", "Backup codes", "Stored where"],
          [["", "", "", ""], ["", "", "", ""], ["", "", "", ""],
           ["", "", "", ""], ["", "", "", ""], ["", "", "", ""]],
          [24, 22, 30, 24], font_size=18))

# ---- 11. backups
add(h1("11.  Backups"))
add(table(["What", "Where", "How to restore", "Encryption key or passphrase", "Last verified"],
          [["", "", "", "", ""], ["", "", "", "", ""],
           ["", "", "", "", ""], ["", "", "", "", ""]],
          [18, 18, 26, 22, 16], font_size=17))

# ---- 12. emergency procedure
add(h1("12.  Emergency procedure"))
add(checklist([
    "Stay calm. Do not wipe or reinstall anything until you have copied the data off.",
    "Read Section 4 and call the people listed before changing anything.",
    "Boot a live USB. Do not use the broken system to repair itself.",
    "Identify the disks:  lsblk -o NAME,FSTYPE,SIZE,UUID,MOUNTPOINT",
    "Unlock the LUKS volume with a static passphrase from Section 3.",
    "Mount the filesystem read-only first and copy the data you need.",
    "Only then attempt repair, restore from backup, or reinstall.",
    "Record what happened and what you changed in the verification log (Section 15).",
]))
add(h2("Useful live-USB commands"))
add(table(["Task", "Command"],
          [["List disks", "lsblk -o NAME,FSTYPE,SIZE,UUID,MOUNTPOINT"],
           ["Inspect LUKS header", "cryptsetup luksDump /dev/disk/by-uuid/________"],
           ["Unlock LUKS", "cryptsetup open /dev/disk/by-uuid/________ ________"],
           ["Mount read-only", "mount -o ro /dev/mapper/________ /mnt"],
           ["Check filesystem", "bcachefs fsck /dev/mapper/________"],
           ["Reinstall bootloader", "nixos-install --root /mnt"]],
          [30, 70], font_size=17))

# ---- 13. usb bundle
add(h1("13.  Offline USB bundle"))
add(p("The offline USB holds the digital copy of this document and the tools "
      "needed to read it. Keep it offline. Label it. Do not mount it on a "
      "networked machine."))
add(table(["Item", "File", "Notes"],
          [["This document (PDF)", "offline-recovery.pdf", "Print from this"],
           ["This document (DOCX)", "offline-recovery.docx", "Editable source"],
           ["Key inventory (XLSX)", "keys.xlsx", "GridCraft inventory"],
           ["Checksums", "SHA256SUMS", "Verify with sha256sum -c SHA256SUMS"],
           ["Readme", "README.txt", "What is on this USB and how to use it"]],
          [26, 32, 42], font_size=18))
add(h2("USB layout"))
add(code("offline-recovery/"))
add(code("  README.txt"))
add(code("  offline-recovery.pdf"))
add(code("  offline-recovery.docx"))
add(code("  keys.xlsx"))
add(code("  SHA256SUMS"))
add(spacer(80))
add(h2("Verify the USB"))
add(code("sha256sum -c SHA256SUMS"))
add(table(["Field", "Value"],
          [["USB device label", ""],
           ["USB serial / ID", ""],
           ["Stored at", ""]],
          [30, 70], font_size=19, first_col_bold=True))

# ---- 14. accounts
add(h1("14.  Accounts and passwords"))
add(table(["Account", "Username", "Password or reference", "Notes"],
          [["", "", "", ""], ["", "", "", ""], ["", "", "", ""],
           ["", "", "", ""], ["", "", "", ""]],
          [22, 20, 34, 24], font_size=18))

# ---- 15. verification log
add(h1("15.  Verification log"))
add(p("Test the recovery path before you need it. A backup that has never been "
      "restored is a hope, not a backup."))
add(table(["Date", "Verified by", "What was tested", "Result"],
          [["", "", "", ""], ["", "", "", ""], ["", "", "", ""], ["", "", "", ""]],
          [14, 20, 40, 26], font_size=18))

# --------------------------------------------------------------------- package
document = (
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    f'<w:document {NS}><w:body>{"".join(B)}'
    '<w:sectPr>'
    '<w:headerReference w:type="default" r:id="rId1"/>'
    '<w:footerReference w:type="default" r:id="rId2"/>'
    '<w:pgSz w:w="12240" w:h="15840"/>'
    '<w:pgMar w:top="1080" w:right="1008" w:bottom="1080" w:left="1008" '
    'w:header="576" w:footer="576" w:gutter="0"/>'
    '<w:cols w:space="720"/>'
    '<w:docGrid w:linePitch="360"/>'
    '</w:sectPr></w:body></w:document>'
)

styles = f'''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<w:styles {NS}>
  <w:docDefaults>
    <w:rPrDefault><w:rPr>
      <w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:cs="Calibri"/>
      <w:sz w:val="20"/><w:szCs w:val="20"/>
      <w:lang w:val="en-US"/>
    </w:rPr></w:rPrDefault>
    <w:pPrDefault><w:pPr><w:spacing w:after="80" w:line="260" w:lineRule="auto"/></w:pPr></w:pPrDefault>
  </w:docDefaults>

  <w:style w:type="paragraph" w:default="1" w:styleId="Normal">
    <w:name w:val="Normal"/><w:qFormat/>
  </w:style>

  <w:style w:type="paragraph" w:styleId="Title">
    <w:name w:val="Title"/><w:basedOn w:val="Normal"/><w:qFormat/>
    <w:pPr><w:spacing w:before="0" w:after="40"/></w:pPr>
    <w:rPr><w:b/><w:sz w:val="44"/><w:szCs w:val="44"/><w:color w:val="1F3864"/></w:rPr>
  </w:style>

  <w:style w:type="paragraph" w:styleId="Subtitle">
    <w:name w:val="Subtitle"/><w:basedOn w:val="Normal"/><w:qFormat/>
    <w:rPr><w:i/><w:sz w:val="20"/><w:color w:val="595959"/></w:rPr>
  </w:style>

  <w:style w:type="paragraph" w:styleId="Heading1">
    <w:name w:val="Heading 1"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/>
    <w:qFormat/>
    <w:pPr>
      <w:keepNext/><w:keepLines/>
      <w:spacing w:before="300" w:after="120"/>
      <w:pBdr><w:bottom w:val="single" w:sz="8" w:space="4" w:color="1F3864"/></w:pBdr>
      <w:outlineLvl w:val="0"/>
    </w:pPr>
    <w:rPr><w:b/><w:sz w:val="28"/><w:szCs w:val="28"/><w:color w:val="1F3864"/></w:rPr>
  </w:style>

  <w:style w:type="paragraph" w:styleId="Heading2">
    <w:name w:val="Heading 2"/><w:basedOn w:val="Normal"/><w:next w:val="Normal"/>
    <w:qFormat/>
    <w:pPr>
      <w:keepNext/><w:keepLines/>
      <w:spacing w:before="200" w:after="80"/>
      <w:outlineLvl w:val="1"/>
    </w:pPr>
    <w:rPr><w:b/><w:sz w:val="23"/><w:szCs w:val="23"/><w:color w:val="2E5496"/></w:rPr>
  </w:style>

  <w:style w:type="paragraph" w:styleId="Note">
    <w:name w:val="Note"/><w:basedOn w:val="Normal"/>
    <w:pPr><w:spacing w:before="40" w:after="80"/></w:pPr>
    <w:rPr><w:i/><w:sz w:val="18"/><w:color w:val="595959"/></w:rPr>
  </w:style>

  <w:style w:type="paragraph" w:styleId="Code">
    <w:name w:val="Code"/><w:basedOn w:val="Normal"/>
    <w:pPr><w:spacing w:before="0" w:after="0"/><w:shd w:val="clear" w:color="auto" w:fill="F2F2F2"/></w:pPr>
    <w:rPr><w:rFonts w:ascii="Consolas" w:hAnsi="Consolas"/><w:sz w:val="17"/><w:color w:val="1F3864"/></w:rPr>
  </w:style>

  <w:style w:type="table" w:styleId="TableGrid">
    <w:name w:val="Table Grid"/><w:basedOn w:val="TableNormal"/>
    <w:tblPr><w:tblBorders>
      <w:top w:val="single" w:sz="4" w:color="auto"/>
      <w:left w:val="single" w:sz="4" w:color="auto"/>
      <w:bottom w:val="single" w:sz="4" w:color="auto"/>
      <w:right w:val="single" w:sz="4" w:color="auto"/>
      <w:insideH w:val="single" w:sz="4" w:color="auto"/>
      <w:insideV w:val="single" w:sz="4" w:color="auto"/>
    </w:tblBorders></w:tblPr>
  </w:style>
</w:styles>'''

header = (
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    f'<w:hdr {NS}><w:p><w:pPr><w:spacing w:after="0"/>'
    '<w:pBdr><w:bottom w:val="single" w:sz="4" w:space="2" w:color="BFBFBF"/></w:pBdr>'
    '</w:pPr>'
    + run("OFFLINE RECOVERY  ·  <HOSTNAME>  ·  keep off the network", size=16,
          color="808080", caps=True)
    + '</w:p></w:hdr>')

footer = (
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
    f'<w:ftr {NS}><w:p><w:pPr><w:jc w:val="center"/>'
    '<w:pBdr><w:top w:val="single" w:sz="4" w:space="2" w:color="BFBFBF"/></w:pBdr>'
    '</w:pPr>'
    + run("Page ", size=16, color="808080")
    + '<w:r><w:fldChar w:fldCharType="begin"/></w:r>'
    + '<w:r><w:instrText xml:space="preserve"> PAGE </w:instrText></w:r>'
    + '<w:r><w:fldChar w:fldCharType="separate"/></w:r>'
    + '<w:r><w:t>1</w:t></w:r>'
    + '<w:r><w:fldChar w:fldCharType="end"/></w:r>'
    + run(" of ", size=16, color="808080")
    + '<w:r><w:fldChar w:fldCharType="begin"/></w:r>'
    + '<w:r><w:instrText xml:space="preserve"> NUMPAGES </w:instrText></w:r>'
    + '<w:r><w:fldChar w:fldCharType="separate"/></w:r>'
    + '<w:r><w:t>1</w:t></w:r>'
    + '<w:r><w:fldChar w:fldCharType="end"/></w:r>'
    + '</w:p></w:ftr>')

content_types = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
  <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
  <Override PartName="/word/header1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.header+xml"/>
  <Override PartName="/word/footer1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"/>
</Types>'''

rels = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
</Relationships>'''

doc_rels = '''<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/header" Target="header1.xml"/>
  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/footer" Target="footer1.xml"/>
  <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
</Relationships>'''

with zipfile.ZipFile(OUT, "w", zipfile.ZIP_DEFLATED) as z:
    z.writestr("[Content_Types].xml", content_types)
    z.writestr("_rels/.rels", rels)
    z.writestr("word/document.xml", document)
    z.writestr("word/styles.xml", styles)
    z.writestr("word/_rels/document.xml.rels", doc_rels)
    z.writestr("word/header1.xml", header)
    z.writestr("word/footer1.xml", footer)

print(f"wrote {OUT}")
