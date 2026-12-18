# Moon MCHN's redteam image.
#
# This image is built locally by `make redteam` and loaded from an archive; it is
# never published (it is listed in images/lib/naming.nix `reserved`, so CI leaves
# it out), so socat and the suite's tools never reach the default image real
# machines boot.
{
  pkgs,
  guest,
  pin,
  image,
}:
let
  # The commands the suite calls that the default image has no program for, as BusyBox
  # applets. Each is linked by name and `sh` is left out, so the suite's shell stays the
  # image's own `/bin/sh`, the file I06 reads.
  suiteTools = pkgs.runCommand "redteam-suite-tools" { } ''
    mkdir -p $out/bin
    for tool in awk dmesg find grep ip nc netstat nslookup script sed unshare wget; do
      ln -s ${pkgs.busybox}/bin/busybox $out/bin/$tool
    done
  '';
in
import ../default/default.nix {
  inherit
    pkgs
    guest
    pin
    image
    ;
  extraPackages = [
    pkgs.socat
    suiteTools
  ];
  description = "Moon MCHN's redteam machine";
}
