# Architecture

Retour : [../AGENTS.md](../AGENTS.md) · Index : [README.md](README.md)

## Vue d'ensemble

- Flake NixOS 26.11 (`x86_64-linux`) pour la VM `nixlab` (hostname dans `constants.nix`), joignable via l'alias SSH `nixlab-lite`.
- Environnement de dev : la VM elle-même (VS Code Remote Tunnels, dépôt `~/nixlab`) ; Windows 11 reste un client SSH/VS Code.
- Branche de travail : `nixlab_lite`. `main` est la version stable, publiée uniquement à la demande (`remote.env` → `https://github.com/Qentah/nixlab.git`).
- Pas de Nix sous Windows : les builds et validations se font toujours sur la VM.

## `flake.nix`

- Entrée `nixpkgs` : `github:NixOS/nixpkgs/nixos-26.11`.
- Entrée `hardware` : `file:///etc/nixos/hardware-configuration.nix` (`flake = false`).
- `nixosConfigurations.${constants.hostname}` : `system = "x86_64-linux"`, `modules` = `./configuration.nix`, `./addins/*.nix` (liste explicite) et `hardware.outPath`.
- Activer ou désactiver un addin = modifier la liste `modules`.

## `configuration.nix`

- Boot : systemd-boot/EFI (`canTouchEfiVariables`), menu limité à 5 entrées.
- Réseau : hostname depuis `constants.nix`, DHCP, pare-feu activé.
- Locales : fuseau `Europe/Paris`, locale `fr_FR.UTF-8`.
- Nix : flakes activés ; `nix.settings.max-jobs = 1`, `cores = 2`.
- Garde-fou mémoire du nix-daemon (cgroup) : `MemoryHigh = "3G"`, `MemoryMax = "4G"`, `MemorySwapMax = "4G"`, `OOMPolicy = "continue"`.
- Swap : 4 Gio dans `/var/lib/swapfile` (absorbé les builds lourds ; `mkswap` compare la taille à chaque boot, garder 4096 Mio).
- OpenSSH : `openFirewall = false`, mot de passe et clavier-interactif désactivés, `PermitRootLogin = "no"`, `AllowUsers = [ "admin" ]`.
  - Port 22 autorisé uniquement sur les interfaces `ens18` (LAN, adresse DHCP donc sans sous-réseau fixe) et `tailscale0`.
- Utilisateur `admin` : normal, groupe `wheel`, `homeMode = "750"` (le groupe `users` peut lire le code de `~/nixlab` ; `secrets/` reste en 700).
- Sudo : `NOPASSWD` limité à `/run/current-system/sw/bin/nixos-rebuild`.
- Générations et GC :
  - `nixlab-prune-generations` (service oneshot + path unit sur `/run/current-system`) garde les 5 dernières générations système (`nix-env --delete-generations +5`) puis lance `nix-collect-garbage`.
  - `nix.gc` hebdomadaire avec `--delete-older-than 14d` purge aussi les anciens chemins du store.
- `stateVersion = "26.11"`, `flake.lock` épingle nixpkgs.
- Git installé (`programs.git.enable = true`).

## `constants.nix`

Source de vérité unique (`rec`). Importer via `./constants.nix` (racine) ou `../constants.nix` (addins) ; ne jamais dupliquer une valeur.

Valeurs disponibles :

- `hostname`, `baseDomain`, `vaultDomain`, `cockpitDomain`, `clawDomain`
- `vaultwardenPort`, `openclawPort`
- `vaultwardenBackupDir`
- `repoDir`, `secretsDir`
- `caddyEnvFile`, `resticRcloneConfigFile`, `resticPasswordFile`, `tailscaleAuthKeyFile`, `telegramEnvFile`, `zohoEnvFile`
- `kdriveDriveId`, `kdriveSyncTokenFile`

## `secrets/`

Ignoré par Git sauf les gabarits `*.example` (voir `.gitignore`). Règles :

- Jamais de secret dans Git ni dans le store Nix.
- Passer le chemin en chaîne (ex. `environmentFile`, `authKeyFile`), lu au runtime.
- Créer le gabarit `.example` correspondant et ajouter la constante dans `constants.nix`.

| Gabarit | Fichier réel | Variables / contenu |
| --- | --- | --- |
| `caddy/caddy.env.example` | `caddy/caddy.env` | `INFOMANIAK_API_TOKEN` |
| `restic/password.example` | `restic/password` | Phrase de passe Restic |
| `restic/rclone.conf.example` | `restic/rclone.conf` | Remotes `lan-storage` / `kdrive-storage` + alias `lan` / `kdrive` (mots de passe générés par `rclone obscure -`) |
| `kdrive-sync/token.json.example` | `kdrive-sync/token.json` | Jeton OAuth kDrive |
| `tailscale/tailscale.authkey.example` | `tailscale/tailscale.authkey` | Clé d'auth Tailscale (`tskey-auth-...`) |
| `telegram/agent.env.example` | `telegram/agent.env` | `TELEGRAM_BOT_TOKEN`, `TELEGRAM_ALLOWED_USER_ID`, `OPENCODE_API_KEY` |
| `zoho/zoho.env.example` | `zoho/zoho.env` | `ZOHO_CLIENT_ID`, `ZOHO_CLIENT_SECRET`, `ZOHO_REFRESH_TOKEN`, `ZOHO_DC`, `ZOHO_FROM` (`ZOHO_ACCOUNT_ID` optionnel) |

Notes :

- `OPENCLAW_GATEWAY_TOKEN` n'est plus utilisé avec `trusted-proxy`.
- `secrets/zoho/zoho.env` est copié vers `/var/lib/openclaw/secrets/zoho.env` au démarrage du service pour le serveur MCP du plugin publié `Qentah/oc_zoho_mail`.
- Aucun `telegram.ini` n'est consommé par les addins.
- Prérequis de déploiement : copier chaque `secrets/*/*.example` vers son fichier réel.

## `scripts/`

- `scripts/rebuild.sh` : à lancer sur la VM (`bash ~/nixlab/scripts/rebuild.sh`) ; copie le dépôt sans `secrets/` ni `.git` dans un dossier temporaire puis lance `sudo nixos-rebuild switch --flake "$build#nixlab"`. Le `#nixlab` est codé en dur : à aligner si `hostname` change.
- `scripts/win11-vm.sh` : prépare le kit (`autounattend.xml` + `autounattend.iso`, `virtio-win.iso` téléchargé si absent, `.winpass` généré ou réutilisé) puis crée la VM Windows 11 IoT Enterprise LTSC 2024 (OVMF non-xen, TPM 2.0, disque SATA, réseau `default`/`e1000e`). Nécessite l'ISO fr-fr Windows 11 Enterprise LTSC 2024 ; compte et clé réglables via les variables `WIN11_*` (voir `--help`). Gabarit XML : `scripts/win11-autounattend.xml`. Détails : [cockpit-machines.md](cockpit-machines.md#windows-11).
- Les scripts Windows ne sont plus utilisés pour déployer : le dépôt est modifié et buildé sur la VM.

## `plugins/`

Plugins OpenClaw locaux. Structure d'un plugin : `plugins/<nom>/` avec `index.mjs`, `package.json`, `openclaw.plugin.json` ; monté dans le store via `../plugins/<nom>` dans `addins/openclaw.nix` et activé via `plugins.entries."<nom>".enabled = true`.

- `workshop-notice-mute` : hook `message_sending` qui annule les notifications Telegram « 💾 Learned: … » sans désactiver l'apprentissage autonome (ne pas désactiver les revues de compétences en arrière-plan). Voir [openclaw.md](openclaw.md#plugins).

## Fichiers hors dépôt

- `hardware-configuration.nix` : sur la VM (`/etc/nixos`), hors dépôt.
- `.dsh/` : ignoré par Git.
- Configuration SSH personnelle Windows : `~/.ssh` (hors dépôt) ; côté VM, `/home/admin/.ssh` contient la clé de déploiement GitHub et sa configuration (hors dépôt).
