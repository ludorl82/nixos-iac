## Headless installer ISO for arcade2's nixos-anywhere install — twin of
## arcade1's. The VM boots this from a libvirt <cdrom>, comes up on the pinned
## static VLAN10 address, and nixos-anywhere installs into /dev/vda over SSH.
## net0 is matched by the MAC libvirt assigns (52:54:00:00:42:01); net1
## (VLAN50, which has DHCP) is the fallback.
{ lib, ... }:
{
  boot.kernelParams = [ "console=tty0" "console=ttyS0,115200n8" ];

  networking.networkmanager.enable = lib.mkForce false;
  networking.wireless.enable = lib.mkForce false;
  networking.useNetworkd = true;
  networking.useDHCP = false;

  systemd.network = {
    enable = true;

    networks."10-vlan10" = {
      matchConfig.MACAddress = "52:54:00:00:42:01";
      address = [ "172.16.10.142/23" ];
      routes = [ { Gateway = "172.16.10.254"; } ];
      networkConfig.DNS = "172.16.10.254";
      linkConfig.RequiredForOnline = "no";
    };

    networks."15-fallback-dhcp" = {
      matchConfig.Name = "en*";
      networkConfig.DHCP = "ipv4";
      linkConfig.RequiredForOnline = "no";
    };
  };

  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBtnA0/++hTQXzuO1a3pFc9dJbR+PN40n6+mL6+Xv3Jo ludorl82@console"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICRIase1j+Dov1zjityJs84vXVRlAdiVzf0Er0STMN3h ludorl82@macbook-air"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDjgu3YgGJgrzgEfLAqATdAg/NCznP8cB9+62FviUfxO bob-nixos-anywhere"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE5/SqZ/QJYqpFMnNmdrRkADx2TlJyWmMALAWU81PLFd ludorl82@bob fleet-deploy"
  ];
}
