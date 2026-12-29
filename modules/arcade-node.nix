## The arcades as k3s GPU nodes (2026-12-27). Always on, they carry the voice
## and the transcription (k3s-iac voix/) on their RTX 3060 12 GB; game mode
## taints the node jeu=actif:NoExecute, which evicts those pods
## (scripts/arcade-ctl.sh, run on luna).
##
## Each host sets its own `--node-ip`. The join token is seeded by hand at
## /etc/rancher/k3s/token, as on every agent (modules/k3s-agent.nix).
{ config, pkgs, ... }:
let
  steamGate = pkgs.writeShellApplication {
    name = "steam-gate";
    runtimeInputs = [ pkgs.systemd pkgs.procps pkgs.coreutils config.services.k3s.package ];
    text = builtins.readFile ../scripts/steam-gate.sh;
  };
in
{
  imports = [ ./k3s-agent.nix ];

  ## Reserved for the voice, the transcription and their benches: a game needs
  ## the RAM, so ordinary pods stay out. Those workloads tolerate
  ## dedicated=voix (never jeu, which is game mode); Alloy already tolerates
  ## any `dedicated`.
  ##
  ## The nodes are new, so the label and the taint apply at their first
  ## registration.
  services.k3s.extraFlags = [
    "--node-label=gpu=nvidia"
    "--node-taint=dedicated=voix:NoSchedule"
  ];

  ## Pods use `runtimeClassName: nvidia-cdi`; the two PATH traps behind the
  ## three packages are explained in hosts/stella/configuration.nix.
  hardware.nvidia-container-toolkit.enable = true;
  systemd.services.k3s.path = [
    pkgs.nvidia-container-toolkit.tools
    pkgs.nvidia-container-toolkit
    pkgs.runc
  ];

  ## Host ports of the voice (10200) and the transcription (10300), which Home
  ## Assistant dials.
  networking.firewall.allowedTCPPorts = [ 10200 10300 ];

  ## Steam runs in game mode only (scripts/steam-gate.sh; the Steam unit itself
  ## is steam-arcade, modules/arcade-desktop.nix). To use Steam outside game
  ## mode, over VNC: `systemctl stop steam-gate`, then start it from the menu.
  systemd.services.steam-gate = {
    description = "Steam in game mode only";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${steamGate}/bin/steam-gate ${config.networking.hostName} ${config.services.displayManager.autoLogin.user}";
      RuntimeDirectory = "steam-gate";
      Restart = "always";
      RestartSec = 5;
    };
    unitConfig.StartLimitIntervalSec = 0;
  };
}
