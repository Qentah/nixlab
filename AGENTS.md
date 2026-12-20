# AGENTS.md — NixLab : architecture, invariants et règles de travail

> **Référence des agents et de l'architecture.** [README.md](README.md) résume l'installation,
> [RUNBOOK.md](RUNBOOK.md) l'exploitation et le PRA. Toute évolution met à jour la documentation
> concernée dans le même commit. Les configurations Nix sont la source de vérité du système ;
> `modules/common.nix` (`nixlab.*`) celle des constantes. Français, **LF partout**.

## 1. Fiche rapide

| Sujet | Valeur |
| --- | --- |
| Projet | Homelab **NixOS + Incus** : Caddy, Vaultwarden (`vault-01`), assistant IA Telegram (`assistant-01`) |
| Hôte / matériel | `homelab-01`, NixOS headless, nixpkgs `nixos-26.11` (`flake.lock`) ; `hardware-configuration.nix` dans `/etc/nixos/` (import absolu), jamais commité |
| Domaines / TLS | `nixlab.qenta.fr` : `vault.` 443, `incus.` 8443 ; ACME DNS-01 Infomaniak, CA interne Caddy (IP) ; backend Incus épinglé sur `/var/lib/incus/server.crt` |
| Réseau | Incus : `incusbr0`, `10.20.10.0/24`, passerelle `.1`, `vault-01` `.20`. Hôte : DHCP intégral ; seule l'IP LAN **IPv4** `NIXLAB_SSH_HOST` est connue (`hostLanIp`, assertion ; Caddy l'utilise sans condition) |
| SSH / admin | `admin` seul compte SSH, clés uniquement, root refusé ; mot de passe hôte pour `sudo`/console Proxmox/ttyS0 ; conteneurs : `sudo NOPASSWD` limité à `admin`, `%wheel` avec mot de passe |
| Instances | `vault-01` (Vaultwarden `:8222`, volume `nixlab-vaultwarden`) ; `assistant-01` (DSH/Beam + Telegram, archive ro, aucun port publié) |
| Stockage / image | Pool Btrfs `nixlab-btrfs` (64 GiB), racine 48 GiB, volume `nixlab-vaultwarden` → `/var/lib/vaultwarden` ; image `nixlab-nixos` (`system.build.tarball`) |
| Vaultwarden | Inscriptions **fermées par défaut** (`SIGNUPS_ALLOWED = false`) ; comptes par invitation admin ou bootstrap temporaire ; `:8222` via la passerelle du bridge (nftables) |
| Tailscale (optionnel) | Client simple sans subnet router ni exit node, nom `nixlab`, **`--ssh` conservé** ; clé `/etc/nixlab/tailscale.authkey` (0600) hors dépôt ; IPv4 `100.64.2.254` souhaitée non imposable. **ACL obligatoire : `ssh` → `users: ["admin"]`.** |
| Sauvegardes | Snapshot froid horaire (168 max / 7 j, timeout 5 min) ; export full quotidien 02:15 `age` (timeout 45 min, après snapshot) via `/etc/nixlab/backup.conf` ; `nixlab-vault-backup` (`check-remote` sans téléchargement) |
| Santé | `nixlab-health` 15 min (`*:3/15`), `--deep` dimanche 03:37, watchdog 5 min (`*:2/5`) ; verrou `flock` ; `health-state.env` ; codes 0/1/2 ; pas de cascade |
| Journal / assistant | `/var/lib/nixlab-events` (`EVENTS_DIR`) : `nixlab-event` publie dans `inbox/`, `nixlab-event-relay` archive seul (sans réseau ni secret), `assistant-01` **unique notificateur** Telegram (alertes, cooldown source+gravité, backoff) |
| Déploiement | `./scripts/deploy.sh <étape>` : `host image instances secrets configs tailscale verify all` ; `all` = installation complète |
| Nettoyage | `./scripts/cleanup.sh [--dry-run]` : temporaires, images Incus sans alias/non utilisées, générations NixOS hors courant + précédent (hôte, `vault-01`, `assistant-01`), GC et cache npm de `assistant-01` |
| Poste de dev | Windows + PowerShell 7 ; **Nix indisponible localement** ; aucune commande Nix ni déploiement depuis le poste ; validation sur l'hôte |
| Langue | Français ; **LF** partout, anciens et nouveaux fichiers |

## 2. Règles de travail des agents

- **Périmètre et sobriété** : lire avant d'éditer, rester dans sa tâche, commits atomiques, aucune dépendance
  ni abstraction inutile.
- **Pas de déploiement** (`deploy.sh`, `nixos-rebuild`, `incus`, `systemctl` de production) sans demande explicite ; ne jamais pousser
  depuis l'hôte (aucun credential GitHub) ; push depuis le poste.
- **LF partout** : `.gitattributes` impose `* text=auto eol=lf` ; normaliser les `\r` (`sed 's/\r$//'`, `tmp`+`mv` atomique) : clés SSH,
  `connections.conf`, `caddy.env`, `backup.conf`, `telegram.env`, `opencode-go.key`. `setup.ps1` normalise `~/.nixlab-setup` en LF ;
  `lab.env` lit `connections.conf` en LF ; `bootstrap-host.sh` normalise les clés.
- **Secrets** : jamais dans Git, le store Nix ou les journaux ; jamais affichés ; contrôler présence, permissions (0600/0640) et structure.
  `.gitignore` et le hook refusent **tout** `secrets/**` et `.ssh/**` sauf les gabarits `*.example` (`.ssh/connections.conf.example`,
  `secrets/{caddy.env,backup.conf,tailscale.authkey,telegram.env,opencode-go.key}.example`).
- **Hook local** : `git config core.hooksPath .githooks` ; `.githooks/pre-commit` vérifie `scripts/check-connections.sh`, refuse secrets/paramètres locaux
  indexés, CR et `git diff --check`, valide `secrets/backup.conf.example` et la syntaxe Bash/PowerShell/Nix indexée (Nix si disponible).
- **`hardware-configuration.nix` hors dépôt** : généré dans `/etc/nixos/` (`nixos-generate-config`, ou `bootstrap-host.sh`/`deploy.sh host` s'il manque),
  importé par chemin absolu depuis `hosts/homelab-01/configuration.nix` ; ne jamais le copier ni le committer (UUID machine).
- **Accès SSH** : `ssh -o BatchMode=yes admin@<ip> '...'` ; clé dédiée (`NIXLAB_SSH_IDENTITY_FILE`, défaut `$HOME/.ssh/nixlab_ed25519`). Sur l'hôte :
  `GIT_EDITOR=true git pull --no-rebase`. Scripts avec `sudo` interne : primer `echo <pass> | sudo -S -p "" -v`, puis `ssh -tt`.
- **Scripts d'exploitation** : wrapper `incus()` de `scripts/lib.sh` (préfixe `sudo`), jamais `incus` nu ; pas de Nix ni Linux de déploiement depuis
  Windows ; validation locale : `bash -n`, relecture statique, parseur PowerShell, tests hermétiques.

## 3. Architecture et composition Nix

```text
Poste opérateur (Windows, PowerShell 7)
  └─ SSH clés ──> homelab-01 (NixOS headless, DHCP réservé)
       ├─ Caddy 443/8443 ──> Vaultwarden via incusbr0 / UI Incus via loopback
       ├─ incusd 127.0.0.1:8443 + pool Btrfs nixlab-btrfs (64 GiB)
       └─ incusbr0 10.20.10.0/24 (NAT)
            ├─ vault-01 : Vaultwarden :8222 + volume nixlab-vaultwarden
            ├─ assistant-01 : DSH/Beam Contributor + Telegram (aucun port publié)
            └─ /var/lib/nixlab-events : faits et archive montés en lecture seule
```

- **Incus/LXC** : conteneurs NixOS, pas de VM, Docker ni Kubernetes. Aucun module agent Incus côté conteneur
  (`virtualisation.incus.agent` boucle en LXC) ; `incusd` pilote `incus exec`, transferts et IP.
- **Caddy** est l'unique point d'entrée HTTP/HTTPS ; `vaultwarden` n'écoute que sur `:8222` dans `vault-01`. `incusd` n'écoute que sur
  `127.0.0.1:8443` ; Caddy expose `incus.<domaine>:8443` uniquement pour `@admin` (`remote_ip private_ranges 100.64.0.0/10`), `@bridge` (`10.20.10.0/24`) → `403` **avant** `@admin`, repli `403`.
  Caddy lie `hostLanIp` sans condition (`bind`, redirection HTTP→HTTPS et site `tls internal` par IP) ; l'assertion IPv4 non vide est dans `modules/common.nix`.
- **Réseau / TLS** : hôte en DHCP intégral ; seul le réseau interne Incus est déclaré (`nixlab.network.*`) ; `checkReversePath = true` (strict).
  `incusbr0` non fiable : ports globaux `22/80/443/8443` + ICMP echo, DNS 53 (TCP/UDP) et DHCP 67 (UDP) limités au bridge, NAT
  sortant. ACME DNS-01 Infomaniak (`/etc/nixlab/caddy.env`) validé sans `-k` ; IP en `tls internal` (CA locale Caddy, `root.crt` 0600, jamais `root.key`)
  non contrôlée par `verify` ; backend Incus épinglé sur `/var/lib/incus/server.crt` (`reload caddy` après régénération).
- **Assistant** : `assistant-01` exécute `nixlab-assistant.service` (`scripts/assistant.sh`) : long polling Telegram, DSH `0.3.0-rc.4` headless
  (session persistante, `beam-contributor` OpenCode Go, thinking désactivé, Node officiel 24.22.3 patché), notifications d'événements.
  L'IA lit son conteneur (archive ro, état, documentation) sans accès à l'hôte, Incus, Vaultwarden ni aux autres secrets ; `pinchtab.service`
  expose `127.0.0.1:9867` non publié. Messages et événements partent vers un modèle externe : jamais de secret.
- **Composition** : `flake.nix` définit `homelab-01` (hôte, toplevel), `nixlab-base` (image, tarball), `vault-01` (toplevel,
  module Vaultwarden natif nixpkgs sans double injection) et `assistant-01` (toplevel) ; `flake.lock` est suivi.
- **Constantes** : `modules/common.nix` définit tout `nixlab.*` (domaine, réseau, instances, ports, rétentions, cadences, seuils disque/TLS,
  événements, cooldown). `flake.nix` expose `nixlab` ; `scripts/facts.nix` ne lit que `flake.nixlab` (ni config hôte ni
  `hardware-configuration.nix`) et émet des affectations shell simples `NAME=valeur` ; `scripts/lab.env` les charge. L'environnement **ne surcharge
  plus** les constantes du flake : seuls les `NIXLAB_*_FILE` de test et les paramètres SSH de `.ssh/connections.conf` restent surchargeables.
  `NIXLAB_SSH_HOST` (`hostLanIp`, IPv4 requis par assertion) vient de l'environnement à l'évaluation (`--impure`).
- **Exécution** : scripts du dépôt : `nix eval` requis (échec bruyant, aucun défaut codé en dur).
  Les paquets `nixlab-vault-backup`, `nixlab-health`, `nixlab-event`, `nixlab-event-relay` et `nixlab-schedule-watchdog` reçoivent `cfg.*` au build ; aucun seuil recopié.
- **Scripts clés** : `lib.sh` (helpers, wrapper `incus`), `deploy.sh`, `backup.sh`, `health.sh`, `event.sh`, `event-relay.sh`, `assistant.sh`, `watchdog.sh`, `cleanup.sh`, `bootstrap-host.sh`, `build-image.sh`, `setup.ps1`, `bootstrap-windows.ps1`.

## 4. Invariants non négociables

### Sécurité, réseau et secrets

- **Vaultwarden fermé aux inscriptions par défaut** : `SIGNUPS_ALLOWED = false`. Comptes par invitation dans l'UI admin, ou bootstrap
  initial : activer temporairement `true`, redéployer `configs`, créer les comptes, remettre `false` et redéployer `configs` ([RUNBOOK](RUNBOOK.md) §2.1).
- **`8222` n'est jamais exposé** : nftables dans `vault-01` n'accepte 22 et 8222 que depuis `nixlab.network.gateway` via `extraInputRules` ; ne pas les
  mettre dans `allowedTCPPorts` (acceptés pour tout le bridge). `verify` teste le négatif `HOST_LAN_IP:8222`. Le module OpenSSH ajoute 22 par
  défaut → `services.openssh.openFirewall = false`, `allowedTCPPorts = []`.
- **UI/API Incus** : `incusd` sur loopback uniquement ; `@admin` autorise RFC 1918, loopback, ULA et `100.64.0.0/10` (Tailscale),
  `@bridge` → `403` avant `@admin` ; `remote_ip` lit l'IP source réelle (pas `X-Forwarded-For`). Backend épinglé (`tls_trust_pool` + `tls_server_name`), jamais `tls_insecure_skip_verify` ;
  `8443` reste ouvert côté hôte car Caddy y écoute.
- **SSH** : clés uniquement, sans root (`PermitRootLogin=no` via `lib.mkDefault` ; hôte : `PasswordAuthentication` et `KbdInteractiveAuthentication` à `false`, `PermitEmptyPasswords=false`, `AllowUsers=[admin]`, `LoginGraceTime=30`) ; conteneurs :
  plus de clés ni de root SSH, `admin` + `sudo NOPASSWD` limité à `admin` ou `incus exec`, `nix copy` via `admin` (`NIX_SSHOPTS` fournit clé et port).
- **Tailscale** : client simple (`useRoutingFeatures = "none"`, `--accept-dns=false`, `checkReversePath = true`, sans subnet router, exit node ni UDP 41641) ; clé `tskey-auth-…` hors
  Git/store (`/etc/nixlab/tailscale.authkey`, 0600), lue au runtime ; `tailscaled-autoconnect` et `tailscaled-set` conditionnées par `ConditionPathExists` ; `--hostname=nixlab` et **`--ssh`** dans `extraUpFlags`/`extraSetFlags` ;
  IPv4 souhaitée `100.64.2.254` non imposable (console Tailscale / IP pool, avertissement seulement). **ACL obligatoire** : restreindre `ssh` à `users: ["admin"]` (défaut : `root` et non-root en check mode) :
  ```json
  "ssh": [{ "action": "check", "src": ["<compte-tailnet>"],
            "dst": ["autogroup:self"], "users": ["admin"] }]
  ```
  Ne jamais retirer `--ssh` ; `sudo tailscale logout` puis `deploy.sh tailscale` pour réenregistrer.

- **Secrets** : `ADMIN_TOKEN` généré dans `~/.config/nixlab/vaultwarden.env` (0600) puis poussé dans `vault-01` ; sources `~/.config/nixlab/{caddy.env,backup.conf,telegram.env,opencode-go.key}` installées par `deploy.sh host` (0600/0640,
  `pass` rclone obscurci). `setup.ps1` exige `caddy.env`, `telegram.env` et `opencode-go.key` (optionnels `backup.conf`, `tailscale.authkey`) et transfère `opencode-go.key` vers `~/.config/nixlab/` ; `deploy.sh secrets` et `all` préflightent Telegram + OpenCode Go avant toute mutation ; `opencode-go.key` (une ligne non vide) → `assistant.env` (0600) avec le bot Telegram. Jamais dans journaux, messages ou événements.
- **Secrets de l'assistant** : variables non exportées ; retirer les variables d'environnement sensibles
  avant `npm` et DSH ; seule `OPENCODE_GO_API_KEY` est passée explicitement au processus DSH enfant, jamais `TELEGRAM_BOT_TOKEN` ; `curl` lit sa
  config via descripteur/process substitution (pas de fichier temporaire lisible par DSH). Le sandbox DSH
  `danger-full-access` n'isole pas : le service reste confiné par systemd (`ProtectSystem=strict`, écriture limitée à `/var/lib/nixlab-assistant`).

### Sauvegardes, santé et reprise

- **Snapshot froid** : `nixlab-vault-snapshot.timer` horaire, timeout 5 min ; arrêt `vaultwarden`, `sync`, snapshot Btrfs COW `nixlab-hourly-<UTC>`, redémarrage par
  trap (SIGTERM/timeout inclus), vérification d'activité. Seuls les snapshots préfixés **horodatés** (`SNAPSHOT_PREFIX-AAAAMMJJTHHMMSSZ`)
  comptent pour le dernier snapshot et la rétention `localKeep` (168 / 7 j) ; un snapshot manuel non horodaté est
  préservé et ignoré de l'export.
- **Export full** : `nixlab-vault-export.timer` quotidien 02:15 (heure locale), timeout 45 min, **ordonné après le snapshot** (`after`/`wants` sur `nixlab-vault-snapshot.service`) ;
  refuse un snapshot > `maxSnapshotAgeSeconds` (2 h) ; `zstd` + `age` vers `/etc/nixlab/age-recipient.pub` (clé publique SSH opérateur ou `age1…`). `/etc/nixlab/backup.conf` (0640
  root:wheel, INI hors dépôt) : blocs `[nom]` non commentés = rclone + `path` + `day` facultatif (1 par défaut) ;
  classiques = archive datée + `.part`/renommage + purge `day` ; kDrive (`type = kdrive` ou URL WebDAV `*.connect.kdrive.infomaniak.com`) = stable `nixlab-vaultwarden-full-latest.tar.zst.age`
  par `copyto` direct, versionné serveur, jamais purgé, `day` ignoré ; retirer le `.sha256` stable avant l'archive, le
  renvoyer après (échec ⇒ `check-remote`/`restore-archive` échouent). Derniers succès : `/var/lib/nixlab/backup-state.env` (atomique, non secret).
- **Restauration** : `drill` non destructif (SQLite `PRAGMA integrity_check`, clés RSA) ; `restore <snapshot>` explicite et destructif (arrête `vault-01`,
  restaure, redémarre, vérifie HTTP ; échec ⇒ instance laissée arrêtée) ; `restore-archive <cible|fichier> [clé] [dossier]` vérifie SHA-256, déchiffre
  `age`, `zstd`, SQLite et dépose `volume.tar` (0600) avec un dossier. Clé privée jamais stockée en permanence sur l'hôte
  ; `check-remote` sans téléchargement ne remplace pas un drill avec clé. **Aucun rollback automatique.**
- **PRA** : escrow obligatoire hors hôte de la clé privée SSH (ou clé `age` dédiée) et de l'`ADMIN_TOKEN`. Séquence
  exacte de réinjection ([RUNBOOK](RUNBOOK.md) §6.4) : `deploy.sh all` (volume vide) → arrêter `vault-01` → retirer le device
  `data` → supprimer le volume vide → `incus storage volume import "$POOL" volume.tar "$VOLUME_NAME"` → rattacher `data` → démarrer → vérifier → remettre l'`ADMIN_TOKEN` escrowé.
- **Santé** : `scripts/health.sh` définit les sondes partagées `deploy.sh verify` / `nixlab-health` (aucun seuil recopié). Léger (`nixlab-health.timer`, `*:3/15`, sans
  rattrapage) : services (dont `assistant-01`/`nixlab-assistant.service` et relais), exposition Incus (loopback + `403` bridge), Vaultwarden
  local/public et `/alive`, UI Incus via Caddy, `301` + destination, négatif `8222`, TLS public + expiration (`tlsWarnDays`),
  capacité `/` et pool (`diskWarnPercent`/ `diskCriticalPercent`), tâches planifiées/watchdog, sauvegardes. Deep (`nixlab-health-deep.timer`, dimanche 03:37,
  `Persistent`) : léger + drill SQLite + `check-remote`. Verrou unique `/var/lib/nixlab/health.lock` : léger ignoré code 0 s'il est tenu ; `--deep` attend
  60 s (`NIXLAB_HEALTH_DEEP_LOCK_WAIT`) puis échoue ; `verify` attend `NIXLAB_HEALTH_VERIFY_LOCK_WAIT` (30 s) puis échoue. `verify` attend en outre
  `nixlab-assistant.service` prêt (actif + marqueur `state/ready` au PID courant, écrit après l'installation DSH/initialisation ; 420 s max) avant les sondes, puis contrôle `${EVENTS_DIR}/archive` lisible et device `events` `readonly=true`.
  Codes 0/1/2 ; un deep code 2 n'est **pas** un échec en cascade pour le léger (pas de test `is-failed` des unités de sauvegarde/deep dans les tâches
  planifiées). Grâce d'absence (`MISSING_*_SINCE`, `LAST_DEEP_OK_EPOCH` dans `/var/lib/nixlab/health-state.env`, 0644) : informative puis bloquante ; un succès efface
  le marqueur. Watchdog (`*:2/5`) : 4 minuteries ; échec → `unit.failed`, succès → `watchdog.ok`. Limite : aucune alerte locale
  si l'hôte ou santé+watchdog sont arrêtés ensemble.
- **Événements** : `/var/lib/nixlab-events` (`EVENTS_DIR`, `nixlab.events.dir`, 2775 root:nixlab-events) : `inbox/` (faits JSON immuables, écriture atomique), `archive/AAAA/MM/`
  (`archiveDays`, 30 j), `dead-letter/` (invalides) ; faits 0644 lisibles par l'UID décalé. Le relais `nixlab-event-relay` archive `inbox/` → `archive/`
  toutes les 2 s, sans réseau ni secret ni notification ; `UMask=0002` et chmod `2775` sur les nouveaux dossiers. Les hooks `OnFailure=` de
  `hosts/homelab-01/events.nix` couvrent les services `nixlab-health`, `nixlab-health-deep`, `nixlab-vault-snapshot`, `nixlab-vault-export`,
  `nixlab-schedule-watchdog` et leurs cinq minuteries : `nixlab-event-trap@%n.service` publie `unit.failed` (causes, statut, unité, déclencheur) ;
  succès : `health.ok`, `deep.ok`, `watchdog.ok` (silencieux) ; `nixlab-event publish` pour une publication explicite.
- **Notifications** : l'assistant est **l'unique notificateur** Telegram. Il lit l'archive ro et ne notifie que `*.failed`, `*.warning`, `*.warn`,
  `*.error`, `*.critical`, `*.alerte` ; les `*.ok` restent contexte silencieux. Cooldown (`nixlab.notify.cooldownSeconds`, 6 h) indexé par source
  **et** gravité/statut (un code 2 ne masque pas un code 1). Échec réseau/5xx/429 : **jamais d'abandon**, backoff simple 1 min, 5 min, 15 min puis
  1 h, curseur sur le premier fait en échec ; messages utilisateur traités en priorité (`_process_updates` avant événements) ; cooldown enregistré
  après envoi réussi. Limites : assistant ou hôte arrêté = aucune alerte Telegram ; le relais archive seulement.
- **Permissions d'archive** : dossiers `2775`, faits `0644` ; le relais crée l'archive sous `UMask=0002` et chmod `2775` ; migrer les anciens
  dossiers `2770` via `deploy.sh instances` (idempotent) ou `sudo find /var/lib/nixlab-events ...` (RUNBOOK §2.4). `verify` contrôle `${EVENTS_DIR}/archive`
  lisible et le device `events` en `readonly=true`.
- **Rollback et état** : pas de rollback automatique ; `cleanup.sh` garde courante + précédente (hôte GRUB, `vault-01`, `assistant-01`) et ne purge que
  temporaires, images Incus sans alias/non utilisées, générations anciennes, caches et GC ; jamais secrets, volumes, snapshots, instances ni
  `hardware-configuration.nix`. Rollback hôte : `sudo nixos-rebuild switch --rollback` ; conteneurs : `nix-env --rollback` + `switch-to-configuration` (RUNBOOK §5).
- **Rebuild optimisé** : cibler l'étape la plus étroite (`configs` applicatif, `host` hôte, `image` + `configs` pour `container-base.nix`), réutiliser
  cache Nix, SHA-256 image, volume et secrets ; écritures critiques par temporaire + `mv`. `deploy.sh all` réservé à une installation complète.
- **Fins de ligne et encodage** : LF partout, aucun CR commité ; `bootstrap-windows.ps1` préserve `~/.ssh/config` en UTF-8 sans BOM avec sauvegarde (pas de
  réécriture ASCII) ; `authorized_keys` ajoute le saut de ligne manquant sans doublon (`grep -Fxq`) ; chemins avec espaces quotés côté PowerShell (`dirname`).

## 5. Opérations

| Étape `deploy.sh` | Effet cible |
| --- | --- |
| `host` | Génère `hardware-configuration.nix` s'il manque (échec s'il reste absent), `nixos-rebuild` ; installe depuis `~/.config/nixlab/` : `caddy.env` (0600), `backup.conf` (0640, `pass` obscurci), `age-recipient.pub` (0644), `opencode-go.key` (0600), `tailscale.authkey` (0600), `telegram.env` (0600) ; démarre Tailscale si clé (`Running`, 120 s max, alerte si IPv4 ≠ `100.64.2.254`). |
| `image` | Build du tarball `nixlab-base`, comparaison SHA-256 avec l'image Incus, extraction `rootfs/` et import si changée (import = euid root/sudo). |
| `instances` | Crée/réutilise `vault-01` + volume `nixlab-vaultwarden` + device `data` (`/var/lib/vaultwarden`) ; `assistant-01` + device `events` ro (`/var/lib/nixlab-events`), limites 1 GiB/1 CPU ; répare permissions d'archive (`2775`/`0644`). |
| `secrets` | Préflight de `telegram.env` et `opencode-go.key` **avant** toute poussée/redémarrage ; génère `ADMIN_TOKEN` dans `~/.config/nixlab/vaultwarden.env` s'il manque ; pousse `vaultwarden.env` dans `vault-01` et construit `assistant.env` (Telegram + OpenCode Go) dans `assistant-01` ; redémarre les services. |
| `configs` | Build `vault-01` et `assistant-01` (`nix build --impure`), `nix copy` via `ssh://admin@ip` (`NIX_SSHOPTS`), `nix-env --profile /nix/var/nix/profiles/system --set`, `switch-to-configuration switch` ; redémarre `nixlab-assistant.service` (modèles/instructions relus). |
| `tailscale` | Installe `/etc/nixlab/tailscale.authkey` depuis `~/.config/nixlab/tailscale.authkey` (une ligne `tskey-auth-…`, 0600, atomique), démarre `tailscaled`, `tailscaled-autoconnect` et `tailscaled-set` **sans rebuild**, attend `Running` (120 s max), applique `--hostname=nixlab --ssh`, alerte si IPv4 ≠ `100.64.2.254`. Échoue sans clé ou unités amont manquantes. |
| `verify` | Verrou `health.lock` (attente 30 s max via `NIXLAB_HEALTH_VERIFY_LOCK_WAIT`), puis attend que `nixlab-assistant.service` soit prêt dans `assistant-01` (actif + `/var/lib/nixlab-assistant/state/ready` = PID du service, écrit après DSH ; max 420 s, couvre le premier `npm install`) et vérifie `${EVENTS_DIR}/archive` lisible + device `events` `readonly=true` avant les sondes partagées : services, Incus (loopback + 403 bridge), `/alive` local/public, UI Incus, TLS public/expiration, 301 + destination, négatif 8222, capacité, tâches planifiées, grâce/fraîcheur, Tailscale si clé ; échoue sur bloquant, pas sur avertissements ; liste snapshots. |
| `all` | `host` → `image` → `instances` → `secrets` → `configs` → `verify` ; préflight des secrets requis avant les mutations ; réservé à l'installation/au déploiement complet. |

- **Étapes** : `deploy.sh` reste le seul orchestrateur de référence ; une étape inconnue renvoie un code non nul,
  `help` renvoie 0. Utiliser l'étape la plus étroite ; ne jamais reconstruire l'inchangé. `build-image.sh` n'a pas besoin
  d'être lancé à part avant `all`.
- **`setup.ps1`** : `-WhatIf` affiche le plan sans exiger les secrets ni muter l'hôte ; le parcours complet exige `secrets/caddy.env`,
  `secrets/telegram.env` et `secrets/opencode-go.key` (validés avant toute mutation distante), `backup.conf` et `tailscale.authkey` optionnels.
  Transfère `opencode-go.key` vers `~/.config/nixlab/`, `connections.conf` et la clé publique opérateur (destinataire age), en LF.
  Sans `backup.conf`, exports en échec puis alerte après la grâce ; pas un second orchestrateur.
- **Commandes courantes** :

```bash
GIT_EDITOR=true git pull --no-rebase
. ./scripts/lab.env
./scripts/deploy.sh configs
./scripts/deploy.sh host
./scripts/deploy.sh verify
sudo nixlab-health
sudo nixlab-health --deep
sudo nixlab-vault-backup list
sudo nixlab-vault-backup drill
./scripts/cleanup.sh -n && ./scripts/cleanup.sh   # après validation du plan
```

- **PRA / restauration**, **Tailscale**, **diagnostic** : [RUNBOOK.md](RUNBOOK.md) §6, §2.3 et §3.

## 6. Validation

- **Poste Windows** : `git diff --check`, `git status --short` ; `bash -n` sur les scripts/tests modifiés (Git Bash/WSL) ; parseur PowerShell si
  un `.ps1` est modifié ; `bash tests/run.sh` pour les 6 tests hermétiques (`jq` et `python3` requis : sauvegardes, cleanup, santé, journal, assistant) ; vérifier liens Markdown et absence de CR. Ne jamais
  prétendre à un déploiement réel réussi sans l'hôte.
- **Hôte (uniquement si un déploiement/une validation y est explicitement demandé)** : `. ./scripts/lab.env` puis `nix flake check --impure`, `nix build --impure .#nixosConfigurations.<cfg>.config.system.build.<artefact>`
  ciblé, `nix eval --raw --impure --file scripts/facts.nix` ; `bash -n scripts/*.sh tests/*.sh` ; `bash tests/run.sh` (6 tests hermétiques) ; `./scripts/deploy.sh verify` ; `sudo nixlab-health [--deep]` ; `systemctl list-timers 'nixlab-*'` ; `./scripts/cleanup.sh -n` avant toute purge.
- **CI** : `.github/workflows/ci.yml` (`ubuntu-latest`) installe `jq`, exécute `bash -n` sur les `.sh`, `git diff --check`, le parseur PowerShell si `pwsh` est présent, puis `bash tests/run.sh`.
  **Aucun Nix ni Incus en CI** ; `tests/run.sh` lance les 6 tests hermétiques (doublures locales). Ne pas ajouter
  de job qui échoue à cause de l'existant.

## 7. Pièges actionnables

- **Nix** : `nix flake check`/`nix build` exigent `--impure` et `lab.env` ; `flake.regenerate-lock` n'existe pas ; `nix copy` via `ssh://admin@ip` + `NIX_SSHOPTS="-i <clé> -p <port>"` (root SSH supprimé) ; store extrait en `0555`.
- **LXC** : sandbox Nix en échec → `system.installer.channel.disableSandbox = true` ; jamais de module agent Incus en conteneur ; un device proxy
  sur `:443` casse TLS Caddy (`curl` erreur 35).
- **SSH/Windows** : CRLF/BOM/saut de ligne final cassent Bash, Nix et `authorized_keys` ; `NIXLAB_SSH_USER` ≠ `admin` refusé ; après `nixos-rebuild`,
  groupe `incus-admin` absent de la session courante (`sudo incus` ou reconnexion ; les scripts passent par le wrapper `incus()`) ;
  `sudo` sans tty : primer `echo <pass> | sudo -S -p "" -v`, puis `ssh -tt`.
- **Caddy/TLS** : sites sans hôte (`:80`/`:443`) désactivent le HTTPS auto ; `globalConfig` en `types.lines` ; après régénération de
  `server.crt`, `systemctl reload caddy` (sinon 502) ; CA interne perdue = régénérée (redistribuer `root.crt`, jamais `root.key`) ; `is-active caddy` ne prouve pas que Caddy sert.
- **Réseau** : `extraInputRules` seulement nftables, s'ajoute après `allowedTCPPorts` ; ne pas y remettre 22/8222 dans `allowedTCPPorts` ; `checkReversePath = true` strict
  (jamais `useRoutingFeatures` client/both) ; site IP CA interne non contrôlé par `verify`.
- **Tailscale** : pas de `--ip`/`--address` (IPv4 en console) ; `authKeyFile` en chaîne (jamais chemin Nix) ; `ConditionPathExists` sur `tailscaled-autoconnect` **et**
  `tailscaled-set` ; ACL `admin` obligatoire, ne jamais retirer `--ssh` ; réenregistrement : `sudo tailscale logout` puis `deploy.sh tailscale`.
- **Santé** : code 2 = oneshot `failed` sous systemd ; le léger ignore un deep `exit-code 2` ; `LAST_DEEP_OK_EPOCH` enregistré pour code 0
  ou 2 ; `systemctl reset-failed nixlab-health-deep.service` après correction ; ne pas planifier le léger à :00 ; `*:3/15` et watchdog `*:2/5` décalés ; verrou `flock`
  sur fichier vide jamais remplacé ; `--deep` attend 60 s puis échoue, `verify` 30 s puis attend l'assistant prêt 420 s.
- **Sauvegardes** : `restore` exige l'instance arrêtée et la laisse arrêtée en échec ; snapshot préfixé non
  horodaté ignoré (export/rétention) ; kDrive : pas de `.part`/`moveto`/purge, `.sha256` retiré avant l'archive puis
  renvoyé ; `check-remote`/`--deep` ne remplacent pas `restore-archive` avec la clé privée ; sur hôte reconstruit, `backup-state.env` vide → grâce puis
  blocage jusqu'au réarmement.
- **Événements/assistant** : `%n` ne s'étale pas dans `systemd-run --property=OnFailure=…@%n` ; dossiers d'archive `2775`, faits `0644`, `UMask=0002` ;
  migrer les anciens dossiers `2770` ; échec de publication sans `OnFailure` (pas de boucle) ; assistant/DSH arrêté = faits accumulés sans alerte, reprise au
  curseur ; premier démarrage npm (registry.npmjs.org, ~3 min) ; jamais de secret vers Beam Contributor.
- **Divers** : `$?` après pipeline = dernier maillon (`${PIPESTATUS[0]}`) ; `curl … | grep -q` sous `pipefail` → SIGPIPE/141 (capturer `%{http_code}`).

## 8. Glossaire

| Terme | Définition |
| --- | --- |
| **Toplevel / génération** | Dérivation racine (`system.build.toplevel`) et entrée du profil NixOS (`system-N-link`) ; `cleanup.sh` garde courante + précédente pour un rollback manuel. |
| **Snapshot froid / archive full** | Snapshot Btrfs COW du volume Vaultwarden pris service arrêté + `sync`, redémarré par trap ; archive full = export autonome (tar → zstd → `age`) envoyé chaque jour aux cibles actives (daté ou `-latest` pour kDrive). |
| **RPO / RTO / PRA** | Perte max ≤ 1 h ; reprise locale en quelques minutes, hôte ~1–2 h ; plan de reprise (RUNBOOK §6.4). |
| **Événement / archiveur** | Fait JSON immuable publié dans `inbox/` puis archivé dans `archive/AAAA/MM/` par `nixlab-event-relay` (sans réseau ni secret) ; `dead-letter/` pour les invalides. |
| **Cooldown / backoff / grâce** | Cooldown : délai minimal par source + gravité/statut (`nixlab.notify.cooldownSeconds`, 6 h), après envoi réussi. Backoff : réessais 1 min, 5 min, 15 min puis 1 h, sans abandon. Grâce : fenêtre initiale où l'absence de sauvegarde/deep est signalée sans bloquer. |
| **Évaluation impure** | Évaluation Nix impure lisant l'environnement (`NIXLAB_SSH_HOST`, clés) et `hardware-configuration.nix`. |
| **DSH / Beam Contributor** | DeepSeek Harness headless (`0.3.0-rc.4`), modèle `beam-contributor` d'OpenCode Go, thinking désactivé. |
