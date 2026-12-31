# Architecture

Retour : [../AGENTS.md](../AGENTS.md) · Index : [README.md](README.md)

## Vue d'ensemble

- Flake NixOS 26.11 (`x86_64-linux`) pour la VM `nixlab` (hostname dans `constants.nix`), joignable via l'alias SSH `nixlab-lite`.
- Environnement de dev : la VM elle-même (VS Code Remote Tunnels, dépôt `~/nixlab`) ; Windows 11 reste un client SSH/VS Code.
- Branche de travail : `nixlab_lite`. `main` est la version stable, publiée uniquement à la demande (`remote.env` → `https://github.com/Qentah/nixlab.git`).
- Pas de Nix sous Windows : les builds et validations se font toujours sur la VM.

## Schéma d'ensemble

Le système se lit en cinq sous-schémas indépendants : construction du flake, réseau et accès, services exposés, sauvegardes/alertes, puis secrets.

### 1. Construction du flake et déploiement

```mermaid
flowchart LR
  subgraph inputs["Entrées du flake"]
    NP["nixpkgs<br/>nixos-26.11"]
    HW["hardware-configuration.nix<br/>(hors dépôt)"]
    CONST["constants.nix"]
  end

  MODS["flake.nix<br/>modules = configuration.nix<br/>+ addins/*.nix"]

  subgraph repo["~/nixlab (branche nixlab_lite)"]
    SRC["sources + addins"]
    REBUILD["scripts/rebuild.sh<br/>copie sans secrets/ ni .git"]
  end

  NIX["nix-daemon<br/>max-jobs=1 · MemoryMax=4G"]
  SYS["nouvelle génération<br/>systemd-boot / EFI"]
  GC["GC : 5 dernières générations<br/>+ purge store > 14j"]

  NP --> MODS
  HW --> MODS
  CONST --> MODS
  SRC --> MODS
  MODS --> REBUILD
  REBUILD -->|"nixos-rebuild switch --flake #nixlab"| NIX
  NIX --> SYS
  NIX --> GC
  SRC -->|"git push (demande explicite)"| GH["GitHub Qentah/nixlab"]
```

### 2. Réseau et accès

```mermaid
flowchart LR
  subgraph clients["Clients"]
    W11["Windows 11"]
  end

  subgraph net["Exposition réseau"]
    ENS18["ens18<br/>LAN · DHCP · port 22"]
    TSIF["tailscale0<br/>port 22"]
    TUN["vscode-tunnel<br/>Remote Tunnels"]
    CADDY["Caddy<br/>HTTPS auto"]
  end

  subgraph ext["Externes"]
    TS["Tailscale tailnet"]
    INF["Infomaniak DNS"]
    GH["GitHub"]
  end

  W11 -->|"SSH"| ENS18
  W11 -->|"SSH tailnet"| TSIF
  W11 -->|"VS Code"| TUN
  TUN --> GH
  TSIF --- TS
  CADDY -.->|"ACME DNS-01"| INF
  CADDY -->|"reverse_proxy"| SVC["Vaultwarden · Cockpit · OpenClaw"]
```

### 3. Services exposés

```mermaid
flowchart LR
  CADDY["Caddy<br/>vhosts HTTPS"]

  subgraph lan["Services"]
    VW["Vaultwarden<br/>127.0.0.1:vaultwardenPort"]
    CK["Cockpit<br/>KVM/libvirt"]
    OC["OpenClaw<br/>127.0.0.1:openclawPort"]
  end

  subgraph inv["Invités et extensions"]
    WIN["VM Windows 11<br/>OVMF · TPM 2.0"]
    PLUG["plugins/<br/>workshop-notice-mute<br/>MCP Zoho (oc_zoho_mail)"]
  end

  TG["Telegram"]
  ZO["Zoho Mail"]

  CADDY --> VW
  CADDY --> CK
  CADDY --> OC
  CK --> WIN
  OC --> PLUG
  OC -.->|"bot"| TG
  PLUG -.->|"MCP"| ZO
```

### 4. Sauvegardes et alertes

```mermaid
flowchart LR
  VW["Vaultwarden<br/>vaultwardenBackupDir"]

  subgraph bk["restic.nix (flock, cibles)"]
    RLAN["cible lan<br/>hourly · keep-within 7d"]
    RKD["cible kdrive<br/>daily · keep-last 5"]
  end

  KS["kdrive-sync<br/>miroir kDrive → SMB"]
  NF["notify.nix<br/>telegram-failure@ · rappel mensuel"]

  LAN["Stockage SMB LAN"]
  KD["kDrive"]
  TG["Telegram"]
  ZO["Zoho Mail"]

  VW --> RLAN
  VW --> RKD
  RLAN -->|"rclone lan"| LAN
  RKD -->|"rclone kdrive-native"| KD
  KD -->|"lecture"| KS
  KS -->|"écriture"| LAN
  RLAN -.->|"OnFailure"| NF
  RKD -.->|"OnFailure"| NF
  KS -.->|"OnFailure"| NF
  NF -->|"alerte"| TG
  NF -.->|"repli"| ZO
```

### 5. Secrets (lus au runtime)

```mermaid
flowchart LR
  subgraph sec["secrets/ (hors Git, hors store)"]
    S1["caddy/caddy.env"]
    S2["restic/password<br/>restic/rclone.conf<br/>(remotes LAN)"]
    S3["kdrive-sync/token.json"]
    S4["tailscale/tailscale.authkey"]
    S5["telegram/agent.env"]
    S6["zoho/zoho.env"]
  end

  S1 --> A1["caddy"]
  S2 --> A2["restic"]
  S3 --> A3["kdrive-sync<br/>restic (cible kdrive)"]
  S4 --> A4["tailscale"]
  S5 --> A5["openclaw · notify"]
  S6 --> A5
```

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
- Générations et GC (rôles séparés) :
  - `nixlab-prune-generations` (service oneshot + path unit sur `/run/current-system`) supprime les générations système au-delà des 5 dernières (`nix-env --delete-generations +5`) ; il ne lance plus `nix-collect-garbage`.
  - `nix.gc` hebdomadaire avec `--delete-older-than 14d` est le seul mécanisme de collecte du store.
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
- `kdriveDriveId`, `kdriveSyncTokenFile`, `kdriveRcloneConfigFile` (fichier d'état rclone partagé hors dépôt : `/var/lib/kdrive-sync/rclone.conf`, remote `[kdrive-native]` généré au runtime), `kdriveStateLockFile` (verrou `/run/kdrive-sync-state.lock` de sa création concurrente)
- `cockpitNetworkGateway`, `cockpitNetworkDhcpRangeStart`, `cockpitNetworkDhcpRangeEnd` (réseau libvirt `default` `192.168.100.0/24` partagé par Cockpit et les VM)
- `win11VmName`, `win11RdpHost`, `win11Mac` (VM Windows 11 et éventuelle réservation DHCP dans ce réseau)

## `secrets/`

Ignoré par Git sauf les gabarits `*.example` (voir `.gitignore`). Règles :

- Jamais de secret dans Git ni dans le store Nix.
- Passer le chemin en chaîne (ex. `environmentFile`, `authKeyFile`), lu au runtime.
- Créer le gabarit `.example` correspondant et ajouter la constante dans `constants.nix`.

| Gabarit | Fichier réel | Variables / contenu |
| --- | --- | --- |
| `caddy/caddy.env.example` | `caddy/caddy.env` | `INFOMANIAK_API_TOKEN` |
| `restic/password.example` | `restic/password` | Phrase de passe Restic |
| `restic/rclone.conf.example` | `restic/rclone.conf` | Remotes LAN : `lan-storage` + alias `lan` (mots de passe générés par `rclone obscure -`) ; `[kdrive-native]` est ajouté au runtime dans le fichier d'état `/var/lib/kdrive-sync/rclone.conf` par les `preStart` depuis `kdrive-sync/token.json` |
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
