# Moon MCHN's redteam probe image: the default image plus socat, which the
# redteam suite's vsock probe (C06) needs. openssl, which the TLS probes need,
# is already in the default image. With both baked in, the suite runs no in-guest
# install, so it needs no network to arm itself.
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
