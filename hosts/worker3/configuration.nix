## worker3: minimal NixOS base, a libvirt VM on bob (macvtap onto bob's
## vlan10) - same shape as worker4-on-vega. worker3 was previously a
## k3s VM on bob (retired 2026-07-24); this recreates it on the NixOS bob.
## Guest sits directly on VLAN10 via macvtap (untagged to the guest), so
## just a static IP on the single virtio NIC, matched by the VM's fixed
## MAC (set in the libvirt domain). Static 172.16.10.133, its old address.
##
## hardware-configuration.nix (virtio initrd modules) is generated on the
## booted installer VM during nixos-anywhere; the copied placeholder from
## worker4 is correct for an identical virtio VM.
{ config, ... }:
{
  imports = [
    ./hardware-configuration.nix
    ../../modules/k3s-agent.nix
    ../../modules/private-ca.nix
    ../../modules/vm-guest.nix
  ];
  services.k3s.extraFlags = [ "--node-ip=172.16.10.133" ];
  # Canary: follows the `canary` branch (weekly flake.lock bump) a day before
  # master does — see modules/comin.nix and scripts/flake-canary.sh.
  labo.canary = true;

  networking.hostName = "worker3";
  # Routage par source pour la patte VLAN50 : voir modules/dual-homed-routing.nix.
  labo.dualHomed = {
    enable = true;
    octet = 133;
  };
  networking.useNetworkd = true;
  networking.useDHCP = false;

  systemd.network.networks."10-lan" = {
    matchConfig.MACAddress = "52:54:00:00:03:03";
    networkConfig = {
      # IPv6 follows the hex(last-octet) convention (133 -> 0x85). Reachable
      # inbound only because this VM's macvtap <interface> carries
      # trustGuestRxFilters='yes' AND model virtio - see
      # hosts/worker3/libvirt-domain.xml.
      Address = [
        "172.16.10.133/23"
        "${config.labo.private.ipv6Prefix}::85/64"
      ];
      Gateway = "172.16.10.254";
      DNS = "172.16.10.254";
      IPv6AcceptRA = true;
    };
    # NB: no RequiredForOnline=no here - it's the only NIC, and setting that
    # makes systemd-networkd-wait-online fail (worker4 lesson). Also add the
    # "~." domain so systemd-resolved routes all lookups at pfSense (worker4
    # lesson - otherwise internal names fall to public fallback DNS).
    domains = [ "tptpt.in" "telepitpit.com" "~." ];
  };
  # Untagged VLAN50, via a SECOND macvtap interface on bob's `eno2` (VLAN50
  # is the untagged/native VLAN on that trunk; `vlan10` is the tagged
  # sub-interface the primary NIC rides on). Same shape as worker4 on
  # vega. Secondary: address only, deliberately no gateway, so the
  # default route stays exclusively on VLAN10. RequiredForOnline=no is
  # correct HERE - it is wrong on 10-lan above, which is the link
  # wait-online must actually wait for (the worker4 lesson noted there).
  systemd.network.networks."20-vlan50" = {
    matchConfig.MACAddress = "52:54:00:00:03:04";
    networkConfig.Address = "192.168.50.133/23";
    linkConfig.RequiredForOnline = "no";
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
