## The fleet's private values, as options.
##
## This repo's code is meant to be read by anyone; a handful of values are
## not (a delegated IPv6 prefix, the name of a person in an account, a MAC
## address, an account number, the private root certificate). They are
## declared here and set in ONE place: `private/` in the private repo,
## `private.example/` in the public tree, which evaluates and builds with
## made-up values (flake.nix picks whichever exists).
##
## No option has a default on purpose: a value missing from `private/` must
## fail the evaluation, not fall back to an example on a real machine.
##
## Why not agenix: it decrypts at activation, and these are read at
## evaluation (a user name, an address in a network unit).
{ lib, ... }:
let
  str = description: lib.mkOption { type = lib.types.str; inherit description; };
in
{
  options.labo.private = {
    ipv6Prefix = str "The first four groups of the house's delegated IPv6 /64 on VLAN 10, no trailing colon.";
    arcade = {
      user1 = str "Login of arcade1's desktop user.";
      hashedPassword = str "SHA-512 crypt of the arcades' initial desktop password (seed only: changed with passwd in the guest).";
    };
    nas = {
      mac = str "MAC of the NAS's physical port, for the Wake-on-LAN after a power cut (modules/nas-wake.nix).";
      wolMac = str "MAC the bastion's power-ctl wakes the NAS with (modules/bastion.nix).";
    };
    wifi = {
      ssid = str "SSID the Wi-Fi satellites join.";
      pskRaw = str "wpa_supplicant pskRaw for that SSID: an `ext:` reference into the host's secrets file, never the key.";
    };
    voipms.subAccount = str "voip.ms SIP sub-account Asterisk registers with (the account number is part of it).";
    vault.user = str "Login of the KeePass WebDAV service (also the prefix of its backups' names).";
    mailAlias = {
      localPrefix = str "What comes before the per-site hash in the mail aliases KeePass entries get.";
      domain = str "Domain of those aliases.";
    };
    wan = {
      awsIp = str "Public IPv4 of the aws host, kept in the Cloudflare allow-lists next to the house's.";
      ipv6Delegated = str "The house's delegated IPv6 prefix, in CIDR form, for the same allow-lists.";
    };
    caCert = lib.mkOption {
      type = lib.types.path;
      description = "The lab's private root certificate (PEM), trusted fleet-wide (modules/private-ca.nix).";
    };
  };
}
