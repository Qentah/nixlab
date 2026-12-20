# AGENTS.md — NixLab : architecture, invariants et règles de travail

> **Référence des agents et de l'architecture.** [README.md](README.md) résume l'installation,
> [RUNBOOK.md](RUNBOOK.md) l'exploitation et le PRA. Toute évolution met à jour la documentation
> concernée dans le même commit. Les configurations Nix sont la source de vérité du système ;
> `modules/common.nix` (`nixlab.*`) celle des constantes. Français, **LF partout**.

## 1. Fiche rapide

| Sujet | Valeur |
| --- | --- |
| Projet | Homelab **NixOS + Incus** : Caddy sur l'hôte, Vaultwarden (`vault-01`), assistant IA Telegram (`assistant-01`) |
| Hôte / matériel | `homelab-01`, NixOS headless, nixpkgs `nixos-26.11` épinglé (`flake.lock`) ; `/etc/nixos/hardware-configuration.nix` sur l'hôte uniquement (import absolu), jamais commité |
| Domaines / TLS | `nixlab.qenta.fr` → `vault.` sur 443, `incus.` sur 8443 ; ACME DNS-01 Infomaniak (public), CA interne Caddy (IP) ; backend Incus épinglé sur `/var/lib/incus/server.crt` |
| Réseau | Incus : `incusbr0`, `10.20.10.0/24`, passerelle `10.20.10.1`, `vault-01` = `10.20.10.20`. Hôte : DHCP intégral ; seule l'IP LAN `NIXLAB_SSH_HOST` (`.ssh/connections.conf`, réservation DHCP) est connue via `nixlab.network.hostLanIp` (IPv4 non vide exigée) |
| SSH / admin | `admin` seul compte SSH, clés uniquement, root refusé ; mot de passe `admin` hôte pour `sudo` et console Proxmox/ttyS0 ; conteneurs : `sudo NOPASSWD` limité à `admin`, règle `%wheel` avec mot de passe conservée |
| Instances | `vault-01` (NixOS/LXC, Vaultwarden `:8222`, volume `nixlab-vaultwarden`) ; `assistant-01` (NixOS/LXC minimale, DSH/Beam Contributor + Telegram, archive d'événements ro, aucun port publié) |
| Stockage / image | Pool Btrfs `nixlab-btrfs` (64 GiB), racine conteneurs 48 GiB, volume `nixlab-vaultwarden` → `/var/lib/vaultwarden` ; image Incus `nixlab-nixos` (`system.build.tarball`) |
| Vaultwarden | Inscriptions **fermées** (`SIGNUPS_ALLOWED = false`) ; `:8222` joignable uniquement depuis la passerelle du bridge (`nixlab.network.gateway`, nftables) |
| Tailscale (optionnel) | Client simple sans subnet router ni exit node ; nom `nixlab` ; **Tailscale SSH `--ssh` conservé** ; clé `/etc/nixlab/tailscale.authkey` (0600) hors dépôt/store ; IPv4 souhaitée `100.64.2.254` non imposable par l'hôte. **L'ACL du tailnet doit restreindre `ssh` à `users: ["admin"]`.** |
| Sauvegardes | Snapshot froid horaire (168 max / 7 j, timeout 5 min) ; export full quotidien `age` (02:15 Europe/Paris, timeout 45 min, ordonné après le snapshot) vers `/etc/nixlab/backup.conf` ; `nixlab-vault-backup` (`check-remote` sans téléchargement) ; restauration explicite uniquement |
| Santé | `nixlab-health` toutes les 15 min (`*:3/15`), `--deep` hebdomadaire (`Sun *-*-* 03:37:00`), watchdog toutes les 5 min (`*:2/5`) ; verrou `flock` unique ; `/var/lib/nixlab/health-state.env` non secret ; codes 0/1/2 ; pas de cascade |
| Journal / assistant | `/var/lib/nixlab-events` : `nixlab-event` publie dans `inbox/`, `nixlab-event-relay` seul archiveur (sans réseau ni secret), `assistant-01` **unique notificateur** Telegram, avertissements/erreurs seuls, cooldown par source + gravité, backoff et reprise |
| Déploiement | `./scripts/deploy.sh <étape>` : `host image instances secrets configs tailscale verify all` ; `all` réservé à une installation complète |
| Nettoyage | `./scripts/cleanup.sh [--dry-run|-n]` : temporaires, images Incus sans alias/non utilisées, générations NixOS hors courant + précédent (hôte, `vault-01`, `assistant-01`), GC et cache npm régénérable de `assistant-01` |
| Poste de dev | Windows + PowerShell 7 ; **Nix indisponible localement** ; aucune commande Nix ni de déploiement depuis le poste ; validation Nix sur l'hôte |
| Langue | Français ; fins de ligne **LF**, anciens et nouveaux fichiers |

## 2. Règles de travail des agents

- **Périmètre et sobriété** : lire avant d'éditer, rester dans sa tâche, commits atomiques, aucune dépendance
  ni abstraction inutile.
- **Pas de déploiement** (`deploy.sh`, `nixos-rebuild`, `incus`, `systemctl` de production) sans demande explicite ; ne jamais pousser
  depuis l'hôte (aucun credential GitHub) ; push depuis le poste.
- **LF partout** : `.gitattributes` impose `* text=auto eol=lf`. Normaliser les `\r` Windows (`sed 's/\r$//'` + `tmp`/`mv` atomique) : clés SSH, `connections.conf`, `caddy.env`,
  `backup.conf`, `telegram.env`. `setup.ps1` normalise tout `~/.nixlab-setup` en LF avant `install` ; `lab.env` normalise `connections.conf` ; `bootstrap-host.sh` normalise les clés avant
  `authorized_keys`.
- **Secrets** : jamais dans Git, le store Nix ou les journaux ; jamais affichés ; vérifier seulement
  présence, permissions (0600/0640) et structure. `.gitignore` et le hook ignorent/refusent **tout** `secrets/**` et `.ssh/**` sauf
  les gabarits : `.ssh/connections.conf.example`, `secrets/caddy.env.example`, `secrets/backup.conf.example`, `secrets/tailscale.authkey.example`, `secrets/telegram.env.example`, `secrets/opencode-go.key.example`.
- **Hook local** : `git config core.hooksPath .githooks` ; `.githooks/pre-commit` exécute `scripts/check-connections.sh` (`.ssh/connections.conf` présent), refuse les secrets/paramètres locaux indexés, les CR
  et `git diff --check`, valide `secrets/backup.conf.example` et la syntaxe Bash/PowerShell/Nix indexée (Nix si disponible).
- **`hardware-configuration.nix` hors dépôt** : généré dans `/etc/nixos/` par `nixos-generate-config` (ou `bootstrap-host.sh`/`deploy.sh host` s'il manque), importé par chemin absolu depuis
  `hosts/homelab-01/configuration.nix` ; ne jamais le copier ni le committer (UUID machine).
- **Accès SSH** : commandes non interactives `ssh -o BatchMode=yes admin@<ip> '...'` ; clé dédiée du poste (`NIXLAB_SSH_IDENTITY_FILE`, défaut `$HOME/.ssh/nixlab_ed25519`). Sur l'hôte : `GIT_EDITOR=true git pull --no-rebase`.
  Scripts avec `sudo` interne : primer avec `echo <pass> | sudo -S -p "" -v`, puis `ssh -tt` (vrai tty requis).
- **Scripts d'exploitation** : passer par le wrapper `incus()` de `scripts/lib.sh` (préfixe `sudo`), jamais par un `incus` nu. Ne pas
  appeler Nix ou Linux de déploiement depuis Windows ; validation locale limitée à `bash -n`, relecture statique,
  parseur PowerShell et tests hermétiques.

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
- **Réseau / TLS** : hôte en DHCP intégral ; seul le réseau interne Incus est déclaré (`nixlab.network.*`) ; `checkReversePath = true` (strict).
  `incusbr0` non fiable : ports globaux `22/80/443/8443` + ICMP echo, DNS 53 (TCP/UDP) et DHCP 67 (UDP) limités au bridge, NAT
  sortant. ACME DNS-01 Infomaniak (`/etc/nixlab/caddy.env`) validé sans `-k` ; IP en `tls internal` (CA locale Caddy, `root.crt` 0600, jamais `root.key`)
  non contrôlée par `verify` ; backend Incus épinglé sur `/var/lib/incus/server.crt` (`reload caddy` après régénération).
- **Assistant** : `assistant-01` exécute `nixlab-assistant.service` (`scripts/assistant.sh`) : long polling Telegram, DSH `0.3.0-rc.4` headless (session persistante,
  modèle `beam-contributor` OpenCode Go, thinking effort désactivé, Node officiel 24.22.3 patché), notifications
  d'événements. L'IA lit tout son conteneur (archive ro, état, documentation) ; pas d'accès à l'hôte, Incus,
  Vaultwarden ni aux autres secrets. `pinchtab.service` fournit un serveur local `127.0.0.1:9867` non publié. Messages et événements
  partent vers un modèle externe : ne jamais y mettre de secret.
- **Composition** : `flake.nix` définit `homelab-01` (hôte, toplevel), `nixlab-base` (image, tarball), `vault-01` (toplevel, module
  Vaultwarden injecté au flake) et `assistant-01` (toplevel) ; `flake.lock` est suivi.
- **Constantes** : `modules/common.nix` définit tout `nixlab.*` (domaine, réseau, instances, ports, rétentions, cadences, seuils
  disque/TLS, événements, cooldown). `flake.nix` expose l'output `nixlab` (évaluation de `modules/common.nix`). `scripts/facts.nix` lit `flake.nixlab` — plus `nixosConfigurations.homelab-01` —
  et émet des affectations shell simples `NAME=valeur` ; `scripts/lab.env` les charge. Les variables d'environnement **ne
  surchargent plus** les constantes du flake : seuls les `NIXLAB_*_FILE` de test et les paramètres SSH locaux de `.ssh/connections.conf`
  restent surchargeables. `NIXLAB_SSH_HOST` (`hostLanIp`) vient de l'environnement à l'évaluation (`--impure`).
- **Exécution** : les scripts lancés depuis le dépôt exigent `nix eval` (échec bruyant, aucun défaut codé en dur).
  Les paquets `nixlab-vault-backup`, `nixlab-health`, `nixlab-event`, `nixlab-event-relay` et `nixlab-schedule-watchdog` reçoivent `cfg.*` au build ; aucun seuil recopié.
- **Scripts clés** : `scripts/lib.sh` (helpers, wrapper `incus`), `deploy.sh`, `backup.sh`, `health.sh`, `event.sh`, `event-relay.sh`, `assistant.sh`, `watchdog.sh`, `cleanup.sh`, `bootstrap-host.sh`, `build-image.sh` ; `setup.ps1`,
  `bootstrap-windows.ps1`. `provision-ssh.sh` est supprimé et ne doit pas être recréé.

## 4. Invariants non négociables

### Sécurité, réseau et secrets

- **Vaultwarden fermé aux inscriptions** : `SIGNUPS_ALLOWED = false`. Pour créer des comptes, activer temporairement `true`,
  redéployer `configs`, créer les comptes, remettre `false` et redéployer `configs` ([RUNBOOK](RUNBOOK.md) §2.1).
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
  `pass` rclone obscurci) ; `opencode-go.key` (une ligne non vide) depuis `secrets/opencode-go.key` → `assistant.env` (0600) avec le bot Telegram. Jamais dans
  journaux, messages ou événements.
- **Secrets de l'assistant** : variables non exportées ; retirer les variables d'environnement sensibles
  avant `npm` et DSH ; seule `OPENCODE_GO_API_KEY` est passée explicitement au processus DSH enfant, jamais `TELEGRAM_BOT_TOKEN` ; `curl` lit sa
  config via descripteur/process substitution (pas de fichier temporaire lisible par DSH). Le sandbox DSH
  `danger-full-access` n'isole pas : le service reste confiné par systemd (`ProtectSystem=strict`, écriture limitée à `/var/lib/nixlab-assistant`).

### Sauvegardes, santé et reprise

- **Snapshot froid** : `nixlab-vault-snapshot.timer` horaire, timeout 5 min ; arrêt `vaultwarden`, `sync`, snapshot Btrfs COW `nixlab-hourly-<UTC>`, redémarrage par
  trap (SIGTERM/timeout inclus), vérification d'activité. Seuls les snapshots préfixés **horodatés** (`SNAPSHOT_PREFIX-AAAAMMJJTHHMMSSZ`)
  comptent pour le dernier snapshot et la rétention `localKeep` (168 / 7 j) ; un snapshot manuel non horodaté est
  préservé et ignoré de l'export.
- **Export full** : `nixlab-vault-export.timer` quotidien 02:15 (heure locale), timeout 45 min, **ordonné après le snapshot** ;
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
  de façon bornée puis échoue ; `verify` attend `NIXLAB_HEALTH_VERIFY_LOCK_WAIT` (30 s) puis échoue. Codes 0/1/2 ; un deep code 2 n'est
  **pas** un échec en cascade pour le léger (pas de test `is-failed` des unités de sauvegarde/deep dans les tâches
  planifiées). Grâce d'absence (`MISSING_*_SINCE`, `LAST_DEEP_OK_EPOCH` dans `/var/lib/nixlab/health-state.env`, 0644) : informative puis bloquante ; un succès efface
  le marqueur. Watchdog (`*:2/5`) : 4 minuteries ; échec → `unit.failed`, succès → `watchdog.ok`. Limite : aucune alerte locale
  si l'hôte ou santé+watchdog sont arrêtés ensemble.
- **Événements** : `/var/lib/nixlab-events` (`nixlab.events.dir`, 2775 root:nixlab-events) : `inbox/` (faits JSON immuables, écriture atomique), `archive/AAAA/MM/`
  (`archiveDays`, 30 j), `dead-letter/` (invalides) ; faits 0644 lisibles par l'UID décalé. Le relais `nixlab-event-relay` archive `inbox/` → `archive/`
  toutes les 2 s, sans réseau ni secret ni notification ; il crée dossiers `2775` et faits `0644`. `nixlab-event-trap@.service` (`OnFailure=nixlab-event-trap@%n.service` des
  4 services, 4 minuteries et watchdog) publie `unit.failed` (causes, statut, unité, déclencheur) ; succès : `health.ok`,
  `deep.ok`, `watchdog.ok` (silencieux) ; `nixlab-event publish` pour une publication explicite.
- **Notifications** : l'assistant est **l'unique notificateur** (plus d'ancien service d'envoi ni de
  socket). Il lit l'archive ro et ne notifie que `*.failed`, `*.warning`, `*.warn`, `*.error`, `*.critical` ; les `*.ok` restent contexte
  silencieux. Cooldown (`nixlab.notify.cooldownSeconds`, 6 h) indexé par source **et** gravité/statut (un code 2 ne masque pas un code
  1). Échec réseau/5xx/429 : pas d'abandon, backoff simple (1 min, 5 min, 15 min, plafond 1 h), curseur sur
  le premier fait en échec ; messages utilisateur traités en priorité (`_process_updates` avant événements) ; cooldown
  enregistré après envoi réussi. Limites : assistant ou hôte arrêté = aucune alerte Telegram ; le relais
  archive seulement (pas de repli automatique).
- **Permissions d'archive** : dossiers existants `2775`, faits `0644` ; `deploy.sh instances` répare l'existant (idempotent) ou `sudo find /var/lib/nixlab-events ...`
  (RUNBOOK §2.4). `verify` contrôle l'archive lisible et le device `events` en `readonly=true`.
- **Rollback et état** : pas de rollback automatique ; `cleanup.sh` garde courante + précédente (hôte GRUB, `vault-01`, `assistant-01`)
  et ne purge que temporaires, images Incus sans alias/non utilisées, générations plus anciennes, caches et
  GC ; jamais secrets, volumes, snapshots, instances ni `hardware-configuration.nix`. Rollback hôte : `sudo nixos-rebuild switch --rollback` ; conteneurs : profil NixOS
  (`nix-env --rollback` + `switch-to-configuration`), RUNBOOK §5.
- **Rebuild optimisé et atomique** : cibler l'étape la plus étroite (`configs` pour l'applicatif, `host` pour l'hôte,
  `image` + `configs` pour `modules/container-base.nix`), réutiliser cache Nix, SHA-256 image, volume et secrets ; écritures critiques par
  temporaire + `mv`. `deploy.sh all` uniquement pour une installation complète.
- **Fins de ligne et encodage** : LF partout, aucun CR commité ; `bootstrap-windows.ps1` préserve `~/.ssh/config` en UTF-8 sans BOM avec
  sauvegarde (pas de réécriture ASCII) ; `setup.ps1` normalise les fichiers transférés en LF ; `authorized_keys` ajoute le saut de
  ligne manquant sans doublon (`grep -Fxq`). Chemins avec espaces quotés côté PowerShell (`dirname`).

## 5. Opérations

| Étape `deploy.sh` | Effet cible |
| --- | --- |
| `host` | Génère `hardware-configuration.nix` s'il manque (échec sinon), `nixos-rebuild` ; installe depuis `~/.config/nixlab/` : `caddy.env` (0600), `backup.conf` (0640, `pass` obscurci), `age-recipient.pub` (0644), `opencode-go.key` (0600), `tailscale.authkey` (0600), `telegram.env` (0600, validé) ; démarre Tailscale si clé (`Running`, 120 s max, avertit si IPv4 ≠ `100.64.2.254`). |
| `image` | Build du tarball `nixlab-base`, comparaison SHA-256 avec l'image Incus, extraction `rootfs/` et import si changée (import = euid root/sudo). |
| `instances` | Crée/réutilise `vault-01` + volume `nixlab-vaultwarden` + device `data` (`/var/lib/vaultwarden`) ; `assistant-01` + device `events` ro (`/var/lib/nixlab-events`), limites 1 GiB/1 CPU ; répare permissions d'archive (`2775`/`0644`). |
| `secrets` | Préflight de `telegram.env` et `opencode-go.key` **avant** toute poussée/redémarrage ; génère `ADMIN_TOKEN` dans `~/.config/nixlab/vaultwarden.env` s'il manque ; pousse `vaultwarden.env` dans `vault-01` et construit `assistant.env` (Telegram + OpenCode Go) dans `assistant-01` ; redémarre les services concernés. |
| `configs` | Build `vault-01` et `assistant-01` (`nix build --impure`), `nix copy` via `ssh://admin@ip` (`NIX_SSHOPTS`), `nix-env --profile /nix/var/nix/profiles/system --set`, `switch-to-configuration switch` ; redémarre `nixlab-assistant.service` (modèles/instructions relus). |
| `tailscale` | Installe `/etc/nixlab/tailscale.authkey` depuis `~/.config/nixlab/tailscale.authkey` (une ligne `tskey-auth-…`, 0600, atomique), démarre `tailscaled`, `tailscaled-autoconnect` et `tailscaled-set` **sans rebuild**, attend `Running` (120 s max), applique `--hostname=nixlab --ssh`, avertit si IPv4 ≠ `100.64.2.254`. Échoue clairement sans clé ou si les unités amont manquent. |
| `verify` | Verrou `health.lock` (`NIXLAB_HEALTH_VERIFY_LOCK_WAIT`, 30 s, échec sinon) puis sondes partagées : services, Incus (loopback + 403 bridge), `/alive` local/public, UI Incus, TLS public/expiration, 301 + destination, négatif 8222, capacité, tâches planifiées, grâce/fraîcheur, Tailscale si clé, assistant actif/archive lisible ro ; échoue sur bloquant, pas sur avertissements ; liste snapshots. |
| `all` | `host` → `image` → `instances` → `secrets` → `configs` → `verify` ; préflight des secrets requis avant les mutations ; réservé à l'installation/au déploiement complet. |

- **Étapes** : `deploy.sh` reste le seul orchestrateur de référence ; une étape inconnue renvoie un code non nul,
  `help` renvoie 0. Utiliser l'étape la plus étroite ; ne jamais reconstruire l'inchangé. `build-image.sh` n'a pas besoin
  d'être lancé à part avant `all`.
- **`setup.ps1`** : `-WhatIf` affiche le plan sans exiger les secrets ni muter l'hôte ; le parcours complet exige `secrets/caddy.env`, `secrets/opencode-go.key`
  et `secrets/telegram.env` (validés avant toute mutation distante), `backup.conf` et `tailscale.authkey` optionnels. Transfère aussi `connections.conf` et
  la clé publique opérateur (destinataire age), en LF. Sans `backup.conf`, exports en échec puis alerte
  après la grâce ; `setup.ps1` n'est pas un second orchestrateur.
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
  un `.ps1` est modifié ; `bash tests/run.sh` pour les tests hermétiques ; vérifier liens Markdown et absence de CR. Ne jamais
  prétendre à un déploiement réel réussi sans l'hôte.
- **Hôte (uniquement si un déploiement/une validation y est explicitement demandé)** : `. ./scripts/lab.env` puis `nix flake check --impure`, `nix build --impure .#nixosConfigurations.<cfg>.config.system.build.<artefact>`
  ciblé, `nix eval --raw --impure --file scripts/facts.nix` ; `bash -n scripts/*.sh tests/*.sh` ; tests locaux non hermétiques (`tests/assistant.sh`, `tests/events-journal.sh`) ; `./scripts/deploy.sh verify` ; `sudo nixlab-health [--deep]` ; `systemctl list-timers 'nixlab-*'` ; `./scripts/cleanup.sh -n` avant toute purge.
- **CI** : `.github/workflows/ci.yml` (`ubuntu-latest`) exécute `bash -n` sur les `.sh`, `git diff --check`, le parseur PowerShell si `pwsh` est présent, puis `bash tests/run.sh`.
  **Aucun Nix ni Incus en CI** ; `tests/run.sh` ne lance que les tests hermétiques (doublures locales). Ne pas ajouter
  de job qui échoue à cause de l'existant.

## 7. Pièges actionnables

- **Nix** : `nix flake check`/`nix build` exigent `--impure` et `lab.env` ; `flake.regenerate-lock` n'existe pas ; `nix copy` via `ssh://admin@ip` + `NIX_SSHOPTS="-i <clé> -p <port>"` (root SSH supprimé) ; store
  extrait en `0555` (`rm -rf` → `|| sudo rm -rf`).
- **LXC** : sandbox Nix en échec → `system.installer.channel.disableSandbox = true` ; jamais de module agent Incus en conteneur ; un device proxy
  sur `:443` casse TLS Caddy (`curl` erreur 35).
- **SSH/Windows** : CRLF/BOM/saut de ligne final cassent Bash, Nix et `authorized_keys` ; `NIXLAB_SSH_USER` ≠ `admin` refusé ; après `nixos-rebuild`,
  groupe `incus-admin` absent de la session courante (`sudo incus` ou reconnexion ; les scripts passent par le wrapper `incus()`) ;
  `sudo` sans tty : primer `echo <pass> | sudo -S -p "" -v`, puis `ssh -tt`.
- **Caddy/TLS** : sites sans hôte (`:80`/`:443`) désactivent le HTTPS auto ; `globalConfig` en `types.lines` ; après régénération de
  `server.crt`, `systemctl reload caddy` (sinon 502) ; CA interne effacée = régénérée (redistribuer `root.crt`, jamais `root.key`) ; `is-active caddy` ne prouve pas
  que Caddy sert (`restart caddy` si démon orphelin).
- **Réseau** : `extraInputRules` seulement nftables, s'ajoute après `allowedTCPPorts` ; ne pas y remettre 22/8222 dans `allowedTCPPorts` ; `checkReversePath = true` strict
  (jamais `useRoutingFeatures` client/both) ; site IP CA interne non contrôlé par `verify`.
- **Tailscale** : pas de `--ip`/`--address` (IPv4 en console) ; `authKeyFile` en chaîne (jamais chemin Nix) ; `ConditionPathExists` sur `tailscaled-autoconnect` **et**
  `tailscaled-set` ; ACL `admin` obligatoire, ne jamais retirer `--ssh` ; réenregistrement : `sudo tailscale logout` puis `deploy.sh tailscale`.
- **Santé** : code 2 = oneshot `failed` sous systemd ; le léger ignore un deep `exit-code 2` ; `LAST_DEEP_OK_EPOCH` enregistré pour code 0
  ou 2 ; `systemctl reset-failed nixlab-health-deep.service` après correction ; ne pas planifier le léger à :00 ; `*:3/15` et watchdog `*:2/5` décalés ; verrou `flock`
  sur fichier vide jamais remplacé.
- **Sauvegardes** : `restore` exige l'instance arrêtée et la laisse arrêtée en échec ; snapshot préfixé non
  horodaté ignoré (export/rétention) ; kDrive : pas de `.part`/`moveto`/purge, `.sha256` retiré avant l'archive puis
  renvoyé ; `check-remote`/`--deep` ne remplacent pas `restore-archive` avec la clé privée ; sur hôte reconstruit, `backup-state.env` vide → grâce puis
  blocage jusqu'au réarmement.
- **Événements/assistant** : `%n` ne s'étale pas dans `systemd-run --property=OnFailure=…@%n` ; dossiers d'archive `2775`, faits `0644` ; échec de
  publication sans `OnFailure` (pas de boucle) ; assistant/DSH arrêté = faits accumulés sans alerte, reprise au
  curseur ; premier démarrage npm (registry.npmjs.org, ~3 min) ; jamais de secret vers Beam Contributor.
- **Divers** : `$?` après pipeline = dernier maillon (`${PIPESTATUS[0]}`) ; `curl … | grep -q` sous `pipefail` → SIGPIPE/141 (capturer `%{http_code}`) ; `provision-ssh.sh` supprimé.

## 8. Glossaire

| Terme | Définition |
| --- | --- |
| **Toplevel / génération** | Dérivation racine (`system.build.toplevel`) et entrée du profil NixOS (`system-N-link`) conservée avec la courante par `cleanup.sh` pour un rollback manuel. |
| **Snapshot froid / archive full** | Snapshot Btrfs COW du volume Vaultwarden pris service arrêté + `sync`, redémarré par trap (quelques secondes) ; archive full = export autonome (tar → zstd → `age`) envoyé chaque jour aux cibles actives (daté ou stable `-latest` pour kDrive). |
| **RPO / RTO / PRA** | Perte de données max (≤ 1 h) ; reprise locale en quelques minutes, hôte ~1–2 h cible ; plan de reprise après sinistre (RUNBOOK §6.4). |
| **Événement / archiveur** | Fait JSON immuable publié dans `inbox/` puis archivé dans `archive/AAAA/MM/` par `nixlab-event-relay` (sans réseau ni secret) ; `dead-letter/` pour les invalides. |
| **Cooldown / grâce** | Cooldown : délai minimal entre notifications d'une même source + gravité/statut (`nixlab.notify.cooldownSeconds`, 6 h), après envoi réussi. Grâce : fenêtre initiale où l'absence de sauvegarde/deep est signalée sans bloquer. |
| **Évaluation impure** | Évaluation Nix lisant l'environnement (`NIXLAB_SSH_HOST`, clés) et `hardware-configuration.nix` ; d'où `--impure`. |
| **DSH / Beam Contributor** | DeepSeek Harness headless (`0.3.0-rc.4`) utilisé par l'assistant avec le modèle `beam-contributor` d'OpenCode Go, thinking effort désactivé. |
