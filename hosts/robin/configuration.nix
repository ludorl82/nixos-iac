## robin: Bob's phone line — Asterisk alone in a small NixOS VM, 2 vCPU /
## 2 GiB / 20 GiB (10 GiB until 2026-12-03, when the store filled it and comin
## could not build; 1 GiB of RAM until 2026-10-29: comin's flake evaluation was
## OOM-killed and the VM thrashed, Asterisk with it; a live change is
## `virsh setmaxmem/setmem/setvcpus --config` on the host that defines it,
## then a restart — this file does not reach a running domain), single-homed on VLAN10 (172.16.10.137). Created on
## 2026-10-29 on vega, at the owner's request: until then Asterisk lived on
## worker2, the bastion (kp-get, the fleet's service keys), and a SIP line
## that now also receives texts from anyone had no business sharing that box.
##
## Not a k3s node. ALWAYS-ON and movable: host-model CPU, no hostdev, listed
## in every vmHost's `alwaysOn`, so a host shutdown moves it to a peer
## instead of cutting the line (modules/vm-host.nix).
##
## Asterisk and its secrets: modules/asterisk-bob.nix. There is no kp-get
## here: the secrets are seeded once, out of band, into /var/lib/asterisk-bob
## (from KeePass, by the bastion, never displayed) — see that module.
##
## Install: the installer ISO (packages.installer-robin, static IP) in the
## domain's cdrom, then nixos-anywhere --flake .#robin onto /dev/vda, with
## /etc/comin/github-token placed out of band.
{ ... }:
{
  imports = [ ./hardware-configuration.nix ../../modules/private-ca.nix ../../modules/vm-guest.nix ../../modules/asterisk-bob.nix ../../modules/robin-log-shipping.nix ];

  networking.hostName = "robin";
  networking.useNetworkd = true;
  networking.useDHCP = false;

  systemd.network.networks."10-lan" = {
    matchConfig.MACAddress = "52:54:00:00:01:37";
    networkConfig = {
      # IPv4 only, like worker5 and the other macvtap guests: voip.ms and
      # Home Assistant are both reached over IPv4.
      Address = [ "172.16.10.137/23" ];
      Gateway = "172.16.10.254";
      DNS = [ "172.16.10.254" ];
    };
    # "~." sends every lookup to pfSense's Unbound (see worker4).
    domains = [ "tptpt.in" "telepitpit.com" "~." ];
  };
  networking.search = [ "tptpt.in" "telepitpit.com" ];

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  users.users.ludorl82 = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBtnA0/++hTQXzuO1a3pFc9dJbR+PN40n6+mL6+Xv3Jo ludorl82@console"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICRIase1j+Dov1zjityJs84vXVRlAdiVzf0Er0STMN3h ludorl82@macbook-air"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKpNvsPeiWBsV3L7Uag841gntGP5uMoV9wUUlRVh0e4E ludorl82@bastion"
    ];
  };
  security.sudo.wheelNeedsPassword = false;

  services.openssh.enable = true;

  system.stateVersion = "26.05";
}
