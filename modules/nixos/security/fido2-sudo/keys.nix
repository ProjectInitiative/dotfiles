# FIDO2 security-key public keys for kylepzak (primary + backup).
#
# Recovered from the ts.projectinitiative.io backup authorized_keys:
#   pop-os-15-04-2022-yubikey1
#   pop-os-20-04-2022-yubikey2
#
# Enrolled 2026-12-29 (resident + verify-required, PIN + touch):
#   kylepzak-yubikey-primary
#   kylepzak-yubikey-backup
#
# These are sk-* keys on purpose: pam_rssh may only accept a signature that
# requires a physical YubiKey touch. Do not add plain ssh-ed25519/rsa keys here
# and do not add the no-touch-required option.
[
  "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIAeMkECdnArd2N0oS0XCKer/QZShgfHXP9EnuY8bMHfAAAAABHNzaDo="
  "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIKdfvwr21MLkp463z6p9gaCrwMamZaUhsPPztUrcX19xAAAABHNzaDo="
  "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIIuciaOYz0zpCG5UrPNLMswns8Wq/dXiKo1dagZFwxrKAAAABHNzaDo= kylepzak-yubikey-primary"
  "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIMizvXLFx9uPQXVLb6Bov3iABOkOZ+SyMQOisJ9K2cL9AAAABHNzaDo= kylepzak-yubikey-backup"
]
