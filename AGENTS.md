# NixLab — Guidelines

Flake NixOS 26.11 (x86_64-linux) pour la VM `nixlab` (hostname dans `constants.nix`), joignable via l'alias SSH `nixlab-lite`.
Plateforme de dev : Windows 11 avec PowerShell 7. Branche de travail : `nixlab_lite` (`remote.env` → `https://github.com/Qentah/nixlab.git`).

## Structure
- `flake.nix` : entrée `nixpkgs` (`nixos-26.11`) + input `hardware` (`file:///etc/nixos/hardware-configuration.nix`, `flake = false`) ; `nixosConfigurations.${constants.hostname}` avec `modules` = `configuration.nix`, `addins/*.nix`, `hardware.outPath`. Activer/désactiver un addin = modifier cette liste.
- `configuration.nix` : systemd-boot/EFI, hostname, DHCP, pare-feu, fuseau `Europe/Paris`, locale `fr_FR.UTF-8`, flakes, OpenSSH (mot de passe désactivé, `AllowUsers = [ "admin" ]`, root interdit), utilisateur `admin` (`wheel`), sudo `NOPASSWD` limité à `nixos-rebuild`, `stateVersion = "26.11"`.
- `constants.nix` : source de vérité unique (`rec`) : `hostname`, `baseDomain`, `vaultDomain`, `vaultwardenPort`, `vaultwardenBackupDir`, `repoDir`, `secretsDir`, `caddyEnvFile`, `resticRcloneConfigFile`, `resticPasswordFile`, `tailscaleAuthKeyFile`, `kdriveDriveId`, `kdriveSyncTokenFile`. Importer via `./constants.nix` (racine) ou `../constants.nix` (addins) ; ne jamais dupliquer une valeur.
- `addins/` :
  - `tailscale.nix` : Tailscale, `authKeyFile` en chaîne (lu au runtime), `openFirewall`, `useRoutingFeatures = "none"`, flags `--hostname=<hostname>`, `--ssh`, `--accept-dns=true`.
  - `caddy.nix` : Caddy + plugin DNS Infomaniak (`github.com/caddy-dns/infomaniak@v1.0.2`), `environmentFile = constants.caddyEnvFile`, `globalConfig` `acme_dns infomaniak {env.INFOMANIAK_API_TOKEN}`. Ne déclare aucun vhost : `vaultwarden.nix` ajoute `services.caddy.virtualHosts.${vaultDomain}` (reverse proxy `127.0.0.1:<port>`).
  - `vaultwarden.nix` : Vaultwarden sur `127.0.0.1:<vaultwardenPort>`, `backupDir = constants.vaultwardenBackupDir`, `SIGNUPS_ALLOWED = true`, `IP_HEADER = "X-Forwarded-For"`, `TRUSTED_PROXIES = "127.0.0.1"` ; ajoute le vhost Caddy. Dépend de l'addin `caddy`.
  - `restic.nix` : sauvegardes de `vaultwardenBackupDir` vers deux cibles : `lan` (horaire, `--keep-within 7d`) et `kdrive` (quotidien, `--keep-last 5`). Dépôts `rclone:lan:vaultwarden` et `rclone:kdrive:vaultwarden`, `rcloneConfigFile` = `constants.resticRcloneConfigFile`, `passwordFile` = `constants.resticPasswordFile`, `initialize = true`, `timerConfig = null`. Les timers amont (`backup-vaultwarden`) sont neutralisés (`mkForce [ ]`) ; orchestration par `vaultwarden-backups-<cible>.service`/`.timer` avec verrou `flock` sur `/run/vaultwarden-backups.lock` : démarre `backup-vaultwarden` puis `restic-backups-vaultwarden-<cible>.service`. Sudo `NOPASSWD` : `systemctl start vaultwarden-backups-<cible>.service`.
  - `qemu-guest.nix` : `services.qemuGuest.enable = true`.
  - `kdrive-sync.nix` : miroir rclone `kdrive-native:` → `lan-storage:Files/Sync/kdrive/` toutes les 15 min (`*:00,15,30,45:00`, `DeferReactivation`), `--max-delete 100`. Au premier passage, `preStart` génère `/var/lib/kdrive-sync/rclone.conf` (copie de `constants.resticRcloneConfigFile` + remote `[kdrive-native]` avec `drive_id = constants.kdriveDriveId` et `token` = `constants.kdriveSyncTokenFile`). Dépend de l'addin `restic` et du secret kDrive. Le fichier d'état n'est pas régénéré : pour changer le remote, supprimer `/var/lib/kdrive-sync/rclone.conf` sur la VM (ou l'éditer) puis relancer le service.
- `secrets/` : ignoré par Git sauf `*.example`. Chaque secret a son gabarit `.example` suivi : `caddy/caddy.env` (`INFOMANIAK_API_TOKEN`), `restic/password`, `restic/rclone.conf` (remotes `lan-storage`/`kdrive-storage` + alias `lan`/`kdrive`), `kdrive-sync/token.json`, `tailscale/tailscale.authkey`. `secrets/telegram/telegram.ini` existe localement mais n'est consommé par aucun addin.
- `ops/` et `scripts/` :
  - `ops/0.init_ssh.ps1` : lit `.ssh/config` ; exige exactement un `Host` contenant `pw` et un seul `*.pub` dans `.ssh/` ; avec mot de passe SSH, ajoute la clé publique dans `~/.ssh/authorized_keys` (idempotent). Le serveur doit autoriser temporairement `PasswordAuthentication`.
  - `ops/1.push.ps1` : alias codé en dur `nixlab-lite` ; archive `git ls-files` + tous les fichiers de `secrets/` (y compris ignorés), puis `tar | base64` par SSH vers `~/nixlab` (remplace la destination ; chmod 700 dossiers / 600 fichiers secrets, 755 `scripts/*.sh`).
  - `ops/2.rebuild.ps1` : `ssh -t nixlab-lite 'bash "$HOME/nixlab/scripts/rebuild.sh"'` (tty pour le mot de passe sudo).
  - `scripts/rebuild.sh` : copie le dépôt sans `secrets/` ni `.git` dans un dossier temporaire et lance `sudo nixos-rebuild switch --flake "$build#nixlab"` (le `#nixlab` est codé en dur : à aligner si `hostname` change).
- `.ssh/` : ignoré par Git sauf `config.example` (Hosts `nixlab-lite-pw` pour l'init, `nixlab-lite` pour push/rebuild, clé privée `.ssh/lab`). `.dsh/` ignoré.
- `doc/suggestion/evol/sauvegardes-multi-services.md` : plan conditionnel d'évolution multi-sources des sauvegardes Restic.
- `hardware-configuration.nix` vit sur la VM (`/etc/nixos`), hors dépôt.

## Conventions
- Nouvel addin : créer `addins/<nom>.nix` (`{ ... }:` ou `{ pkgs, ... }:`), importer `../constants.nix` si besoin, ajouter le chemin à `modules` dans `flake.nix`. Ajouter les valeurs partagées dans `constants.nix`, jamais en dur. Vérifier les dépendances entre addins (ex. `vaultwarden` → `caddy`, `kdrive-sync` → `restic`).
- Secrets : jamais dans Git ni dans le store Nix. Passer le chemin en chaîne (ex. `environmentFile`, `authKeyFile`), lu au runtime ; créer le gabarit `.example` correspondant et ajouter la constante dans `constants.nix`.
- Nix : 2 espaces, modules concis. Commentaires et commits en français, commits conventionnels `feat(scope): ...`.
- Scripts `ops/*.ps1` : PowerShell 7 (`#Requires -Version 7.0`, `$ErrorActionPreference = 'Stop'`), messages d'erreur en français. `.ssh/config` et l'alias `nixlab-lite` sont supposés présents à la racine du dépôt.
- Sudo : n'ajouter de règles `NOPASSWD` que pour des commandes précises (`security.sudo.extraRules`) ; les règles de `restic.nix` suivent ce modèle.
- Backups : suivre la structure d'`addins/restic.nix` (cibles `lan`/`kdrive`, orchestrateurs verrouillés, unités amont neutralisées) ; pour plusieurs sources, appliquer `doc/suggestion/evol/sauvegardes-multi-services.md`.
- Si `hostname` ou `repoDir` change : aligner `scripts/rebuild.sh` (`#nixlab`), `.ssh/config`, et les chemins `$HOME/nixlab` des scripts `ops/`.

## Déploiement
- Prérequis : copier `.ssh/config.example` → `.ssh/config` et le renseigner, placer la clé privée `.ssh/lab` + `.ssh/lab.pub`, copier chaque `secrets/*/*.example` vers son fichier réel.
- Setup SSH initial : `ops/0.init_ssh.ps1`. Puis, uniquement sur demande explicite : `ops/1.push.ps1` puis `ops/2.rebuild.ps1` (dans cet ordre).
- Sauvegarde manuelle : `sudo systemctl start vaultwarden-backups-lan.service` ou `...-kdrive.service` (autorisé sans mot de passe).
- Unités utiles : `restic-backups-vaultwarden-<cible>.service`, `vaultwarden-backups-<cible>.timer`, `kdrive-sync.timer`.
- Pas de Nix en local : la validation se fait au rebuild (`nix flake check` si Nix est disponible).
