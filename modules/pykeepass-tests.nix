# pykeepass 4.2.0 fails two of its own tests once pyotp is 2.12, which refuses
# the short secret stored in the test databases. The library itself is fine,
# but the failed build takes kp-get down with it, and the whole system of every
# host that carries it. nixpkgs merged this same patch on 2026-12-26 (PR
# 607720), after the revision nixos-unstable points at.
#
# Only 4.2.0 without patches is touched: the day nixpkgs brings its own patch
# or a newer version, this does nothing and can be deleted.
{ lib, ... }:
{
  nixpkgs.overlays = [
    (_: prev: {
      pythonPackagesExtensions = (prev.pythonPackagesExtensions or [ ]) ++ [
        (_: pyPrev: {
          pykeepass = pyPrev.pykeepass.overridePythonAttrs (old:
            lib.optionalAttrs (old.version or pyPrev.pykeepass.version == "4.2.0" && (old.patches or [ ]) == [ ]) {
              patches = [ ./patches/pykeepass-tests-pyotp-2.12.patch ];
            });
        })
      ];
    })
  ];
}
