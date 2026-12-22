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
  inherit (pkgs.lib) getBin;

  # The commands the suite calls that the default image has no program for, each from the
  # package that owns it, and linked by name, so the image gains no other command of those
  # packages.
  suiteTools = pkgs.runCommand "redteam-suite-tools" { } ''
    mkdir -p $out/bin
    ln -s -t $out/bin \
      ${getBin pkgs.util-linuxMinimal}/bin/{dmesg,script,unshare} \
      ${getBin pkgs.iproute2}/bin/{ip,ss} \
      ${getBin pkgs.netcat-openbsd}/bin/nc \
      ${getBin pkgs.dnsutils}/bin/nslookup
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
