# Made-up values for modules/private.nix, so this tree evaluates and builds
# without the private repo. Nothing here is real: the prefix is the
# documentation range, the hash is of no password anyone uses, and the
# certificate is a throwaway whose key was never kept.
{
  labo.private = {
    ipv6Prefix = "2001:db8:0:10";
    arcade = {
      user1 = "player1";
      hashedPassword = "!";
    };
    nas = {
      mac = "02:00:00:00:00:01";
      wolMac = "02:00:00:00:00:01";
    };
    wifi = {
      ssid = "example-ssid";
      pskRaw = "ext:psk_example";
    };
    voipms.subAccount = "000000_example";
    vault.user = "vault-user";
    mailAlias = {
      localPrefix = "alias_";
      domain = "example.com";
    };
    wan = {
      awsIp = "203.0.113.10";
      ipv6Delegated = "2001:db8::/56";
    };
    caCert = ./root-ca.example.crt;
  };
}
