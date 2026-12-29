# comin: pull-based GitOps for the fleet. The host polls the repo, builds its
# own nixosConfiguration (matched by hostname) and switches when master moves.
# Merge to master IS the deploy; PR review (the eval check in
# .github/workflows/check.yml) is the only gate before it.
#
# The hosts follow nixos-iac-private, not this repository: a small flake that
# takes this one as an input and adds the values that stay private (see
# flake.nix, lib.mkFleet, and scripts/pin-private.sh, which pins each merge
# here over there). That repo is private, so each enrolled host carries a
# read-only fine-grained GitHub PAT (contents: read, that repo only) at
# /etc/comin/github-token —
# distributed out-of-band like every other secret, never in git:
#
#   install -D -m 0600 <token-file> /etc/comin/github-token
#
# Rollback story: comin switches generations like nixos-rebuild does, so a bad
# deploy is `nixos-rebuild switch --rollback` (or the boot menu) away — except
# on a host that lost SSH, which is why enrollment goes canary-first and aws
# (sole k3s control-plane; recovery = EC2 serial console) enrolls last.
# aws left on 2026-12-27: 4 GB does not carry k3s and an evaluation. It is
# built on vega and pushed instead (scripts/deploy-aws.sh).
#
# CANARY (2026-09-16, "nobody merges"). Hosts with `labo.canary = true` also
# follow the `canary` branch as comin's testing branch. The weekly flake.lock
# bump is pushed there (scripts/update-flake-lock.sh) instead of waiting for a
# person to merge a PR; the canaries build and SWITCH to it within minutes
# (operation "switch", not comin's default "test", so a reboot keeps the
# canary generation and the reboot path is exercised too). After a day of
# soak with the hosts reachable, `running`, and Ready in k3s,
# scripts/flake-canary.sh fast-forwards master to it and every other host
# follows; if the canaries are unhealthy or never deployed it, the branch is
# reset to master and the canaries switch back on their own. comin only
# deploys the testing branch while it is strictly ahead of master, so a reset
# IS the rollback.
{ lib, config, ... }:
{
  options.labo.canary = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      Follow the `canary` branch as comin's testing branch. Never on aws
      (sole control-plane), the bastion, or a host with the NVIDIA driver (a
      switch leaves its userspace and loaded module apart until a reboot).
      Set on luna since 2026-12-29 (vega before): amd64, no NVIDIA driver on
      the host (its cards go to the arcades through vfio), and a k3s node,
      which the judge needs. Powered off, it gets the bump rolled back as
      unreachable. Not on worker1: nix
      crashed there while downloading two of four lock bumps (2026-11-06 and
      11-23), comin does not retry, and the judge would roll the bump back.
    '';
  };

  options.labo.cominOperation = lib.mkOption {
    type = lib.types.enum [ "switch" "boot" ];
    default = "switch";
    description = ''
      What comin does with a new master generation. "switch" activates it at
      once; "boot" only makes it the default for the next boot. The arcades
      take "boot": a live switch swaps glibc and the graphics drivers under a
      running game (see modules/arcade-desktop.nix).
    '';
  };

  config.services.comin = {
    enable = true;

    # BUILD TIMEOUT: 3 h instead of comin's default 30 min.
    #
    # The default killed bob on 2026-09-23. The weekly flake.lock bump had
    # soaked 74 h on the canaries and been promoted, and bob had to rebuild
    # ollama with CUDA plus the nvidia kernel modules. comin cancelled the
    # build at exactly 30 minutes — promotion at 12:27, the log stops dead
    # mid-CUDA-compile at 12:57 — and left bob on the previous generation.
    # Nothing said so: no error line, journald had suppressed 24,338 messages
    # of build output, and comin does not retry the same commit, so bob would
    # have sat there until the next unrelated merge. Rebuilding the same
    # derivation by hand without a limit succeeded with zero errors in 47.5
    # minutes, and that was a RESUMED build: the killed attempt had already
    # finished part of the closure. A cold one runs past the hour.
    #
    # Global, not per host: five of the twelve hosts compile nvidia (bob,
    # encodeur, stella and both arcades), and a per-host list is one
    # more thing to forget when a card moves — the failure labo.gpus exists to
    # prevent. The canary cannot catch this either: it has no NVIDIA driver
    # and never builds that closure.
    #
    # The cost is honest and small: a genuinely hung build now takes up to
    # 3 h to be cancelled instead of 30 min. That is rare, and a host stuck on
    # an old generation shows up in the nightly drift check anyway.
    buildTimeout = 10800;
    remotes = [
      {
        name = "origin";
        url = "https://github.com/ludorl82/nixos-iac-private.git";
        auth.access_token_path = "/etc/comin/github-token";
        # `//` is shallow: merging at the `branches` level, not above it, or
        # the testing entry would replace main and the host would follow a
        # branch called "main" that does not exist (caught in eval 2026-09-16).
        branches = {
          main = {
            name = "master";
            operation = config.labo.cominOperation;
          };
        } // lib.optionalAttrs config.labo.canary {
          testing = {
            name = "canary";
            operation = "switch";
          };
        };
      }
    ];
  };
}
# CI note: PRs are gated by .github/workflows/check.yml (eval of every host);
# merge to master is deployed by comin on every enrolled host.
