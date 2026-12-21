# nixos-iac

NixOS configuration of a homelab: sixteen hosts (bare metal, VMs, three
Raspberry Pi, one EC2 instance) and a MacBook, deployed by
[comin](https://github.com/nlewo/comin).

This is the working repository. What is not here are the values that stay
private (the delegated IPv6 prefix, a Wi-Fi network, a few names and
addresses): `modules/private.nix` declares them, `private.example/` gives
made-up ones so this tree evaluates on its own, and the real ones live in a
private repository that takes this flake as an input:

```nix
{
  inputs.public.url = "github:ludorl82/nixos-iac";
  outputs = { self, public }: public.lib.mkFleet { private = ./private; };
}
```

The hosts follow that repository; `scripts/pin-private.sh` pins each merge
here over there. Secrets are in `secrets/`, encrypted with agenix for the
hosts' SSH keys.

The history starts on 2026-12-21: the earlier one carried the private values
and stays in the private repository.

Written about, in French and English, on <https://labodeludo.dev>.
