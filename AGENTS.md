# NixLab — Guidelines

Flake NixOS 26.11 (`x86_64-linux`) pour la VM `nixlab` (`constants.hostname`), alias SSH `nixlab-lite`.
Dev sur la VM elle-même (tunnel VS Code, dépôt `~/nixlab`) ; Windows 11 = client SSH/VS Code, sans Nix.
Branche de travail : `nixlab_lite` ; `main` = version stable, publiée uniquement sur demande explicite.
Produit/utilisateur : [README.md](README.md) · Détails techniques : [docs/](docs/README.md).

## Contexte Nixy (OpenClaw)

Nixy vit sur cette VM ; son workspace (`/var/lib/openclaw/workspace`) est distinct de ce dépôt.
Le dépôt lui est accessible en lecture/écriture (ACL), mais jamais `secrets/`.
Quand Nixy travaille ici, il suit ce fichier ; les détails OpenClaw sont dans [docs/openclaw.md](docs/openclaw.md).

## Commandes utiles

```bash
# Valider le flake sans compiler (~7 s, sur la VM)
nix eval --raw .#nixosConfigurations.nixlab.config.system.build.toplevel.drvPath
# Rebuild (toujours sur la VM)
bash ~/nixlab/scripts/rebuild.sh
# Logs OpenClaw : config invalide, erreurs
journalctl -u openclaw | grep -i invalid
```

## Architecture (vue courte)

| Chemin | Rôle |
| --- | --- |
| `flake.nix` | Entrée nixpkgs 26.11 + hardware local (`file:///etc/nixos/...`) ; liste explicite des addins dans `modules` |
| `configuration.nix` | Socle : boot, réseau/pare-feu, SSH durci (`ens18` + `tailscale0`), utilisateur `admin`, sudo limité à `nixos-rebuild`, swap 4 Gio, GC/générations, limites RAM nix-daemon |
| `constants.nix` | Source de vérité unique (`rec`) ; importer via `./constants.nix` (racine) / `../constants.nix` (addins), ne jamais dupliquer |
| `addins/*.nix` | Un service par module, ajouté à `modules` dans `flake.nix` (voir tableau ci-dessous) |
| `plugins/` | Plugins OpenClaw locaux montés via `../plugins/<nom>` |
| `secrets/` | Hors Git (sauf `*.example`), hors store ; chemins passés en chaînes, lus au runtime |
| `scripts/` | `rebuild.sh` (build VM), `win11-vm.sh` + gabarit autounattend |
| `docs/` | Documentation technique détaillée par domaine (ce qui ne tient pas ici) |

| Addin | Rôle | Dépend de | Détails |
| --- | --- | --- | --- |
| `tailscale.nix` | Accès privé, SSH tailnet | | [services.md](docs/services.md#addinstailscalenix) |
| `caddy.nix` | HTTPS auto (DNS Infomaniak), tous les vhosts | | [services.md](docs/services.md#addinscaddynix) |
| `vaultwarden.nix` | Coffre-fort local/tailnet | `caddy` | [services.md](docs/services.md#addinsvaultwardennix) |
| `restic.nix` | Backups Vaultwarden (LAN + kDrive) | | [backups.md](docs/backups.md#addinsresticnix) |
| `kdrive-sync.nix` | Miroir kDrive → SMB LAN | `restic` | [backups.md](docs/backups.md#addinskdrive-syncnix) |
| `notify.nix` | Alertes Telegram (repli mail Zoho), rappel mensuel | | [backups.md](docs/backups.md#addinsnotifynix) |
| `cockpit-machines.nix` | KVM/libvirt, TPM, Cockpit + VM Win11 | | [cockpit-machines.md](docs/cockpit-machines.md) |
| `win11-rdp.nix` | Forward RDP Tailscale → VM Win11 | `tailscale`, `cockpit-machines` | [cockpit-machines.md](docs/cockpit-machines.md#windows-11) |
| `qemu-guest.nix` | Agence invité QEMU | | [services.md](docs/services.md#addinsqemu-guestnix) |
| `openclaw.nix` | Agent Telegram Nixy | `cockpit-machines` (VM) | [openclaw.md](docs/openclaw.md) |
| `vscode-tunnel.nix` | Tunnel VS Code + accès GitHub VM | | [vscode-tunnel.md](docs/vscode-tunnel.md) |

## Conventions

- **Nouvel addin** : `addins/<nom>.nix` (`{ ... }:` ou `{ pkgs, ... }:`), importer `../constants.nix` si besoin, ajouter à `modules` dans `flake.nix`. Vérifier les dépendances entre addins.
- **Valeurs partagées** : toujours dans `constants.nix`, jamais en dur.
- **Secrets** : jamais dans Git ni dans le store ; passer le chemin en chaîne (`environmentFile`, `authKeyFile`…), créer le `.example` et la constante correspondante.
- **Nix** : 2 espaces, modules concis ; commentaires et commits en français (`feat(scope): ...`).
- **Sudo** : `NOPASSWD` uniquement pour des commandes précises (`security.sudo.extraRules`), voir `restic.nix`.
- **Backups** : suivre le modèle `restic.nix` (cibles `lan`/`kdrive`, orchestrateurs `flock`, unités amont neutralisées).
- **Si `hostname` ou `repoDir` change** : aligner `scripts/rebuild.sh` (`#nixlab`), le nom du tunnel et `vscode.dev/tunnel/<hostname>`.

## Pièges connus

- **OpenClaw — schéma strict** : toute clé inconnue fait échouer le gateway (code 78 → 502 sur `claw.lab.qenta.fr`, bot muet). Valider avant rebuild (voir [openclaw.md](docs/openclaw.md#pièges-et-validation)).
- **OpenClaw — clé interdite** : `agents.entries.main.sharedAgentsDir` n'existe pas ; le contexte passe par `hooks.internal.entries."bootstrap-extra-files"` + `shared/AGENTS.md` dans le workspace.
- **PATH système** : ni `jq`, ni `node`, ni `python3`, ni `sqlite3`, ni `restic` ; `perl`, `curl`, `rclone` présents. Dans les scripts, utiliser les chemins Nix (`${pkgs.jq}/bin/jq`).
- **Droits** : les `ExecStartPre` d'`openclaw` tournent root (`+script`) ; les commandes de l'agent tournent sous `openclaw` et ne lisent jamais `secrets/`.
- **Pas de Nix sous Windows** : validation et rebuild se font toujours sur la VM.

## Déploiement

- Prérequis : copier chaque `secrets/*/*.example` vers son fichier réel ; renseigner `constants.nix` (`baseDomain`, `kdriveDriveId`).
- Cycle : éditer → commiter sur `nixlab_lite` → `bash ~/nixlab/scripts/rebuild.sh` (sur la VM).
- Publication stable : **uniquement sur demande explicite** — `git push --dry-run origin nixlab_lite:main`, puis `git push origin nixlab_lite:main` et `git push origin nixlab_lite`. Ne jamais pousser automatiquement.
- Mise en service du tunnel VS Code, accès GitHub et sauvegardes manuelles : [vscode-tunnel.md](docs/vscode-tunnel.md), [backups.md](docs/backups.md).
- Unités utiles : `openclaw.service`, `vaultwarden-backups-<cible>.timer`, `kdrive-sync.timer`, `vscode-tunnel.service`.
