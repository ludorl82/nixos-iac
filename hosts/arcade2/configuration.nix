## arcade2: the second gaming VM — a NixOS libvirt guest on `stella`, twin of
## arcade1, with the GTX 960 passed through (stella 0000:65:00.0 10de:1401 +
## its audio fn 0000:65:00.1 10de:0fba, IOMMU group 5, vfio-bound by stella's
## `vfio-pci.ids`; the <hostdev>s are in hosts/arcade2/libvirt-domain.xml).
## Created 2026-08-17 GPU-less; an RTX 3050 was installed and enabled
## 2026-08-22 and held this slot until 2026-09-17, when the cards were re-dealt
## — that 6GB GA107 went to arcade1 and this guest took the GM206, so stella's
## host could keep the 8GB GA106 for k3s. The card change drags the DRIVER
## BRANCH with it: Maxwell is legacy, see the graphics block below.
##
## `gpu` below gates the nvidia driver + 32-bit GL + videoDrivers, so the VM
## can be run GPU-less again (emulated QXL only) by flipping it to false and
## dropping the <hostdev>s — nvidia without a card just makes services fail.
##
## Everything else mirrors arcade1: Plasma 6 auto-login (ludorl82), Steam + Remote
## Play, never lock/sleep, dual-homed VLAN10 .142 / VLAN50 .142, MAC-matched.
{ config, lib, pkgs, ... }:
let
  # true = the GTX 960 is passed through (see header). false = emulated
  # display only, no nvidia.
  gpu = true;
in
{
  imports = [
    ./hardware-configuration.nix
    ../../modules/private-ca.nix
    ../../modules/arcade-desktop.nix
  ];

  # Gaming guest: on only while someone is playing.
  labo.onDemand = true;

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  nixpkgs.config.allowUnfree = true;

  networking.hostName = "arcade2";
  networking.useNetworkd = true;
  # A desktop session turns NetworkManager on by default and it then FIGHTS networkd:
  # it DHCPs enp2s0 (stray Kea lease + a second default route) and keeps
  # re-activating "Wired connection 1" on enp1s0, which wipes the static
  # VLAN10 address (arcade1 lost 172.16.10.141 on 2026-08-22 — VNC, ping and
  # Steam all unreachable on the fleet side). networkd owns the NICs; NM off.
  networking.networkmanager.enable = lib.mkForce false;
  networking.useDHCP = false;

  # net0 — VLAN10, primary, default route. hex(142) = 0x8e.
  systemd.network.networks."10-vlan10" = {
    matchConfig.MACAddress = "52:54:00:00:42:01";
    networkConfig = {
      Address = [ "172.16.10.142/23" ];   # IPv4 ONLY — see the IPv6 note
      Gateway = "172.16.10.254";
      DNS = [ "172.16.10.254" ];
      DHCP = "no";
      # IPv4-only: stella's VLAN10 macvtap reflects the guest's own IPv6
      # NDP/DAD, looping the IPv6 link-local address and pinning the link in
      # "configuring" so the static IPv4 never commits. Cured by disabling IPv6
      # on this link. Confirmed the hard way on arcade1 (2026-08-17).
      LinkLocalAddressing = "no";
      IPv6AcceptRA = false;
    };
    domains = [ "tptpt.in" "telepitpit.com" "~." ];
    linkConfig.RequiredForOnline = "routable";
    # Source-based policy routing (added 2026-08-22): a reply sourced from the
    # VLAN10 address must leave via VLAN10/pfSense even when the peer sits on
    # the directly-connected VLAN50 subnet. Without this a VLAN50 Steam client
    # that resolved arcade2.tptpt.in to the VLAN10 address got its replies
    # straight out of enp2s0 (asymmetric: pfSense never saw the return leg and
    # dropped the state). Table 10 = the VLAN10 view of the world; the rule
    # picks it by source address. The main table keeps its single default route.
    routes = [
      { Destination = "172.16.10.0/23"; Table = 10; }
      { Gateway = "172.16.10.254"; Table = 10; }
    ];
    routingPolicyRules = [
      { From = "172.16.10.142/32"; Table = 10; Priority = 100; }
    ];
  };

  # net1 (VLAN50) was REMOVED 2026-08-24. Steam Remote Play cannot cope with a
  # multi-homed host: it advertised every local address, the client locked onto
  # the VLAN10 candidate for its UDP video channel, and the reply was
  # source-selected as the VLAN50 address -- a peer the client never contacted,
  # so it discarded every frame and the session died the instant video started.
  # Neither forcing a fallback (the client re-sent 200 packets to VLAN10 and
  # never tried VLAN50) nor SNATing the reply source fixed it; Valve has no
  # interface selector (ValveSoftware/steam-for-linux#7131) and the standing
  # upstream advice for this bug is to leave exactly one interface active.
  # These VMs are now single-homed on VLAN10; VLAN50 clients reach them through
  # pfSense, which they already did for the control channel. The table-10
  # policy routing above is vestigial with one NIC but harmless, and is kept so
  # the pattern survives if a second leg is ever reinstated.
  # NOTE: the VLAN50 address is no longer a recovery path -- use the qemu guest
  # agent from stella (see [[stella-gaming-vms-and-k3s]]).

  networking.search = [ "tptpt.in" "telepitpit.com" ];

  services.qemuGuest.enable = true;

  # --- Graphics -------------------------------------------------------------
  # The desktop session renders on the emulated display (QXL/virtio) either way,
  # so it starts reliably headless and is VNC/Remote-Play visible. The nvidia
  # driver is only pulled in when gpu=true (a card is present) — loading it
  # with no card just makes services fail.
  hardware.graphics.enable = true;
  hardware.graphics.enable32Bit = true;       # Proton needs 32-bit GL
  services.xserver.enable = true;
  services.xserver.videoDrivers = if gpu then [ "modesetting" "nvidia" ] else [ "modesetting" ];
  # `stable` since 2026-10-08, when the GTX 960 (GM206, Maxwell) gave way to a
  # GTX 1660 (TU116, Turing). From 2026-09-17 to then this was PINNED to
  # legacy_580: NVIDIA moved Maxwell to the 580 LTSB, and on `stable` a GM206
  # gets no driver at all — silently, Proton falls back to llvmpipe and it
  # reads as "Steam is broken". Turing is current on `stable`, which also
  # comes from the binary cache (legacy_580 cost a ~10-minute module build at
  # every rebuild). The branch follows the CARD, never the guest: a
  # pre-Turing card back in this slot means legacy_580 again. Since then it
  # takes the fleet's pinned driver (../../pins.nix) like the other cards.
  hardware.nvidia = lib.mkIf gpu {
    modesetting.enable = true;
    open = false;
    nvidiaSettings = true;
    package = import ../../modules/nvidia-driver.nix {
      inherit (config.boot.kernelPackages) nvidiaPackages;
    };
  };

  # --- Desktop (Plasma 6 Wayland), auto-login ludorl82 ----------------------
  # Desktop stack (Plasma 6 + Steam + Remote Play + portal pre-auth + never
  # lock/sleep) lives in modules/arcade-desktop.nix — shared with the other
  # arcade VM. Only the auto-login user is per-host. Plasma, not GNOME: its
  # kde-authorized portal table lets us pre-authorize Steam Remote Play
  # capture; GNOME re-prompts every boot with no persist.
  services.displayManager.autoLogin.user = "ludorl82";

  # --- The player -----------------------------------------------------------
  # The player. Renamed ludo -> ludorl82 2026-08-18 (fleet-consistent admin
  # name; also lets the bastion reach this VM as ludorl82 like every other
  # host). UID pinned to 1000 — the value ludo already had — so the migrated
  # /home/ludorl82 (moved from /home/ludo, Steam login and all) keeps its
  # ownership. Password unchanged (sha-512 hash of the original).
  users.users.ludorl82 = {
    isNormalUser = true;
    uid = 1000;
    description = "ludorl82";
    extraGroups = [ "wheel" "video" "audio" "input" "networkmanager" ];
    hashedPassword = config.labo.private.arcade.hashedPassword;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBtnA0/++hTQXzuO1a3pFc9dJbR+PN40n6+mL6+Xv3Jo ludorl82@console"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICRIase1j+Dov1zjityJs84vXVRlAdiVzf0Er0STMN3h ludorl82@macbook-air"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKpNvsPeiWBsV3L7Uag841gntGP5uMoV9wUUlRVh0e4E ludorl82@bastion"
    ];
  };

  # The GTX 1660 overheats (2026-12-26, measured on luna under full load): 87 C
  # after 12 s, hardware thermal slowdown from then on at 55 W of 130, fan at
  # its maximum, luna's other cards idle or not. The lowest power limit it takes,
  # 70 W, is above that, so its CLOCK is capped: 75 C and 37 W at 1350 MHz.
  # Remove once its heatsink and paste are redone and the same load stays cool.
  # Persistence mode, or the cap is lost when the last client closes the card.
  systemd.services.gpu-clock-cap = {
    description = "Cap the GTX 1660's clock, its cooling cannot follow";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" ];
    path = [ config.hardware.nvidia.package.bin ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # the driver may not be up yet this early in the boot
      Restart = "on-failure";
      RestartSec = 5;
    };
    script = ''
      nvidia-smi -pm 1
      nvidia-smi -lgc 0,1350
    '';
    preStop = "nvidia-smi -rgc";
  };

  security.sudo.wheelNeedsPassword = false;
  services.openssh.enable = true;

  # Serial console on ttyS0, so `virsh console arcade2` on stella gives a login.
  boot.kernelParams = [ "console=tty0" "console=ttyS0,115200n8" ];

  # Dedicated games disk: vdb, a sparse qcow2 holding the ext4 filesystem
  # labelled "arcade2-games" (see libvirt-domain.xml), on the host's SATA SSD
  # dedicated to this VM since 2026-10-24. Until then vdb was that SSD
  # (ata-KINGSTON_SA400S37240G_50026B7282EA3CF3) passed straight through; the
  # filesystem was copied as is, so nothing changes here. Mounted by LABEL,
  # `nofail` so it never blocks boot.
  fileSystems."/games" = {
    device = "/dev/disk/by-label/arcade2-games";
    fsType = "ext4";
    options = [ "nofail" "x-systemd.device-timeout=10s" ];
  };
  # Steam library folder on the games disk, owned by the player. In Steam:
  # Settings -> Storage -> add /games/SteamLibrary.
  systemd.tmpfiles.rules = [ "d /games/SteamLibrary 0755 ludorl82 users - -" ];

  # VNC at arcade2.tptpt.in:5900 — forward to stella's arcade2 VNC proxy
  # (stella.tptpt.in:5902). LAN (VLAN10/50) + WireGuard sources only, IPv4.
  systemd.services.vnc-forward = {
    description = "Expose this VM's VNC on :5900 via stella's proxy";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.socat}/bin/socat TCP4-LISTEN:5900,fork,reuseaddr TCP4:172.16.10.140:5902";
      Restart = "always";
      RestartSec = 5;
      DynamicUser = true;
    };
  };
  networking.firewall.extraCommands = ''
    # LAN + WireGuard (10.200.0.0/24), IPv4.
    for net in 172.16.10.0/23 192.168.50.0/23 10.200.0.0/24; do
      iptables -A nixos-fw -p tcp -s "$net" --dport 5900 -j nixos-fw-accept
    done
  '';

  system.stateVersion = "26.05";
}
