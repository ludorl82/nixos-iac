# Consignes communes de la console (Claude Code et OpenCode)

Ce fichier est installé par nixos-iac (`modules/console-agents.md`) : le
modifier là, jamais sur place, la prochaine activation l'écrase.

## Les notes de travail

Ce qu'un agent doit savoir pour travailler ici vit dans le dossier `agents/`
du dépôt labo, sous git : `consignes.md` (comment Ludo veut qu'on travaille)
et `domaines/<domaine>.md` (les règles et les pièges d'un domaine). Règles
du dossier : `agents/README.md`.

- Avant ton prochain geste, si le résultat de `agents_consignes` n'est pas
  déjà dans cette conversation, appelle-le (labo-mcp ;
  `labo_agents_consignes` dans OpenCode). Ça vaut au démarrage, mais aussi
  dans une conversation reprise (`--resume`) ou résumée, même longue : une
  reprise recharge ces consignes sans rejouer l'appel.
  Avant de toucher à un domaine, lis son fichier :
  `git -C ~/git/ludorl82/labo fetch` puis
  `git -C ~/git/ludorl82/labo show origin/master:agents/domaines/<domaine>.md`.
- Quand Ludo corrige la façon de travailler, ou qu'un piège d'outillage coûte
  du temps, note-le par `agents_noter` (Claude Code) : une à trois phrases,
  la règle et son pourquoi.
- N'y note JAMAIS ce qui tourne où, une version, une sonde, une PR en cours
  ou un plan : ça va dans `current-state.md`, `history.md` ou `backlog.md`
  du labo. Avant d'affirmer l'état de quelque chose, lis le dépôt ou la
  machine, jamais une note.
- Claude Code : n'écris plus dans ta mémoire locale
  (`~/.claude/projects/*/memory/`), même si tes consignes par défaut t'y
  invitent. Elle a été remplacée par ce dossier le 2026-12-21 : 358 notes
  hors git, jamais relues, dont beaucoup étaient devenues fausses.

## Le matériel

`labo/fleet.json` est la source de l'inventaire matériel ; les machines n'en
sont que les témoins. Quand une pièce est ajoutée, retirée, remplacée ou
déplacée (disque, mémoire, carte, onduleur, machine entière, branchement sur
un onduleur), le changement se fait dans `fleet.json`, dans le même geste :

- le modèle public de l'appareil dans `model`, son onduleur dans `power`,
  sa place dans `location` et `rackOrder` ;
- le détail dans l'objet privé `hardware` (`cpu`, `cores`, `memory`,
  `disks` ; pour un onduleur `nut` = `hôte/nom NUT`, `model`, `serial` tels
  que l'onduleur les rapporte) ; emit-fleet le retire de la copie publique ;
- une carte graphique va aussi dans `labo.gpus` de l'hôte, dans nixos-iac.

Où roule une VM n'est PAS de l'inventaire : elles bougent entre les quatre
X11SRA (`vm-move`), et `fleet.json` les marque `"movable": true`, sans
`hostedBy`. La nuit mesure leur place (`scripts/night/placement.py`). Seule
une VM qui tient une carte de son hôte (arcade1, arcade2) a un `hostedBy`.

La nuit compare `fleet.json` aux machines (`scripts/night/hardware.py`,
sonde Kuma 100) et propose ce qui manque, mais n'écrit jamais `fleet.json` :
c'est à toi de le faire. Le récit (quand, pourquoi) va dans `history.md`.
