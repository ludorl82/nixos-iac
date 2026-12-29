# The way back for the decision models' bench (k3s-iac banc-modeles,
# veille_decision.py). Before it measures on stella's CPU, the bench empties
# stella: its movable guests go to vega or luna (hosts/stella, decision-ctl
# « preparer »). When it is done it brings back the ones it moved, and a move
# is run on the SOURCE host: so the bench's key gets one forced command here.
#
#   ramener <vm>   move <vm> back to stella, live (vm-move). Exit 4 when the
#                  guest does not run here: the bench then asks the other host.
#
# Nothing else: the key cannot name another target than stella.
{ pkgs, ... }:
let
  decisionRetour = pkgs.writeShellScript "decision-retour" ''
    export PATH=/run/wrappers/bin:/run/current-system/sw/bin:$PATH
    set -- $SSH_ORIGINAL_COMMAND
    [ "$1" = ramener ] && [ -n "$2" ] && [ $# -eq 2 ] || { echo "usage: ramener <vm>"; exit 2; }
    case "$2" in *[!A-Za-z0-9_-]*) echo "nom de VM refusé"; exit 2 ;; esac
    # sudo: the user is not in the libvirtd group everywhere, and a plain virsh
    # fails on polkit, which read as « not here » (2026-12-25: two guests stayed).
    sudo -n virsh -c qemu:///system domstate "$2" 2>/dev/null | grep -q running || { echo "$2 ne roule pas ici"; exit 4; }
    echo "retour de $2 vers stella"
    sudo -n vm-move "$2" stella 2>&1 | tail -n 3
    exit "''${PIPESTATUS[0]}"
  '';
in
{
  users.users.ludorl82.openssh.authorizedKeys.keys = [
    ''command="${decisionRetour}",restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAl9JPVsemSeUyCLlqBtee29AKfBEpisrLqX5i3DS1sJ banc-modeles@k3s''
  ];
}
