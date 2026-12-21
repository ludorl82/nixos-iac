## Headless installer for the coquille console VM. VLAN10 has NO DHCP
## server, and the VM sits on VLAN10 via macvtap (untagged to the guest),
## so the installer pins a STATIC IP (coquille's final address) on its
## single virtio NIC - can't rely on DHCP the way the physical-host
## installers do. Reachable at 172.16.10.136 over SSH the moment it boots;
## then nixos-anywhere --flake .#coquille installs the real system onto
## /dev/vda.
{ lib, ... }:
{
  networking.networkmanager.enable = lib.mkForce false;
  networking.wireless.enable = lib.mkForce false;
  networking.useNetworkd = true;
  networking.useDHCP = false;

  systemd.network = {
    enable = true;
    networks."10-lan" = {
      matchConfig.Type = "ether";
      networkConfig = {
        Address = "172.16.10.136/23";
        Gateway = "172.16.10.254";
        DNS = "172.16.10.254";
      };
      linkConfig.RequiredForOnline = "no";
    };
  };

  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBtnA0/++hTQXzuO1a3pFc9dJbR+PN40n6+mL6+Xv3Jo ludorl82@console"
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICRIase1j+Dov1zjityJs84vXVRlAdiVzf0Er0STMN3h ludorl82@macbook-air"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE5/SqZ/QJYqpFMnNmdrRkADx2TlJyWmMALAWU81PLFd ludorl82@bob fleet-deploy"
  ];
}
