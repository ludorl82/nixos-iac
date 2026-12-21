## Headless-reachable x86_64 NixOS installer for vega.
##
## vega has NO usable console - its discrete GPU won't output
## BIOS/console/text-mode video on any cable (VGA adapter OR native HDMI
## both stay blank; POST beeps confirm it powers up fine). So this
## installer image must come up on the network by itself so we can SSH in.
##
## Deliberately uses PLAIN DHCP on the untagged native VLAN (not the
## tagged VLAN10 the final system uses) - lowest-risk: no VLAN netdev to
## misconfigure, and we already know vega's NIC pulls a lease on the
## native VLAN (it grabbed 192.168.51.x during the earlier kexec). Find
## the lease by MAC 0c:c4:7a:73:59:58 in Kea on the router after boot.
##
## Once reachable, re-run nixos-anywhere against it (VARIANT_ID=installer
## image, so it skips kexec) WITH --generate-hardware-config this time,
## fixing the missing initrd storage modules that made the first install
## unbootable.
{ lib, ... }:
{
  networking.networkmanager.enable = lib.mkForce false;
  networking.wireless.enable = lib.mkForce false;
  networking.useNetworkd = true;
  networking.useDHCP = false;

  # DHCP on ANY ethernet device (Type=ether), not a specific name - works
  # on physical hosts (eno1) and libvirt/virtio VMs (ens3/enp1s0) alike.
  systemd.network = {
    enable = true;
    networks."10-lan" = {
      matchConfig.Type = "ether";
      networkConfig.DHCP = "yes";
      linkConfig.RequiredForOnline = "no";
    };
  };

  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBtnA0/++hTQXzuO1a3pFc9dJbR+PN40n6+mL6+Xv3Jo ludorl82@console"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICRIase1j+Dov1zjityJs84vXVRlAdiVzf0Er0STMN3h ludorl82@macbook-air"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDjgu3YgGJgrzgEfLAqATdAg/NCznP8cB9+62FviUfxO bob-nixos-anywhere"
  ];
}
