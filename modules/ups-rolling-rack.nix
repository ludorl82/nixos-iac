# NUT master for the rolling rack's LX1500GU: the generic master
# (modules/ups-master.nix) plus what this one unit needs. Imported by the
# single host that holds its USB cable. luna and vega follow it through
# modules/ups-client.nix, which carries this host's address.
#
# stella since 2026-12-25, bob before. The master must sit on the battery
# side (bob no longer does) and must come back by itself: worker2's rack-wake
# powers stella on through its BMC, vega has none.
#
# Moving it to another host, beside the cable and this import:
# /var/lib/nut/monclient-password must be the shared one (every client has it)
# and /var/lib/nut/kuma-push-url (root 0600) must follow, it feeds Kuma 79.
{ lib, pkgs, ... }:
{
  imports = [ ./ups-master.nix ];

  # Killpower OPT-OUT for the rolling rack (drill #2 lesson, 2026-08-04):
  # the LX1500GU never restores output on its own after a full power-off —
  # front-button only, no auto-restart toggle exists on this firmware. So
  # cutting output guarantees a stranded rack. Instead: a UPS-driven
  # shutdown leaves the outlets HOT, the four BMCs stay powered (~5 W on
  # the battery's post-FSD reserve, then mains), and worker2's rack-wake
  # latch (modules/rack-wake.nix, powered by the survivor OR700 with
  # pfSense) IPMI-powers everything back on when the mains return.
  systemd.shutdown."nut-killpower" =
    lib.mkForce (pkgs.writeShellScript "nut-killpower-disabled" "exit 0");
  # nixpkgs ships its own killpower unit, which runs `upsdrvctl shutdown` on
  # the same POWERDOWNFLAG: without this the opt-out above opts out of nothing.
  systemd.services.ups-killpower.enable = lib.mkForce false;

  # Fire the low-battery cascade at 50 % instead of the unit's 10 %: with
  # outlets staying hot (no killpower), the remaining half feeds the four
  # BMCs (~5 W) for many hours of wake-latch runway, and the earlier
  # trigger keeps well clear of the battery gauge's post-deep-cycle lies
  # (drill #2: "34 %" collapsed to LB instantly). Driver-level override —
  # NUT synthesizes LB at this threshold regardless of UPS firmware.
  # ignorelb is REQUIRED for the override to matter: without it usbhid-ups
  # only raises LB when the UPS firmware says so (found live 2026-08-04 —
  # the cascade sat idle at 49% until the unit's own 10%-ish signal fired).
  # With ignorelb the driver evaluates charge/runtime against the .low
  # values itself.
  # runtime.low: with ignorelb the driver ALSO raises LB when the firmware's
  # runtime estimate dips to battery.runtime.low (default 300 s) — even
  # on mains. At 50-70 % load the LX1500GU's estimate oscillates 300-690 s
  # and tripped a false "battery is low" ntfy on 2026-08-23 16:19 (OL,
  # 100 %). Drop the runtime floor so LB is decided by charge alone.
  power.ups.ups.qnapups.directives = [
    "override.battery.charge.low = 50"
    "override.battery.runtime.low = 60"
    "ignorelb"
  ];
}
