## Shared desktop stack for the arcade gaming VMs (arcade1/arcade2).
##
## KDE Plasma 6 (Wayland), NOT GNOME — deliberately. Steam Remote Play on a
## Wayland host captures through the xdg-desktop-portal RemoteDesktop portal,
## and GNOME's portal re-asks "Allow remote interaction?" on EVERY session
## start with no way to persist the grant (open upstream request,
## xdg-desktop-portal-gnome#175). Until someone clicked Allow over VNC the
## stream was "Desktop Black Frame". Plasma 6.3+ has a pre-authorization
## table (`kde-authorized`) in the portal permission store, so the prompt can
## be suppressed declaratively and streaming works from cold boot, unattended.
##
## The host config still sets: services.displayManager.autoLogin.user,
## users, networking, GPU. Everything session-shaped lives here.
{ config, pkgs, lib, ... }:
{
  # --- Journal -> Loki -------------------------------------------------------
  # Added 2026-11-08: after the NVIDIA 595.112.07 bump nobody could see
  # whether comin had finished building the module, the arcades being absent
  # from Loki. Same Alloy config as aria/nova ({host="arcade1"}, `unit`).
  # The arcades are often off and are gaming hosts, so Alloy must neither
  # delay boot nor compete with the game (CPU, audio: arcade2 stuttered on
  # 2026-11-07): lowest CPU/IO priority, not ordered before anything, and a
  # cap on its memory. Loki being unreachable only makes it retry quietly.
  imports = [ ./journal-loki.nix ];

  systemd.services.alloy = {
    # start once the network is up, never hold up multi-user.target
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig = {
      Nice = lib.mkForce 19;
      CPUWeight = 10;
      IOWeight = 10;
      CPUSchedulingPolicy = "idle";
      MemoryHigh = "200M";
      MemoryMax = "300M";
    };
  };

  # --- Plasma 6 (Wayland), SDDM autologin -----------------------------------
  services.displayManager.sddm = {
    enable = true;
    wayland.enable = true;
  };
  services.desktopManager.plasma6.enable = true;
  services.displayManager.defaultSession = "plasma";
  services.displayManager.autoLogin.enable = true;   # user set per-host

  # --- Deploys: next boot, never mid-game ------------------------------------
  # comin switched arcade2 live on 2026-10-19, eight minutes into a Civ VII
  # session: the flake.lock bump moved glibc 2.42 -> 2.44 and Mesa 26.2.3 ->
  # 26.2.5, /run/opengl-driver flipped to drivers built against the new glibc,
  # and the game -- still on the old one -- segfaulted in libc four seconds
  # later. steamwebhelper, vulkandriverquery and wpctl followed, all dying in
  # libc before reaching their own code. So "boot": an update waits for the
  # next boot. Always on since 2026-12-27, they are rebooted by the weekly
  # updates (scripts/weekly-updates.sh), never while in game mode. Until then
  # the nightly drift check reads the staged revision (modules/drift-check.nix).
  labo.cominOperation = "boot";

  # --- Memory --------------------------------------------------------------
  # The arcades are 12 GB guests since 2026-12-27 (8 before; a k3s agent lives
  # there too). zram is the cushion for a long late game: swapping to compressed
  # RAM stutters a little where running out would kill the game. Check with
  # `free -h` around turn 200.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  # --- Locale ---------------------------------------------------------------
  # These are the only fleet hosts a PERSON looks at directly (Plasma panel
  # clock, Steam's library/playtime, game save timestamps), so they must show
  # wall-clock local time, not the UTC every headless node runs. Matches
  # encodeur, the other host with a human-facing surface.
  time.timeZone = "America/Toronto";

  # --- Steam + Remote Play --------------------------------------------------
  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
  };

  # Pre-authorize the (empty) host app-id for the RemoteDesktop portal so
  # Steam's capture starts with no dialog. Non-sandboxed apps resolve to the
  # empty app_id ("" = any host app — acceptable on a single-purpose gaming
  # VM). Equivalent of: flatpak permission-set kde-authorized remote-desktop "" yes
  # done via the PermissionStore D-Bus API (no flatpak CLI on the box).
  # Idempotent; runs at every graphical login.
  systemd.user.services.steam-portal-preauth = {
    description = "Pre-authorize Steam for the KDE remote-desktop portal";
    wantedBy = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      ${pkgs.systemd}/bin/busctl --user call \
        org.freedesktop.impl.portal.PermissionStore \
        /org/freedesktop/impl/portal/PermissionStore \
        org.freedesktop.impl.portal.PermissionStore \
        SetPermission sbssas kde-authorized true remote-desktop "" 1 yes
    '';
  };

  # --- LAN play between the two arcade guests --------------------------------
  # Asked for 2026-09-17, and the shape was the user's call after the narrower
  # alternative was put to them. Routing was never the obstacle: both guests
  # sit on VLAN10 in the same /23 (arcade1 .141, arcade2 .142) and are
  # single-homed, so a packet from one already reaches the other's NIC. What
  # stopped it is each guest's own `nixos-fw`, which drops everything inbound
  # bar the few ports declared in this module and the host configs.
  #
  # THIS IS AN UNRESERVED TRUST BETWEEN THE TWO VMS, not a port opening, and it
  # is worth naming plainly. The alternative considered and rejected was Steam's
  # documented ranges (UDP 27000-27100 + 4380, TCP 27015-27037): narrower, but
  # it misses any title that strays outside them, and the way you find that out
  # is a game that will not see its peer mid-evening. Two named addresses is
  # also a smaller hole than a port range opened to the whole /23, which is
  # where a port-list version drifts once someone adds the next game.
  #
  # Broadcast discovery needs no separate rule: a broadcast frame from the peer
  # still carries the peer's address as its source, so `-s` matches it.
  #
  # Each guest ends up with a rule naming ITSELF too. Deliberate — one list for
  # both hosts, no per-host divergence to drift (these two have already drifted
  # once; see the driver-branch notes in their host configs). A packet sourced
  # from the guest's own address never arrives on its inbound path, so that
  # rule simply never matches.
  #
  # CONCATENATES with the `extraCommands` each host config sets for VNC on 5900
  # (`extraCommands` is a lines option) — it does not replace it.
  networking.firewall.extraCommands = ''
    for peer in 172.16.10.141 172.16.10.142; do
      iptables -A nixos-fw -s "$peer" -j nixos-fw-accept
    done
  '';

  # --- Never lock / blank / idle / sleep ------------------------------------
  # Headless streaming host: Remote Play can only stream a live, unlocked
  # session. [$i] marks the groups immutable so per-user settings can't
  # re-enable locking.
  environment.etc."xdg/kscreenlockerrc".text = ''
    [Daemon][$i]
    Autolock=false
    LockOnResume=false
  '';
  environment.etc."xdg/powerdevilrc".text = ''
    [AC][Display][$i]
    DimDisplayWhenIdle=false
    TurnOffDisplayWhenIdle=false

    [AC][SuspendAndShutdown][$i]
    AutoSuspendAction=0
    PowerButtonAction=0
  '';

  # Belt-and-braces at the systemd layer.
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;

  # Steam in the session, so the Remote Play host is up without anybody at the
  # screen, but in game mode only: steam-gate (arcade-node.nix) starts and
  # stops this unit, and leaves the flag that lets it start with the session.
  # Modelled on what the XDG autostart generator wrote for it before
  # 2026-12-27. `-silent` starts it minimised to the tray. (The one-time Steam
  # *account* login is still manual, over VNC; it persists.)
  systemd.user.services.steam-arcade = {
    description = "Steam (game mode)";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    unitConfig = {
      ConditionPathExists = "/run/steam-gate/open";
      ConditionUser = config.services.displayManager.autoLogin.user;
    };
    # the session's PATH, not the short one NixOS gives a unit: Steam and the
    # games look for their tools there
    environment.PATH = lib.mkForce null;
    restartIfChanged = false;
    serviceConfig = {
      Type = "exec";
      ExitType = "cgroup";   # Steam re-executes itself when it updates
      ExecStart = "/run/current-system/sw/bin/steam -silent";
      TimeoutStopSec = 20;
      Slice = "app.slice";
    };
  };
}
