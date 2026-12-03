# Moon MCHN's redteam image.
#
# This image is built locally by `make redteam` and loaded from an archive; it is
# never published (it is listed in images/lib/naming.nix `reserved`, so CI leaves
# it out), so socat never reaches the default image real machines boot.
{
  pkgs,
  guest,
  pin,
  image,
}:
import ../default/default.nix {
  inherit
    pkgs
    guest
    pin
    image
    ;
  extraPackages = [ pkgs.socat ];
}
