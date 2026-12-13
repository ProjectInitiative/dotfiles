{ lib, writeShellApplication }:

writeShellApplication {
  name = "mac-radius";
  text = builtins.readFile ./mac-radius.sh;
  meta = {
    description = "Normalize a MAC address for RADIUS configuration";
    platforms = lib.platforms.unix;
  };
}
