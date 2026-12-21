# Who can decrypt each file of this directory. Read by the `agenix` command
# line (to create, edit or re-encrypt a secret), never by a host: a host only
# needs the .age file and its own SSH host key.
#
# A secret is encrypted for the hosts that use it and for the console, from
# where it is edited. Nothing here is secret: these are public keys.
#
#   agenix -e <name>.age        edit (from the console, in this directory)
#   agenix -r                   re-encrypt everything after changing a list
#
# A host's key is read ON the host, over a session already trusted:
#   cat /etc/ssh/ssh_host_ed25519_key.pub
# A reinstalled host has a new key: add it here and re-encrypt, or the host
# starts without its secrets.
#
# First secret 2026-12-17 (worker2's pulse); the other plain tokens of the
# repo followed on 2026-12-18. Every value here was in the git history in
# clear before that: rotate it before the history goes public.
let
  console = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIBtnA0/++hTQXzuO1a3pFc9dJbR+PN40n6+mL6+Xv3Jo";
  aws = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINtHgJLVFrrJ9uUQ8LNLot8SHr8D1pENtOEsCeDo1uvC";
  bob = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMNryG7MFi9Tnuqrxw8hDfREj4lQ1F3DV9MeNVVJzUlM";
  coquille = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIE86HzjHTmv4LACe6GfO/LwL8rBQX1lvrdTONetaA/aJ";
  luna = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGRPQ/e93ZBA3H6qSw31MbrnkvcRD9XM5DH2v0sgwEBM";
  stella = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKNtGTxMdrB/qt3l2MkEEOyE9NsF/ZOEbABdOhrJNQmL";
  vega = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILv1x57VylPFJRzcT5+cKChstanYlMZUc1DuF0DQTEge";
  worker1 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMyCdiXY1xyB0rwOqCGCnCdjdSstDiQkDWgU3Ly+OmKN";
  worker2 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIArpPc1YgtuH1fKtUO779ONh96y0Q8jvFviqQf471OtV";
  ups = [ bob worker1 worker2 luna stella vega console ];
in
{
  # Kuma push URL of monitor 53, the survivor island's pulse (house-heartbeat.nix).
  "kuma-survivor-pulse.age".publicKeys = [ worker2 console ];

  # ntfy token of the power alerts (modules/secret-ntfy-ups.nix): every host
  # that runs upsmon, plus the two wake timers.
  "ntfy-ups.age".publicKeys = ups;

  # The bastion's scripts (modules/bastion.nix, modules/ha-backup.nix).
  "ntfy-weekly-updates.age".publicKeys = [ worker2 console ];
  "kuma-weekly-updates.age".publicKeys = [ worker2 console ];
  "kuma-wan-ip.age".publicKeys = [ worker2 console ];
  "kuma-webdav-canary.age".publicKeys = [ worker2 console ];
  "kuma-ha-backup.age".publicKeys = [ worker2 console ];

  # scripts/homelab-backup.sh: one monitor per host, so one file per host,
  # both decrypted under the name kuma-homelab-backup.
  "kuma-homelab-backup-worker2.age".publicKeys = [ worker2 console ];
  "kuma-homelab-backup-coquille.age".publicKeys = [ coquille console ];

  # hosts/aws/scripts.
  "kuma-aws-homelab-backup.age".publicKeys = [ aws console ];
  "kuma-frigate-snapshots.age".publicKeys = [ aws console ];
  "kuma-frigate-lowres.age".publicKeys = [ aws console ];
  "kuma-keepass-backup.age".publicKeys = [ aws console ];
}
