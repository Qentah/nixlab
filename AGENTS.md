# AGENTS.md — NixLab : source unique de vérité

> **Ce document est la seule documentation du dépôt.** Il décrit à la fois les règles
> de travail pour les agents IA, l'architecture réellement implémentée et le parcours
> opérateur. Toute évolution du dépôt doit mettre à jour ce fichier dans le même commit.
> Les configurations Nix restent la source de vérité du *système* ; ce document est la
> source de vérité de la *documentation*.

---

## 1. Fiche rapide (lecture IA en premier)

| Sujet | Valeur |
| --- | --- |
| Projet | Homelab NixOS + Incus : Caddy (hôte) + Vaultwarden (conteneur) + assistant IA `assistant-01` (DSH/Beam Contributor + Telegram) |
| Hôte | `homelab-01`, NixOS headless, nixpkgs `nixos-26.11` (épinglé dans `flake.lock`) |
| Matériel | `/etc/nixos/hardware-configuration.nix` sur l'hôte uniquement, importé par chemin absolu ; jamais copié dans le dépôt |
| Instances | `vault-01` (NixOS/LXC, Vaultwarden `:8222`, nftables 22/8222 depuis la passerelle hôte uniquement) ; `assistant-01` (NixOS/LXC minimale, DSH + Telegram, archive d'événements montée en lecture seule, aucun port publié) |
| Domaine de base | `nixlab.qenta.fr` → `https://vault.nixlab.qenta.fr:443`, `https://incus.nixlab.qenta.fr:8443` (UI/API restreinte LAN/VPN, `403` sinon) |
| TLS | sites publics `vault.`/`incus.` en ACME DNS-01 Infomaniak ; accès par IP via CA interne Caddy (`tls internal`) ; backend Incus épinglé sur `/var/lib/incus/server.crt` |
| Réseau Incus | bridge `incusbr0`, `10.20.10.0/24`, passerelle `10.20.10.1`, `vault-01` = `10.20.10.20` |
| Réseau hôte | tout automatique via DHCP (adresse, passerelle, DNS) ; seule l'IP de l'hôte est définie dans la conf (`NIXLAB_SSH_HOST`, réservation DHCP) |
| Rollback / état | pas de rollback automatique ; `cleanup.sh` garde toujours la génération courante + la précédente (hôte : entrée GRUB → `nixos-rebuild switch --rollback` ; `vault-01` et `assistant-01` : profil) ; remise à zéro directe sur l'hôte puis reconstruction depuis le dépôt |
| Rebuild | optimisé et scopé (`deploy.sh`, cache Nix, SHA-256 image), écritures atomiques ; `container-base.nix` → `image`/`all` + `configs` (§8) |
| Fins de ligne | LF partout, anciens et nouveaux fichiers (attention aux `\r` Windows : normalisation type `bootstrap-host.sh`/`setup.ps1`) |
| Image de base | alias Incus `nixlab-nixos` (tarball NixOS, `system.build.tarball`) |
| Stockage | pool Incus Btrfs `nixlab-btrfs` (64 GiB), disque racine des conteneurs 48 GiB, volume `nixlab-vaultwarden` → `/var/lib/vaultwarden` |
| Sauvegardes | snapshot froid horaire local (168 max, 7 j) ; export full quotidien chiffré `age` vers les cibles actives de `/etc/nixlab/backup.conf` (kDrive Infomaniak : fichier stable `-latest`, versionning par le serveur, aucune purge du script ; autres cibles : archives datées et rétention `day`, facultatif avec 1 par défaut) ; CLI `nixlab-vault-backup` (`check-remote` : présence de la dernière archive + `.sha256`) ; `verify` bloquant (état, services, TLS public, 301 + destination, négatif 8222, timers/fraîcheur, absence prolongée après grâce) ; détail §4, §8 |
| Santé / exploitation | `nixlab-health` (paquet hôte + CLI) : contrôle léger toutes les 15 min (`nixlab-health.timer`, sondes partagées avec `verify` : services, relais d'événements, tâches planifiées, exposition Incus loopback + refus 403 bridge, `/alive`, TLS/expiration, capacité, sauvegardes) ; contrôle approfondi hebdomadaire (`nixlab-health-deep.timer`, `--deep` : drill SQLite + présence des archives distantes) ; `nixlab-schedule-watchdog.service` + `.timer` (toutes les 5 min) vérifie l'activité des 4 minuteries et échoue via `OnFailure=` → journal d'événements ; les succès publient `health.ok`/`deep.ok`/`watchdog.ok` ; le contrôle léger vérifie en retour la minuterie de surveillance (couverture mutuelle) ; état non secret `/var/lib/nixlab/health-state.env` ; sérialisation par verrou `flock` exclusif `/var/lib/nixlab/health.lock` (légers, approfondis, manuels et `verify`) ; détail §4, §8 |
| Journal d'événements | Pivot hôte : `nixlab-event` publie des faits JSON immuables dans `/var/lib/nixlab-events/inbox/` (schema 1 ; `unit.failed` via `OnFailure=nixlab-event-trap@%n.service`, succès silencieux `health.ok`/`deep.ok`/`watchdog.ok`, publication explicite `nixlab-event publish`) ; `nixlab-event-relay` est un **archiveur** sans réseau ni secret (`inbox/` → `archive/AAAA/MM/`, rétention `nixlab.events.archiveDays`, invalides → `dead-letter/`) ; dossier 2775/faits 0644 monté **en lecture seule** dans `assistant-01` ; détail §4 |
| Assistant IA / Telegram | `assistant-01` (instance Incus minimale) : `nixlab-assistant.service` (`scripts/assistant.sh`) interroge Telegram en long polling (`TELEGRAM_CHAT_ID` seul), répond aux messages via **DSH 0.3.0-rc.4 headless** (session persistante, modèle **Beam Contributor** `beam-contributor` d'OpenCode Go, Node officiel 24.22.3), et notifie par défaut **uniquement les avertissements et erreurs** (`*.failed` / `*.warning` / `*.error`, dont `unit.failed` codes 1 et 2) lus dans l'archive, avec cooldown 6 h par source (`nixlab.notify.cooldownSeconds`) ; les `*.ok` restent silencieux et servent de contexte. L'IA lit tout son conteneur (archive ro, `NixLab-AGENTS.md`, état) sans accès hôte/Incus/Vaultwarden. Secrets `/etc/nixlab/assistant.env` (0600) = bot Telegram + `OPENCODE_GO_API_KEY` ; source `~/.config/nixlab/opencode-go.key` → `/etc/nixlab/opencode-go.key` (0600). `nixlab-notify` reste un outil manuel (`--test`). Détail §4, §8, §9 |
| Tailscale | optionnel, non interactif : client simple sans subnet router ni exit node, nom Tailscale/MagicDNS `nixlab`, Tailscale SSH activé (`--ssh`, ACL du tailnet requise), clé `/etc/nixlab/tailscale.authkey` (0600, hors dépôt) ; `secrets/tailscale.authkey` au setup ou `deploy.sh tailscale` plus tard ; sans clé, démon non connecté sans impact ; IPv4 souhaitée `100.64.2.254` non imposable par l'hôte (console Tailscale / IP pool beta), avertissement si différente |
| Admin | `admin`, seul compte SSH (clés uniquement ; root SSH désactivé) ; hôte : mot de passe pour `sudo` et console Proxmox/ttyS0 ; conteneurs : sudo NOPASSWD limité à `admin` (`%wheel` avec mot de passe) |
| Déploiement | `./scripts/deploy.sh <étape>` — étapes : `host image instances secrets configs tailscale verify all` ; `instances` crée `vault-01` + `assistant-01` (montage events ro) ; `secrets` pousse Vaultwarden + `assistant.env` ; `configs` = nouvelle génération `vault-01` et `assistant-01` ; `host` inclut Tailscale s'il est configuré |
| Nettoyage | `./scripts/cleanup.sh [--dry-run|-n]` (hôte) : temporaires, images Incus sans alias/non utilisées, générations NixOS au-delà de courant + précédent (hôte, `vault-01`, `assistant-01`), GC par conteneur et cache npm régénérable de `assistant-01` ; `--help`/`-h` (§8) |
| Poste de dev | Windows + PowerShell 7 ; **Nix indisponible localement** ; validation Nix sur l'hôte |
| Langue | commentaires et documentation en **français** |

---

## 2. Environnement de développement (règles agent)

- Poste de développement : **Windows**. Ne jamais lancer de commande Nix ou Linux
  de déploiement depuis ce poste. Validation locale possible : `bash -n scripts/*.sh`
  (si Bash/WSL disponible) et relecture statique.
- **LF partout, ancien comme nouveau fichier** : `.gitattributes` impose
  `* text=auto eol=lf`. Windows ajoute parfois des `\r` (notamment à la création ou
  au transfert de clés SSH et de fichiers générés), ce qui casse Bash, Nix et SSH.
  Normaliser à l'écriture avec `sed 's/\r$//'` + fichier temporaire + `mv`
  atomique, comme `scripts/bootstrap-host.sh` avant de composer `authorized_keys`.
  Côté PowerShell, `scripts/setup.ps1` normalise en LF **tous** les fichiers texte
  déposés dans `~/.nixlab-setup` (`connections.conf`, `caddy.env`, clé publique,
  `backup.conf`, `tailscale.authkey`, `telegram.env` s'ils existent) avant leur `install` ; ne jamais committer de CRLF
  et vérifier les octets en cas de doute.
- **`hardware-configuration.nix` hors dépôt** : généré sur l'hôte dans
  `/etc/nixos/hardware-configuration.nix` (`nixos-generate-config`), importé par
  chemin absolu dans `hosts/homelab-01/configuration.nix`. Ne jamais le copier
  dans le dépôt ni le committer (UUID disque propre à la machine) ; il est généré
  s'il manque par `bootstrap-host.sh` et `deploy.sh host`.
- Hook local `git config core.hooksPath .githooks` : `.githooks/pre-commit` exécute
  `scripts/check-connections.sh`, refuse les secrets/paramètres locaux indexés,
  contrôle les CRLF et les espaces Git (`git diff --check`), valide la structure
  du gabarit `secrets/backup.conf.example` puis vérifie les syntaxes Bash,
  PowerShell et Nix indexées (contrôles Nix/PowerShell conditionnels).
- Accès SSH autonome à l'hôte : clé dédiée du poste (`NIXLAB_SSH_IDENTITY_FILE`,
  `.ssh/nixlab_ed25519` dans le gabarit) installée dans `authorized_keys` de
  `admin@<NIXLAB_SSH_HOST>`. **SSH hôte en clés uniquement, sans root** :
  `PasswordAuthentication`, `KbdInteractiveAuthentication`, `PermitRootLogin=no`,
  `PermitEmptyPasswords=false`, `AllowUsers=[admin]` et `LoginGraceTime=30` via
  `lib.mkDefault` (surcharge locale possible ; rouvrir root exige aussi de
  surcharger `AllowUsers`) ; `MaxAuthTries` par défaut (scripts `ssh -i` sans
  `IdentitiesOnly=yes`). Mot de passe `admin` : `sudo` et console Proxmox/ttyS0.
  Commandes non interactives : `ssh -o BatchMode=yes admin@<ip> '...'`.
- sudo sur l'hôte sans tty : primer avec `echo <pass> | sudo -S -p "" -v`, puis
  commander avec `ssh -tt` (les sudo *internes* des scripts exigent un vrai tty).
- L'hôte **n'a pas de credentials GitHub** : push uniquement depuis le poste de dev ;
  sur l'hôte, `GIT_EDITOR=true git pull --no-rebase` (jamais d'éditeur interactif).
- Secrets : jamais dans Git, jamais dans le store Nix, jamais dans les journaux.
  Ne vérifier que leur *présence*, leurs *permissions* et leur *validité structurelle*.
- Ne pas déployer (`deploy.sh`) sans demande explicite de l'utilisateur.

---

## 3. Mission et périmètre

Déployer un petit environnement de services sur **un hôte NixOS minimal headless** :

- **NixOS** pour le système hôte, **Nix Flakes** pour la reproductibilité ;
- **Incus** pour les conteneurs système (décision structurante : *pas* de
  `containers.*` natifs NixOS, *pas* de Docker/Compose, *pas* de Kubernetes) ;
- **Caddy** sur l'hôte comme unique point d'entrée HTTP/HTTPS ;
- **Vaultwarden** dans `vault-01` comme seul service de la première itération ;
- **SSH** pour l'administration et le déploiement.

Le lab doit rester volontairement petit et compréhensible par un humain ou un agent IA.

### Hors périmètre (ne pas ajouter)

Kubernetes/Nomad, Docker/Compose, monitoring complet, SSO/LDAP/multi-tenant,
cluster Incus/HA, service mesh, automatisation sophistiquée, base de données
externe pour Vaultwarden, VLAN multiples. Prévoir l'extensibilité, ne pas construire.

---

## 4. Architecture implémentée

```text
Poste opérateur (Windows)
  └─ SSH ──> hôte NixOS homelab-01 (LAN, IP DHCP)
              ├─ Caddy : terminaison TLS + reverse proxy
              │    ├─ https://vault.nixlab.qenta.fr:443 → 10.20.10.20:8222
              │    └─ https://incus.nixlab.qenta.fr:8443 → 127.0.0.1:8443 (loopback)
              │         └─ @admin remote_ip private_ranges 100.64.0.0/10 ; @bridge (10.20.10.0/24) → 403 avant @admin ; sinon 403
              ├─ incusd : cycle de vie des instances (pas d'agent invité en LXC)
              ├─ pool Incus « nixlab-btrfs » (Btrfs, 64 GiB)
              └─ bridge incusbr0 (NAT, 10.20.10.0/24)
                   └─ vault-01 (NixOS / LXC)
                        ├─ Vaultwarden : TCP 8222 (jamais exposé directement)
                        └─ volume Incus monté sur /var/lib/vaultwarden
```

- Les conteneurs partagent le noyau de l'hôte : séparation de services, **pas**
  l'isolation de VM. Pas de HA. Sauvegardes : snapshots froids horaires locaux et
  exports full quotidiens chiffrés hors site (voir ci-dessous).
- Réseau LAN de l'hôte : **tout est automatique via DHCP** (adresse, passerelle,
  DNS gérés par NetworkManager) ; la seule valeur connue de la conf est l'IP LAN
  de l'hôte (`NIXLAB_SSH_HOST` dans `.ssh/connections.conf`, réservation DHCP,
  exposée par `nixlab.network.hostLanIp`) pour qualifier Caddy et les
  vérifications. Le réseau interne Incus (bridge, sous-réseau, IP de `vault-01`)
  reste un domaine séparé déclaré dans `nixlab.network.*`.
- Le port `8222` (comme SSH 22) n'est joignable dans `vault-01` que depuis la
  passerelle du bridge (`nixlab.network.gateway`, nftables) ; le reste du bridge
  ne peut pas l'atteindre. Contrôle négatif dans `deploy.sh verify` sur
  `HOST_LAN_IP:8222`.
- Pare-feu hôte (nftables) : ports globaux `22`/`80`/`443`/`8443` (SSH,
  HTTP→HTTPS, Vaultwarden, UI Incus), donc joignables depuis `incusbr0`, comme
  ICMP echo (`allowPing`) ; `incusbr0` n'est pas une interface de confiance.
  Règles *supplémentaires* limitées au bridge : DNS (TCP/UDP 53) et DHCP
  (UDP 67) conteneurs → hôte ; le reste est refusé. NAT sortant Incus
  (`ipv4.nat=true`, forward non filtré) ; `8443` reste ouvert car
  **Caddy** écoute sur `hostLanIp` (`incusd` sur `127.0.0.1:8443` seulement).
  `checkReversePath = true` (strict ; défaut 26.11 `loose`).
- **UI/API Incus** : Caddy `incus.<domaine>:8443` ne relaie vers
  `https://127.0.0.1:8443` que pour `@admin remote_ip private_ranges
  100.64.0.0/10` (RFC 1918, loopback, ULA + Tailscale). Le sous-réseau du
  bridge (`cfg.network.subnet`, 10.20.10.0/24, RFC 1918) reçoit `403` par
  `@bridge` **avant** `@admin` (ordre validé par `caddy adapt`) ; toute autre
  source aussi. `remote_ip` = IP source réelle (pas `X-Forwarded-For`).
- **SSH** : clés uniquement, **sans root** (`PermitRootLogin=no` via
  `lib.mkDefault` ; hôte : `PasswordAuthentication` et
  `KbdInteractiveAuthentication` à `false` via `lib.mkDefault`, surcharge locale
  possible ; conteneurs : `KbdInteractiveAuthentication` forcé à `false`). Hôte :
  `PermitEmptyPasswords=false`, `AllowUsers=[admin]`, `LoginGraceTime=30`.
  Conteneurs : plus de clés ni de SSH root ; `admin` + sudo NOPASSWD (**limité à
  `admin`** ; plus de NOPASSWD pour `%wheel`, règle avec mot de passe conservée)
  ou `incus exec` ; `nix copy` passe par `admin`. Mot de passe `admin` hôte :
  `sudo` et console Proxmox/ttyS0.
- **TLS** : sites publics `vault.`/`incus.` en ACME DNS-01 **Infomaniak** (token
  `/etc/nixlab/caddy.env`), validés sans `-k` par `verify` ; accès par IP via
  `tls internal` et la CA locale Caddy (racine
  `/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt`, 0600
  caddy, lecture `sudo`, distribution manuelle, ne jamais copier `root.key` ;
  `skip_install_trust` conservé) ; site IP non contrôlé par `verify`. Les
  certificats publics sont contrôlés à chaque sonde (validité de chaîne et de
  date par `curl` sans `-k`, puis expiration à moins de `nixlab.health.tlsWarnDays`
  par `openssl` : avertissement non bloquant dans `verify`, compté pour le code
  de retour de `nixlab-health`). Backend
  Incus **épinglé** : `tls_trust_pool file /var/lib/incus/server.crt` +
  `tls_server_name 127.0.0.1` (remplace `tls_insecure_skip_verify`),
  `systemd.services.caddy.after = [ "incus.service" ]` ; si Incus régénère
  `server.crt`, `systemctl reload caddy` (sinon 502 fail-closed).
- **Tailscale (optionnel, non interactif)** : client simple de l'hôte
  (`services.tailscale.enable`, `useRoutingFeatures = "none"`,
  `--accept-dns=false`, `checkReversePath = true` conservé, UDP 41641 non
  ouvert) ; pas de subnet router, d'exit node ni de route acceptée. La clé
  d'authentification (`tskey-auth-…`, une ligne brute) vient de
  `secrets/tailscale.authkey` (ignoré Git) → `~/.config/nixlab/tailscale.authkey`
  (0600) → `/etc/nixlab/tailscale.authkey` (0600 root) par `deploy.sh
  host`/`tailscale` ; elle n'est jamais dans le store Nix ni affichée.
  `tailscaled` est toujours installé ; `tailscaled-autoconnect.service` est
  neutralisé par `ConditionPathExists` sans clé, puis démarré à chaud par
  `deploy.sh tailscale` (sans rebuild) ou après le switch de `deploy.sh host`.
  `verify` bloque si la clé est installée et que `tailscaled` n'est pas actif ou
  que `BackendState != Running` ; sans clé, il ignore Tailscale. Le nom
  Tailscale/MagicDNS est `nixlab` (`--hostname=nixlab` dans `extraUpFlags` et
  `extraSetFlags` ; `tailscaled-set.service` le réapplique à chaud, y compris à
  un appareil déjà `Running`). L'adresse IPv4 `100.64.2.254` **ne peut pas être
  fixée depuis l'hôte** : Tailscale attribue l'adresse et seul un
  administrateur du tailnet peut la changer dans la console (IP pool, beta).
  `deploy.sh` et `verify` avertissent si l'adresse réelle diffère, sans bloquer.
  Tailscale SSH est activé (`--ssh` dans `extraUpFlags` et `extraSetFlags`) :
  l'OpenSSH par clés reste en place pour le LAN, mais le port 22 de l'IP
  Tailscale reçu depuis le tailnet est intercepté par Tailscale, qui authentifie
  par identité selon la politique ACL (`ssh`, `users: ["admin"]` pour limiter à
  `admin`). Sans règle ACL adaptée, les connexions Tailscale SSH sont refusées ;
  la policy par défaut (non modifiée) autorise en check mode les appareils
  personnels pour root et non-root.
  Accès tailnet aux services : ports 22/80/443/8443 déjà ouverts et Caddy
  `@admin` couvre `100.64.0.0/10`.

### Sauvegardes et PCA/PRA

- **Périmètre sauvegardé** : uniquement le volume `nixlab-vaultwarden`
  (`/var/lib/vaultwarden` : base SQLite, attachments, clés RSA, sends…). Le rootfs
  de `vault-01` et l'image sont reconstructibles depuis le dépôt ; `ADMIN_TOKEN`
  (`~/.config/nixlab/vaultwarden.env`) est hors volume et doit être escrowé.
- **Snapshot froid horaire local** : `nixlab-vault-snapshot.timer` (horaire) →
  `scripts/backup.sh snapshot` arrête `vaultwarden` dans `vault-01`, `sync`, crée
  le snapshot Btrfs COW `nixlab-hourly-<UTC>` du volume, redémarre le service
  (trap systématique), vérifie son activité puis purge les snapshots préfixés
  au-delà de `nixlab.backup.localKeep` (168 max) ou plus vieux que `localKeep`
  heures (7 j). Fenêtre froide attendue : quelques secondes (≪ 2 min). Les
  snapshots manuels sans le préfixe sont préservés.
- **Export full quotidien hors site** : `nixlab-vault-export.timer` (quotidien,
  `nixlab.backup.dailySchedule` = 02:15 Europe/Paris) → `scripts/backup.sh
  export-daily` exporte le dernier snapshot (`incus storage volume snapshot
  export`) après garde de fraîcheur (refus au-delà de
  `nixlab.backup.maxSnapshotAgeSeconds`, 2 h) et préflight `rclone mkdir`,
  compresse (`zstd`), chiffre avec `age --recipients-file` sur
  `/etc/nixlab/age-recipient.pub` (clé **publique** SSH de l'opérateur ou `age1…`
  par ligne, hors dépôt) puis envoie l'archive full autonome par `rclone`
  (cible classique : `nixlab-vaultwarden-full-<AAAAMMJJ>.tar.zst.age` +
  `.sha256`, `.part` puis renommage) vers chaque cible active de `/etc/nixlab/backup.conf`
  (INI : bloc `[nom]` non commenté = rclone + `path` + `day` facultatif (1 par
  défaut) ; `#` ignorés ; ex.
  `[lan]` SMB3 day=7, `[kdrive]` WebDAV Infomaniak commenté par défaut
  (`url = https://<IDkDrive>.connect.kdrive.infomaniak.com`, `vendor = other`,
  `user` = e-mail du compte, `pass` = mot de passe d'application — code
  d'application — à générer dans le Manager Infomaniak) ; ajouter/modifier/
  supprimer = éditer `~/.config/nixlab/backup.conf` puis `deploy.sh host`,
  `pass` en clair obscurci par `rclone obscure`). Chaque cible est tentée
  indépendamment. Une cible kDrive Infomaniak (`type = kdrive`, ou URL WebDAV
  `https://<IDkDrive>.connect.kdrive.infomaniak.com`) est reconnue
  automatiquement comme cible à versionning serveur : elle reçoit
  toujours `nixlab-vaultwarden-full-latest.tar.zst.age` + `.sha256`, donc le
  même fichier est écrasé à chaque export par un `rclone copyto` direct (pas
  de `.part` + `moveto`, qui peut supprimer la destination côté backend
  kDrive) et kDrive conserve les versions. Avant l'écrasement, le script retire
  le `.sha256` stable puis le renvoie après l'archive : si ce nouvel envoi
  échoue, le checksum absent fait échouer `check-remote` et `restore-archive`
  au lieu de valider la nouvelle archive avec l'ancienne somme. Le script ne
  purge jamais cette cible et y ignore `day` (facultatif, 1 par défaut).
  Les autres cibles gardent `.part` + renommage, les noms datés et la purge de
  rétention `day` après upload OK, limitée aux seuls noms datés
  `${FULL_PREFIX}-<date>.tar.zst.age` (un `-latest` résiduel est ignoré et
  n'est pas choisi par `restore-archive` sur une cible classique).
  Derniers succès dans `/var/lib/nixlab/backup-state.env` (état non secret,
  atomique).
- **Restauration** : `nixlab-vault-backup drill [snapshot]` (non destructif :
  export, extraction, `PRAGMA integrity_check` SQLite, clés RSA) et
  `restore <snapshot>` (explicite : arrêt de `vault-01`, `incus storage volume
  snapshot restore`, redémarrage, vérif HTTP) ; aucun rollback automatique.
  Hors site : `restore-archive <cible|fichier> [<clé-privée-SSH|age>]
  [<dossier-sortie>]` (`<cible>` = nom de `backup.conf`) télécharge, vérifie
  `sha256sum -c`, déchiffre `age`, décompresse `zstd`, extrait et contrôle SQLite
  (clé privée jamais stockée sur l'hôte : argument ou `NIXLAB_AGE_IDENTITY_FILE`) ;
  réinjecter via `incus storage volume import` (ou extraction dans le volume).
  PRA hôte perdu : reconstruire depuis le dépôt (`bootstrap-*`, `deploy.sh host
  image instances secrets configs`), restaurer la dernière archive hors site,
  puis `./scripts/deploy.sh verify`.
- **Escrow obligatoire hors hôte** : clé privée SSH de l'opérateur (ou clé age
  dédiée) — une seule clé privée contrôle l'accès SSH et le déchiffrement des
  archives — et `ADMIN_TOKEN` dans le gestionnaire de mots de passe ; sans eux,
  le PRA est impossible.
- **RPO/RTO indicatifs** : RPO ≤ 1 h (snapshot horaire) ; RTO local quelques
  minutes ; RTO perte d'hôte ≈ reconstruction dépôt + restauration archive
  (cible ~1–2 h, à mesurer lors du drill).

### Santé et contrôles périodiques

- **Sondes partagées** : `scripts/health.sh` définit les contrôles utilisés à la
  fois par `deploy.sh verify` (validation au déploiement / après changement) et
  par le paquet `nixlab-health` (`hosts/homelab-01/health.nix`, CLI installée
  dans `environment.systemPackages`, constantes `cfg.*` injectées par le wrapper,
  sans `nix eval` au runtime). Aucune valeur de seuil n'est recopiée dans les
  scripts : elles viennent de `nixlab.health.*`.
- **Contrôle léger** (`nixlab-health`, `nixlab-health.timer` toutes les 15 min
  par défaut, `nixlab.health.schedule` = `*:3/15` — décalé à :03/:18/:33/:48
  pour ne jamais croiser la fenêtre froide du snapshot horaire de :00, sans
  rattrapage au boot) : état systemd de `vault-01` = `running`, `vaultwarden` et
  `caddy` actifs, Tailscale s'il est configuré ; `incusd` n'écoute que sur le
  loopback (`ss -ltnp`, sockets du seul processus `incusd`, Caddy partage le
  port 8443 sur `hostLanIp`) et l'UI Incus renvoie `403` depuis `vault-01`
  (test réel dans le conteneur, `curl --resolve`, TLS public validé) ; Vaultwarden
  répond en direct et via Caddy sur `/` et sur la sonde applicative `/alive`
  (qui exerce la base SQLite), UI Incus `200` via Caddy (TLS validé sans `-k`),
  redirection `301` de `http://HOST_LAN_IP/` avec destination conforme à l'URL
  HTTPS publique de Vaultwarden, négatif `HOST_LAN_IP:8222` refusé, certificats
  publics contrôlés en expiration ; capacité du système de fichiers hôte (`/`)
  et du pool `/var/lib/incus/storage-pools/<pool>` (`df`, seuils
  `diskWarnPercent`/`diskCriticalPercent`) ; tâches planifiées (minuteries
  actives, déclenchements récents, contrôle approfondi déjà réussi, watchdog
  actif et récent) ; sauvegardes (fraîcheur snapshot/cibles, absence prolongée).
- **Sérialisation (verrou `flock`)** : un verrou exclusif unique est pris sur
  `/var/lib/nixlab/health.lock` (fichier vide 0644 root:root créé par tmpfiles,
  jamais remplacé, fd ouvert en lecture seule — `flock(2)` Linux accepte le
  verrou exclusif ; `admin` le lit sans sudo). Il est partagé par
  `nixlab-health` (léger, `--deep`, manuel) et `deploy.sh verify`. Une
  invocation de `nixlab-health` qui trouve le verrou déjà tenu (timer léger
  pendant un `--deep`, deux manuels, contrôle pendant `verify`) est **ignorée
  sans échec** (code 0, message journalisé) : le contrôle en cours fait déjà
  autorité. `deploy.sh verify` tente d'abord le verrou sans attendre, puis
  attend jusqu'à `NIXLAB_HEALTH_VERIFY_LOCK_WAIT` secondes (30 par défaut) ;
  s'il reste tenu il échoue avec un message explicite plutôt que de sonder en
  parallèle. Toute mutation de `health-state.env` a lieu sous ce verrou (qui
  couvre aussi la libération par fin de processus ou `health_lock_release`) ;
  l'écriture atomique tmp+`mv` reste la protection contre une coupure. Le
  créneau 03:37 n'est plus la garantie de non-collision : il reste une marge
  après l'export de 02:15, le verrou assure la sérialisation réelle.
- **Grâce « jamais sauvegardé »** : une sauvegarde jamais observée avec succès
  (snapshot local, cible active, ou aucune cible déclarée) n'est plus un simple
  avertissement permanent. `scripts/health.sh` mémorise la première observation
  d'absence dans `/var/lib/nixlab/health-state.env` (0644 root:root, non secret,
  création tmpfiles, écriture atomique). Tant que l'âge de l'absence reste
  ≤ au seuil correspondant (`maxSnapshotAgeSeconds` pour le snapshot,
  `maxArchiveAgeSeconds` pour une cible ou l'absence de cible), la sonde
  l'indique sans bloquer ; au-delà, elle échoue (`die`) tant qu'aucun succès
  n'est enregistré. Une clé réussie efface le marqueur correspondant.
- **Contrôle approfondi hebdomadaire** (`nixlab-health --deep`,
  `nixlab-health-deep.timer`, défaut dimanche 03:37 heure locale, `Persistent`,
  après l'export de 02:15 et hors ticks légers) : exécute d'abord le contrôle léger, puis
  `nixlab-vault-backup drill` (export non destructif du dernier snapshot,
  `PRAGMA integrity_check` SQLite) et `nixlab-vault-backup check-remote`
  (présence et format de la dernière archive enregistrée + de son `.sha256`
  sur chaque cible ; **aucun téléchargement** de l'archive, donc ne prouve pas
  l'intégrité du contenu distant ni ne remplace un `restore-archive` avec la
  clé privée de l'opérateur).
- **Tâches planifiées et surveillance mutuelle** : `scripts/watchdog.sh` est
  empaqueté en `nixlab-schedule-watchdog` (`hosts/homelab-01/watchdog.nix`) et
  planifié toutes les 5 min (`nixlab-schedule-watchdog.timer`, `*:2/5`,
  `Persistent=false`, décalé des ticks de santé). Il vérifie pour les 4
  minuteries (`nixlab-health`, `nixlab-health-deep`, `nixlab-vault-snapshot`,
  `nixlab-vault-export`) : `ActiveState` active/waiting et âge de la dernière
  activité (`LastTriggerUSec`, ou `ActiveEnterTimestamp` tant qu'aucun
  déclenchement n'a eu lieu) ≤ `MAX_LIGHT_AGE` (2700 s), `MAX_DEEP_AGE`
  (648000 s), `MAX_SNAPSHOT_AGE` (7200 s) et `MAX_ARCHIVE_AGE` (93600 s) ; les
  seuils viennent de `nixlab.health.*` / `nixlab.backup.*`. Toute anomalie est
  journalisée `[watchdog] AVERTISSEMENT : …` et le service échoue → `OnFailure`
  → `nixlab-event-trap@` publie un fait `unit.failed` (détail = ces lignes) ;
  en cas de succès, il publie le fait silencieux `watchdog.ok`. En retour, le contrôle
  léger exige que `nixlab-schedule-watchdog.timer` soit actif et déclenché
  depuis ≤ `watchdogMaxAgeSeconds` (1200 s, soit 4 ticks de 5 min) ; une
  minuterie de santé ou de surveillance arrêtée est ainsi détectée par l'autre
  (si les deux sont arrêtées ou si l'hôte est hors service, aucune alerte
  locale n'est possible). Le contrôle léger vérifie aussi la fraîcheur de
  `nixlab-health.timer` (≤ `lightMaxAgeSeconds`, 2700 s) et de
  `nixlab-health-deep.timer` (≤ `deepMaxAgeSeconds`, 648000 s), ainsi que
  l'existence d'un contrôle approfondi terminé sans échec récent :
  `LAST_DEEP_OK_EPOCH` est enregistré dans `/var/lib/nixlab/health-state.env`
  après tout `--deep` arrivé au bout (code 0 **ou** 2 avertissements) ; tant
  qu'aucun succès n'est enregistré, la grâce
  `MISSING_DEEP_OK_SINCE` (même seuil) laisse passer puis échoue. Les succès
  des sauvegardes restent contrôlés par leur état (`LAST_SNAPSHOT_EPOCH`,
  `LAST_EXPORT_*`) ; `verify` exécute aussi ces contrôles de tâches planifiées.
- **Codes de retour** : `nixlab-health` renvoie 0 (OK), 1 (échec bloquant via
  `die`) ou 2 (avertissements : seuil disque d'avertissement, certificat
  proche de l'expiration) ; 0 aussi si le verrou est déjà tenu (contrôle
  ignoré volontairement) ; systemd marque le service en échec pour 1 comme
  pour 2, le journal donne le détail (`journalctl -u nixlab-health` ou
  `-u nixlab-health-deep`). Un `nixlab-health-deep.service` en `exit-code 2`
  (avertissement) n'est **pas** un échec pour le contrôle léger : il est
  ignoré comme échec bloquant (l'alerte dédiée du deep est émise par son
  `OnFailure`, et les seuils restent contrôlés à chaque tick léger). Sans cette
  distinction, un avertissement disque faisait échouer tous les ticks légers
  pendant une semaine. `deploy.sh verify` partage les mêmes sondes et
  reste bloquant sur les échecs ; les avertissements n'y échouent pas le
  déploiement. Les unités ne sont pas activées par `deploy.sh host` au-delà de
  ce que fait `nixos-rebuild switch` (timers `wantedBy = timers.target`).
- **Journal d'événements, assistant IA et Telegram** :
  le journal `/var/lib/nixlab-events` (`nixlab.events.dir`, 2775 root:nixlab-events,
  setgid, faits 0644 : données non secrètes lisibles par le conteneur assistant
  sous UID décalé) est le pivot entre producteurs et assistant. Structure :
  `inbox/` (faits publiés, un fichier JSON immuable par fait, écriture
  atomique tmp+`mv`), `archive/AAAA/MM/` (faits traités, rétention
  `nixlab.events.archiveDays`, 30 j) et `dead-letter/` (événements invalides).
  Un fait contient `schema` (1), `id`, `ts`, `host`, `kind`, `source`, `result`,
  `exec_status`, `unit_state`, `unit_file_state`, `triggered_by`, `causes`
  (au plus deux lignes utiles, 220 caractères max, jamais de secret ni de
  journal brut). Le dossier est monté **en lecture seule** dans `assistant-01`
  (device Incus `events`, `readonly=true`).
  - **Producteurs** : `nixlab-event` (`scripts/event.sh`,
    `hosts/homelab-01/events.nix`). `nixlab-event-trap@.service` (oneshot
    sandboxé DynamicUser, groupe `nixlab-events` + `systemd-journal`, écriture
    limitée à `inbox/`) est déclenché par `OnFailure=nixlab-event-trap@%n.service`
    des quatre services planifiés (`nixlab-health`, `nixlab-health-deep`,
    `nixlab-vault-snapshot`, `nixlab-vault-export`), de leurs quatre minuteries
    et de `nixlab-schedule-watchdog.service` ; il publie `unit.failed` avec
    `Result`, `ExecMainStatus`, `ActiveState`, `UnitFileState`, `TriggeredBy`
    et les causes du journal de l'invocation en échec (code santé 2 inclus).
    Les succès de santé/watchdog publient `health.ok`, `deep.ok` ou
    `watchdog.ok` (publication non bloquante, journalisée en cas d'échec) ;
    `nixlab-event publish <kind> <source> [cause…]` permet toute publication
    explicite. Un échec de publication n'a pas de `OnFailure=` (pas de boucle).
  - **Archiveur** : `nixlab-event-relay.service` (`scripts/event-relay.sh`,
    longue durée, DynamicUser, aucun réseau, aucun secret, aucun accès au
    journal). Il scanne `inbox/` toutes les 2 s (pas d'inotify), valide le
    JSON (invalide → `dead-letter/`) et archive **tous** les faits valides
    dans `archive/AAAA/MM/`. Il ne notifie plus : la politique appartient à
    l'assistant.
  - **Assistant IA `assistant-01`** : instance Incus minimale (config
    `containers/assistant/configuration.nix`, `nixosConfigurations.assistant-01`)
    exécutant `nixlab-assistant.service` (`scripts/assistant.sh`) sous
    l'utilisateur `assistant`. Un seul processus longue durée :
    - **Telegram entrant** : `getUpdates` en long polling (5 s), filtre strict
      `TELEGRAM_CHAT_ID`, file séquentielle, offset persistant
      `/var/lib/nixlab-assistant/state/telegram-offset` ; un message = un appel
      `dsh --profile headless --json --approval-policy never --permission-mode danger-full-access`
      avec reprise de session (`state/session-id`, workspace fixe
      `/var/lib/nixlab-assistant/workspace`). Chaque appel, y compris une session
      reprise, dispose ainsi du sandbox DSH `danger-full-access` (opérations hors
      du workspace autorisées par défaut), et le service exporte
      `DSH_PERMISSION_MODE=danger-full-access` pour les nouvelles sessions DSH
      (sous-agents compris). Le service systemd reste confiné à
      `/var/lib/nixlab-assistant` par `ProtectSystem=strict`/`ReadWritePaths` et
      l'utilisateur `assistant`. Timeout par défaut d'un appel DSH : 900 s
      (`NIXLAB_ASSISTANT_DSH_TIMEOUT`).
      Pendant la génération, l'assistant envoie `sendChatAction` `typing`
      (immédiatement puis toutes les 4 s, `NIXLAB_ASSISTANT_TYPING_INTERVAL`),
      pour les réponses comme pour les alertes d'événements ; l'indicateur
      s'arrête quand la réponse finale est envoyée.
      Réponse finale découpée ≤ 3 500 unités UTF-16 et envoyée via `sendMessage`.
      Échec DSH → réponse d'erreur à l'utilisateur, détail seulement dans le
      journal.
    - **Événements sortants** : surveille `archive/` (lecture seule, curseur
      `state/event-cursor`, pas de rejeu du passé au premier démarrage).
      **Par défaut, seuls les avertissements et erreurs sont notifiés** :
      kinds `*.failed`, `*.warning`, `*.warn`, `*.error`, `*.critical`
      (`unit.failed` couvre les codes 1 et 2). Les `*.ok` (`health.ok`,
      `deep.ok`, `watchdog.ok`) restent silencieux mais sont lisibles par l'IA
      comme contexte. Chaque événement notifiable déclenche un prompt DSH
      (même session que la conversation) et un message Telegram rédigé par
      l'IA. Cooldown par source `nixlab.notify.cooldownSeconds` (21600 s = 6 h,
      fichiers `state/cooldowns/<source>`), enregistré après envoi réussi ;
      échec → nouvel essai au tour suivant, abandon après 3 tentatives
      (`state/event-attempts/<id>`).
    - **Modèle** : DSH `0.3.0-rc.4`, profil `headless`, fournisseur OpenCode Go
      (`api: openai-completions`, `baseURL:
      https://opencode.ai/inference/go/openai/v1`), modèle
      **`beam-contributor`**, configuration livrée par
      `etc/nixlab/assistant/cordis.patch.yml` (copiée dans `DSH_HOME`).
      **Thinking effort désactivé** : le modèle est déclaré sans raisonnement
      (`reasoningEfforts: false`, sans `reasoning` de route) ; DSH n'émet aucun
      jeton de réflexion et répond plus vite (vérifié : 0 événement `thinking`,
      ~3 s au lieu de ~7 s pour un « PONG »).
      Le binaire **Node officiel 24.22.3** (`node-official.nix`, patché pour
      NixOS) est requis : l'addon natif `node-addon-require-builtin` de DSH
      échoue avec les builds Node de nixpkgs. DSH est installé par `npm` dans
      `/var/lib/nixlab-assistant/dsh` au premier démarrage (version épinglée,
      persistant ; raccourci assumé, pas encore un `npmPackage` Nix).
    - **Accès** : l'IA peut lire tout son conteneur (archive d'événements,
      `/etc/nixlab/NixLab-AGENTS.md`, son état) et exécuter des outils dans le
      conteneur ; elle n'a pas accès à l'hôte, à Incus, à Vaultwarden ni aux
      autres secrets. Le jeton Telegram (`TELEGRAM_BOT_TOKEN`) n'est pas
      transmis au processus DSH enfant ; `OPENCODE_GO_API_KEY` l'est (requis
      par DSH). Instructions de rôle et règle de non-divulgation des secrets :
      `containers/assistant/dsh/AGENTS.md` (identité « Qenta »).
    - **PinchTab** : `pinchtab.service` (utilisateur `assistant`) maintient le
      serveur local `pinchtab server` sur `127.0.0.1:9867`. La CLI `pinchtab`
      (wrapper Nix) charge `/var/lib/nixlab-assistant/workspace/pinchtab-config.json`
      et ajoute le Chromium du profil Nix du workspace au PATH. Le binaire Go
      et Chromium sont installés dans le workspace persistant (hors Nix) ; le
      serveur n'est pas publié hors du conteneur.
    - **Secrets** : `/etc/nixlab/assistant.env` (0600 root) dans le conteneur,
      construit par `deploy.sh secrets` à partir de `/etc/nixlab/telegram.env`
      et `/etc/nixlab/opencode-go.key` (source poste/opérateur
      `~/.config/nixlab/opencode-go.key`, installée 0600 par `deploy.sh host`).
      La clé OpenCode Go n'est jamais dans Git ni affichée. Beam Contributor
      étant un modèle externe gratuit, les messages et événements lui sont
      envoyés : ne jamais y inclure de secret ; vérifier les conditions
      OpenCode Go (entraînement/rétention).
  - **Ancien service d'envoi** : `nixlab-notify` (`scripts/notify.sh`,
    `hosts/homelab-01/notify.nix`, socket `/run/nixlab-notify.sock`) reste
    installé et disponible pour `sudo nixlab-notify --test` ou un envoi manuel
    d'événement JSON, mais n'est plus appelé par le relais ni par l'assistant
    (il n'est donc plus le chemin de notification des alertes).
- **Limites connues** : le site IP par CA interne (`tls internal`) n'est
  toujours pas contrôlé ; la joignabilité depuis l'extérieur réel n'est pas
  prouvée depuis l'hôte ; si l'hôte entier est arrêté, aucune sonde ni
  notification Telegram ne peut s'exécuter (aucun ntfy ni sonde externe à ce
  stade). Si `nixlab-health.timer` et `nixlab-schedule-watchdog.timer` sont
  arrêtées simultanément, plus rien ne détecte l'absence des tâches planifiées
  (seule une sonde externe le pourrait). Les notifications Telegram dépendent de la disponibilité de Telegram
  et des relais APNs/FCM ; le cooldown par source peut retarder un rappel
  jusqu'à 6 h après la première alerte. Si le dossier d'événements est
  indisponible ou plein, la publication échoue (journalisée) et l'alerte n'est
  pas délivrée ; si l'archiveur est arrêté, les faits restent dans `inbox/` et
  sont traités à son redémarrage. Si `assistant-01` ou DSH est arrêté, les
  événements sont archivés mais **aucune alerte Telegram n'est envoyée** (pas
  de repli automatique vers `nixlab-notify` en v1) ; au redémarrage, l'assistant
  reprend les faits non encore notifiés selon son curseur. Si Telegram est
  indisponible, l'événement est réessayé (3 tentatives) ; le cooldown est
  appliqué par l'assistant après envoi réussi. `dead-letter/` conserve les JSON
  invalides à inspecter. L'IA n'a pas de rapport de santé live : elle répond à
  partir de l'archive et de la documentation ; l'installation DSH via npm
  suppose l'accès à registry.npmjs.org au premier démarrage.

---

## 5. Composition Nix

`flake.nix` définit quatre configurations (`nixosConfigurations`) :

| Configuration | Rôle | Artefact |
| --- | --- | --- |
| `homelab-01` | Système hôte (Caddy, Incus, SSH, pare-feu) | `system.build.toplevel` |
| `nixlab-base` | Image NixOS minimale, modèle des instances Incus | `system.build.tarball` |
| `vault-01` | Configuration de l'instance Vaultwarden | `system.build.toplevel` |
| `assistant-01` | Assistant IA : DSH (Beam Contributor) + service Telegram, Node officiel patché | `system.build.toplevel` |

- Configurations conteneur = `modules/common.nix` + `modules/container-base.nix`
  + module LXC nixpkgs (`lxc-container.nix`). Le module nixpkgs **Vaultwarden** est
  injecté uniquement dans `vault-01` (au niveau du flake, pas d'`imports` dans la
  config conteneur : `pkgs` n'y est pas accessible sans récursion).
- **Aucun module Incus côté conteneur** : l'agent invité nixpkgs exige des disques
  9p/cdrom réservés aux VM et met le conteneur en boucle de redémarrage. `incusd`
  côté hôte couvre `incus exec`, le transfert de fichiers, les IP et l'arrêt propre.
- `modules/common.nix` = namespace **`nixlab.*`**, source de vérité de toutes les
  constantes (§6). Les configs lisent `cfg.*` (`let cfg = config.nixlab;`) — jamais
  de valeur recopiée.
- `hosts/homelab-01/backup.nix` (importé par `configuration.nix`) empaquette
  `scripts/backup.sh` en CLI `nixlab-vault-backup` (constantes `cfg.*` injectées)
  et déclare les timers systemd de sauvegarde ; `scripts/backup.sh` fonctionne
  aussi en direct depuis le dépôt (source `lab.env` + `lib.sh`).
- `hosts/homelab-01/tailscale.nix` (importé par `configuration.nix`) active
  `services.tailscale` et l'autoconnexion par fichier de clé, sans routing
  features ; il pose `ConditionPathExists` sur `tailscaled-autoconnect.service`
  pour que l'absence de clé soit sans effet.
- `hosts/homelab-01/health.nix` (importé par `configuration.nix`) empaquette
  `scripts/health.sh` en CLI `nixlab-health` (constantes `cfg.*` et seuils
  `cfg.health.*` injectés, dont `MAX_LIGHT_AGE`/`MAX_DEEP_AGE`/`MAX_WATCHDOG_AGE`
  pour les tâches planifiées), ajoute les outils hôtes nécessaires à `verify`
  (`openssl`, `iproute2`, `curl`, `gawk`, `jq`, `util-linux` pour `flock`), et déclare les unités/timers
  `nixlab-health.service` + `.timer` (léger, `cfg.health.schedule`) et
  `nixlab-health-deep.service` + `.timer` (approfondi, `cfg.health.deepSchedule`).
  tmpfiles crée aussi `/var/lib/nixlab/health.lock` (verrou persistant).
  Le contrôle léger vérifie aussi l'activité de `nixlab-event-relay.service`
  et publie `health.ok`/`deep.ok` en cas de succès.
  `scripts/health.sh` fonctionne aussi en direct depuis le dépôt et est sourcé
  par `deploy.sh` pour partager les sondes de `verify`.
- `containers/assistant/configuration.nix` (avec `dsh/cordis.patch.yml`,
  `dsh/AGENTS.md` et `node-official.nix`) déclare `nixlab-assistant.service`,
  l'utilisateur `assistant`, ses répertoires d'état et les modèles DSH ; les
  secrets arrivent par `/etc/nixlab/assistant.env` (deploy.sh secrets) ; le
  montage ro de `/var/lib/nixlab-events` est un device Incus ajouté par
  `deploy.sh instances`.
- `hosts/homelab-01/events.nix` (importé par `configuration.nix`) crée le
  groupe `nixlab-events`, le dossier `/var/lib/nixlab-events` (tmpfiles
  2775 root:nixlab-events : `inbox/`, `archive/`, `dead-letter/`), empaquette
  `scripts/event.sh` en CLI `nixlab-event` et `scripts/event-relay.sh` en CLI
  `nixlab-event-relay` (archiveur), déclare `nixlab-event-trap@.service`
  (oneshot sandboxé sans réseau) et `nixlab-event-relay.service` (longue durée,
  sans réseau ni secret, `Restart=always`). Aucun port publié, aucune route Caddy.
- `hosts/homelab-01/notify.nix` (importé par `configuration.nix`) empaquette
  `scripts/notify.sh` en CLI `nixlab-notify` (sandbox DynamicUser, jeton via
  LoadCredential), déclare `nixlab-notify.socket` (`/run/nixlab-notify.sock`,
  0660 root:nixlab-events, `Accept=yes`) et l'unité template
  `nixlab-notify@.service` (stdin/stdout sur le socket), et pose les
  `OnFailure=nixlab-event-trap@%n.service` des quatre services planifiés, de
  leurs quatre minuteries et du service de surveillance. Aucun autre port
  publié, aucune route Caddy.
- `hosts/homelab-01/watchdog.nix` (importé par `configuration.nix`) empaquette
  `scripts/watchdog.sh` en CLI `nixlab-schedule-watchdog` (seuils
  `cfg.health.*`/`cfg.backup.*` injectés), déclare
  `nixlab-schedule-watchdog.service` + `.timer` (`*:2/5`,
  `Persistent=false`, `AccuracySec=30s`). Aucun port, aucun secret lu.
- `checks` du flake : force l'évaluation complète des trois configurations
  (`nix flake check --impure` attrape les erreurs de syntaxe et les assertions).
  `--impure` est requis (import absolu de `hardware-configuration.nix`, variables
  d'environnement) ; idem pour `nix build` (§12).
- `flake.lock` est **suivi par Git** (épinglage reproductible) ; mise à jour
  volontaire via `nix flake update`.

### Chaîne de dérivation des constantes (Nix → shell)

```text
modules/common.nix (nixlab.*)
  → scripts/facts.nix   (nix eval --raw --impure --file scripts/facts.nix)
  → scripts/lab.env     (affectations shell « : "${VAR:=valeur}" », eval)
  → tous les scripts
```

- Conséquence : **tous les scripts d'exploitation exigent `nix eval`** (échec
  bruyant, aucun fallback codé en dur) — exception : les paquets Nix
  `nixlab-vault-backup`, `nixlab-health`, `nixlab-notify`,
  `nixlab-event`, `nixlab-event-relay` et `nixlab-schedule-watchdog`
  reçoivent les constantes `cfg.*` injectées au
  build par le module hôte, sans `nix eval` à l'exécution. L'évaluation est
  impure car `nixlab.network.hostLanIp` lit
  `NIXLAB_SSH_HOST` depuis l'environnement (`.ssh/connections.conf`).
- `lab.env` charge aussi `.ssh/connections.conf` (paramètres SSH locaux, ignoré
  par Git) ; les variables locales peuvent remplacer les valeurs du flake.
- `facts.nix` émet aussi `SNAPSHOT_PREFIX`, `FULL_PREFIX`, `LOCAL_KEEP`,
  `MAX_SNAPSHOT_AGE`, `MAX_ARCHIVE_AGE` (options `nixlab.backup.*`), ainsi que
  `INCUS_UI_PORT`, `DISK_WARN_PERCENT`, `DISK_CRITICAL_PERCENT`,
  `TLS_WARN_DAYS`, `MAX_LIGHT_AGE`, `MAX_DEEP_AGE`, `MAX_WATCHDOG_AGE` et
  `NOTIFY_COOLDOWN_SECONDS`, `EVENTS_DIR` et `EVENT_ARCHIVE_DAYS`
  (options `nixlab.incusUiPort`/`nixlab.health.*`/`nixlab.events.*`/`nixlab.notify.*`). Les cibles
  distantes, leurs rétentions et la configuration rclone vivent hors dépôt dans
  `/etc/nixlab/backup.conf` (fichier unique d'exploitation).

---

## 6. Constantes centralisées (`modules/common.nix`)

| Option `nixlab.*` | Défaut |
| --- | --- |
| `baseDomain` | `nixlab.qenta.fr` |
| `network.bridge` | `incusbr0` |
| `network.subnet` / `prefixLength` | `10.20.10.0/24` / `24` |
| `network.gateway` | `10.20.10.1` |
| `network.vaultIp` | `10.20.10.20` |
| `network.hostLanIp` | `$NIXLAB_SSH_HOST` (impur, depuis `.ssh/connections.conf`) |
| `instances.vault` | `vault-01` |
| `instances.assistant` | `assistant-01` (assistant IA Incus) |
| `image.alias` | `nixlab-nixos` |
| `image.volume` | `nixlab-vaultwarden` |
| `image.pool` / `poolSize` | `nixlab-btrfs` / `64GiB` |
| `vaultwardenPort` | `8222` (interne, jamais publié) |
| `incusUiPort` | `8443` (écoute `127.0.0.1:8443` du démon, backend Caddy) |
| `vaultPublicPort` / `incusPublicPort` | `443` / `8443` (Caddy sur `hostLanIp` ; site Incus restreint `@admin` hors bridge, `403` sinon) |
| `adminUser` | `admin` |
| `backup.snapshotPrefix` / `backup.fullPrefix` | `nixlab-hourly` / `nixlab-vaultwarden-full` |
| `backup.localKeep` | `168` (7 j × 24 h) |
| `backup.dailySchedule` | `*-*-* 02:15:00` (OnCalendar systemd, heure locale) |
| `backup.maxSnapshotAgeSeconds` / `backup.maxArchiveAgeSeconds` | `7200` (2 h) / `93600` (26 h) |
| `health.schedule` / `health.deepSchedule` | `*:3/15` (toutes les 15 min à :03/:18/:33/:48, hors fenêtre froide du snapshot de :00) / `Sun *-*-* 03:37:00` (dimanche, heure locale) |
| `health.lightMaxAgeSeconds` / `health.deepMaxAgeSeconds` | `2700` (45 min, 3 ticks) / `648000` (7,5 j) : âge maximal toléré de la dernière activité des minuteries de santé |
| `health.watchdogMaxAgeSeconds` | `1200` (20 min, 4 ticks du watchdog de 5 min) |
| `health.diskWarnPercent` / `health.diskCriticalPercent` | `80` / `90` (% d'occupation ; avertissement / bloquant) |
| `health.tlsWarnDays` | `14` (jours restants avant expiration d'un certificat public) |
| `events.dir` / `events.archiveDays` | `/var/lib/nixlab-events` / `30` (rétention des faits archivés) |
| `notify.cooldownSeconds` | `21600` (6 h ; délai minimal entre deux notifications d'événements pour une même source, appliqué par l'assistant) |

Assertions du module : CIDR contenant un point, domaine sans schéma ni sous-domaine,
rétention locale (`localKeep`) et seuils de fraîcheur (`maxSnapshotAgeSeconds`,
`maxArchiveAgeSeconds`) ≥ 1 ; seuils disque dans 1..100 avec
`diskWarnPercent < diskCriticalPercent` ; `tlsWarnDays` ≥ 1 ; `cooldownSeconds`
≥ 0 ; `lightMaxAgeSeconds`, `deepMaxAgeSeconds`, `watchdogMaxAgeSeconds` ≥ 1 ;
`events.dir` chemin absolu et `events.archiveDays` ≥ 1.
Les rétentions par cible distante (`day` dans `backup.conf`, facultatif avec
1 par défaut) sont validées par `scripts/backup.sh` et `setup.ps1`.

---

## 7. Arborescence et responsabilités

```text
flake.nix                          Composition des 4 configurations NixOS
flake.lock                         Épinglage nixpkgs (suivi Git)
modules/common.nix                 Options nixlab.* partagées (source de vérité)
modules/container-base.nix         Socle NixOS des conteneurs (admin SSH, root SSH désactivé, sudo NOPASSWD limité à admin)
hosts/homelab-01/configuration.nix Composition système de l'hôte (admin, Caddy/TLS, pare-feu nftables, SSH clés seules sans root, restriction UI Incus)
hosts/homelab-01/networking.nix    Réseau LAN hôte : NetworkManager en DHCP intégral, aucune IP/passerelle/DNS statique
hosts/homelab-01/incus.nix         Daemon, preseed (bridge, pool, profil), écoute loopback uniquement
hosts/homelab-01/backup.nix        Sauvegardes : timers systemd (snapshot horaire + export full quotidien) et CLI nixlab-vault-backup
hosts/homelab-01/health.nix       Santé : CLI nixlab-health, timers léger (15 min) et approfondi (hebdomadaire), verrou flock, outils hôtes de sonde
hosts/homelab-01/notify.nix       Sortie Telegram : CLI nixlab-notify, socket UNIX Accept=yes, unité sandboxée LoadCredential, hooks OnFailure → trap
hosts/homelab-01/watchdog.nix     Surveillance des tâches planifiées : CLI nixlab-schedule-watchdog, service + timer 5 min, OnFailure → journal d'événements
hosts/homelab-01/events.nix       Journal d'événements : CLI nixlab-event (publication), trap OnFailure, archiveur longue durée, dossier partagé 2775/0644
hosts/homelab-01/tailscale.nix     Tailscale optionnel : client simple, autoconnexion par fichier de clé, sans routing features
containers/base/configuration.nix  Modèle d'image minimal (DHCP)
containers/vaultwarden/configuration.nix  Vaultwarden :8222, réseau statique, nftables (22/8222 depuis la passerelle)
containers/assistant/configuration.nix    Assistant : nixlab-assistant.service (DSH headless + Telegram), pinchtab.service/CLI (Chromium), Node officiel, état persistant
containers/assistant/node-official.nix    Node.js officiel 24.22.3 patché NixOS (addon natif DSH)
containers/assistant/dsh/cordis.patch.yml Provider opencode-go / modèle beam-contributor (sans clé)
containers/assistant/dsh/AGENTS.md        Instructions de rôle de l'agent (identité Qenta)
scripts/facts.nix                  Conversion options flake → affectations shell
scripts/lab.env                    Environnement partagé des scripts (exige nix eval)
scripts/lib.sh                     Helpers : log/log_warn/die/require_cmd/instance_ready/
                                   wait_instance/incus_instance_ip/volume_path/age_pub
scripts/bootstrap-host.sh          Préparation hôte : Nix flakes, clés SSH conteneurs, hardware-configuration.nix généré s'il manque
scripts/build-image.sh             Build tarball → extraction rootfs → import Incus (sudo)
scripts/deploy.sh                  Orchestration : host image instances secrets configs tailscale verify all ; configs = générations vault-01 + assistant-01
scripts/cleanup.sh                 Nettoyage : temporaires, générations NixOS (garde courant + précédent) hôte/vault-01/assistant-01, GC et cache npm de l'assistant, images Incus sans alias/non utilisées
scripts/backup.sh                  CLI nixlab-vault-backup : snapshot froid, export-daily vers cibles déclarées, check-remote, drill, restore, restore-archive, list
scripts/health.sh                  Sondes partagées verify/nixlab-health (services, Incus, endpoints/TLS, capacité, sauvegardes, --deep)
scripts/notify.sh                  Service de sortie : événement JSON stdin → message HTML Telegram (OK/ERR sur stdout, jeton hors argv)
scripts/watchdog.sh                Surveillance des 4 minuteries planifiées (activité et âge) ; échec → unit.failed, succès → watchdog.ok
scripts/event.sh                   Publication de faits JSON dans le journal d'événements (trap systemd, health.ok, watchdog.ok, publish)
scripts/event-relay.sh             Archiveur inbox → archive/dead-letter (sans réseau ni secret ; politique et envoi par l'assistant)
scripts/assistant.sh               Assistant longue durée : Telegram getUpdates/sendMessage, DSH headless persistant, alertes événements (avertissements/erreurs), cooldown
scripts/setup.ps1                  Parcours PowerShell de préparation + déploiement complet (clé publique destinataire, backup.conf, tailscale.authkey, telegram.env optionnels ; normalise en LF tous les fichiers transférés)
scripts/bootstrap-windows.ps1      Bootstrap Windows : clone distant (dirname quoté), clé Ed25519, ajout sûr dans authorized_keys (saut de ligne), alias ssh nixlab
scripts/provision-ssh.sh           Provisionnement des paramètres SSH et de la clé publique
tests/events-journal.sh            Régression locale : publication, trap, archiveur (archive/dead-letter), rendu notify et jeton hors argv
tests/assistant.sh                 Régression locale : amorçage, filtrage chat, session DSH, alertes avertissements/erreurs seuls, cooldown, échec DSH, modèle et absence de secret
tests/backup-kdrive.sh             Régression : nom stable kDrive, versionning serveur sans purge, rétention des autres cibles
tests/cleanup.sh                   Régression : plans et exécution cleanup host/vault-01/assistant-01 avec doublures incus/sudo/nix (à lancer sur l'hôte)
secrets/caddy.env.example          Exemple sans secret du token DNS Caddy
secrets/backup.conf.example        Gabarit INI unique : blocs [nom] (rclone + path + day facultatif, 1 par défaut ; pass en clair ; LAN actif, exemple kDrive WebDAV commenté avec mot de passe d'application)
secrets/tailscale.authkey.example  Gabarit de clé d'authentification Tailscale (le fichier réel secrets/tailscale.authkey est ignoré Git)
secrets/telegram.env.example       Gabarit Telegram : TELEGRAM_BOT_TOKEN et TELEGRAM_CHAT_ID (secrets/telegram.env ignoré Git)
.ssh/connections.conf.example      Modèle des paramètres SSH locaux (ignoré par Git)
quality/                           Dossier local ignoré Git — exclu de l'analyse agent (§2) sauf demande explicite
reference_docs/                    Dossier local ignoré Git — exclu de l'analyse agent (§2) sauf demande explicite
.githooks/pre-commit              Hook : connexions, secrets, LF/whitespace, structure backup.conf, syntaxe Bash/PowerShell/Nix
```

- `hardware-configuration.nix` **hors dépôt** (voir §2) : généré sur l'hôte,
  importé par chemin absolu, jamais copié ni commité ; `bootstrap-host.sh` et
  `deploy.sh host` le génèrent s'il manque, `deploy.sh host` échoue s'il reste
  absent. Hypothèses matérielles : GRUB `/dev/sda`, NAT `ens18`.
- `TRUSTED_PROXIES` est dérivé de `cfg.network.gateway` (plus de valeur recopiée,
  plus de `/24` ni de `127.0.0.1`) ; `SIGNUPS_ALLOWED = true` reste inchangé
  (P0 distinct, voir §11).

---

## 8. Scripts : contrat par étape (`deploy.sh`)

Chaque script d'exploitation source `scripts/lab.env` (relatif à son emplacement)
puis `scripts/lib.sh` ; exceptions : `scripts/backup.sh` et `scripts/health.sh`
acceptent aussi le mode empaqueté par Nix (`backup.nix`/`health.nix` injectent
`cfg.*` en variables d'environnement et sourcent `lib.sh` avant eux — aucune
valeur recopiée) ; `deploy.sh` source `health.sh` après `lab.env`/`lib.sh` pour
partager les sondes de `verify`. Ordre sûr
de `all` : **`host → image → instances → secrets → configs → verify`** (secrets
*avant* configs : l'`EnvironmentFile` sans « - » ferait échouer le boot du service
si l'env était absent). `host` gère aussi Tailscale s'il est configuré ; `all`
n'ajoute pas d'étape séparée.

| Étape | Effet | Préconditions |
| --- | --- | --- |
| `host` | Vérifie `/etc/nixos/hardware-configuration.nix` et le génère via `nixos-generate-config` s'il manque (jamais copié dans le dépôt ; échec s'il reste absent), applique la config NixOS de l'hôte (`nixos-rebuild` : SSH, pare-feu nftables, Caddy/TLS, Incus, Tailscale, notifications Telegram), installe `/etc/nixlab/caddy.env` (0600), `/etc/nixlab/age-recipient.pub` (0644, clé **publique** SSH de l'opérateur depuis `~/.config/nixlab/backup-recipient.pub` ou `NIXLAB_OPERATOR_PUBLIC_KEY_FILE`), `/etc/nixlab/backup.conf` (0640 root:wheel, cibles + rclone) s'il existe, `/etc/nixlab/tailscale.authkey` (0600 root, clé brute sur une ligne) s'il existe et `/etc/nixlab/telegram.env` (0600 root, atomique, jeton BotFather + chat_id validés) s'il existe, depuis `~/.config/nixlab/`. Si la clé Tailscale est présente, démarre `tailscaled`, `tailscaled-autoconnect.service` et `tailscaled-set.service` (nom `nixlab`, Tailscale SSH `--ssh`), puis exige `BackendState=Running` (bloquant, attente 120 s max) et avertit si l'IPv4 Tailscale diffère de `100.64.2.254` ; sans clé, ne touche pas à Tailscale | `nixos-generate-config` et `nixos-rebuild` sur l'hôte ; `secrets/caddy.env` présent sur le poste ; sudo via tty ; fichiers de sauvegarde, clé Tailscale et `telegram.env` optionnels |
| `image` | Build tarball de `nixlab-base` (qui inclut `modules/container-base.nix`), compare SHA-256 avec l'image Incus, extrait `rootfs/` + import si changé | Nix sur l'hôte ; import = euid root (sudo) |
| `instances` | Crée `vault-01` + volume `nixlab-vaultwarden` monté sur `/var/lib/vaultwarden` ; crée `assistant-01` depuis `nixlab-nixos`, rend le journal lisible (2775/0644), monte `/var/lib/nixlab-events` en lecture seule (device `events`, `readonly=true`), limites 1 GiB / 1 CPU | Image `nixlab-nixos` importée |
| `secrets` | Génère `ADMIN_TOKEN` aléatoire sur l'hôte (`~/.config/nixlab/vaultwarden.env`, 0600) et le pousse dans `vault-01` ; construit `/etc/nixlab/assistant.env` (bot Telegram + clé OpenCode Go) et le pousse dans `assistant-01` (0600 root) | Instances démarrées ; `/etc/nixlab/telegram.env` et `/etc/nixlab/opencode-go.key` présents sur l'hôte |
| `configs` | Build toplevel `vault-01` et `assistant-01` (`nix build --impure`), `nix copy` de chaque clôture par SSH **via `admin`** (`ssh://admin@ip`, `NIX_SSHOPTS` fournit clé + port ; root SSH retiré), puis dans chaque conteneur `nix-env --profile /nix/var/nix/profiles/system --set "$toplevel"` (chaque déploiement = nouvelle génération de rollback), puis `switch-to-configuration` | Clés SSH conteneurs en place ; `admin` dans `trusted-users` ; secrets déjà distribués |
| `tailscale` | Installe `/etc/nixlab/tailscale.authkey` depuis `~/.config/nixlab/tailscale.authkey` si fournie (validation + 0600, écriture atomique), puis démarre `tailscaled`, `tailscaled-autoconnect.service` et `tailscaled-set.service` **sans rebuild**, attend `BackendState=Running` (120 s max, bloquant), applique le nom `nixlab` et active Tailscale SSH (`--ssh`) ; avertit si l'IPv4 Tailscale diffère de `100.64.2.254`. Ne touche ni aux conteneurs ni aux autres services. Sans clé (source ou `/etc`) : échec avec consigne | Configuration hôte déjà déployée (module `tailscale.nix`, unités `tailscaled-autoconnect.service` et `tailscaled-set.service` présentes) ; clé Tailscale sur l'hôte ou dans `~/.config/nixlab/` ; `jq` ; sudo via tty |
| `verify` | Prend d'abord le verrou `flock` partagé `/var/lib/nixlab/health.lock` (attente max 30 s via `NIXLAB_HEALTH_VERIFY_LOCK_WAIT`, échec clair s'il reste tenu), puis contrôles **bloquants** (sondes partagées `scripts/health.sh`) : état systemd `vault-01` = `running`, `vaultwarden` et `caddy` actifs, Vaultwarden joignable en direct et via Caddy sur `/` et sur la sonde applicative `/alive`, TLS public validé **sans `-k`** (vault + incus), UI Incus `200` via Caddy, redirection HTTP 80→HTTPS = `301` **avec destination conforme** à l'URL HTTPS publique de Vaultwarden, négatif `HOST_LAN_IP:8222` refusé, `incusd` n'écoute que sur le loopback (`ss -ltnp`, processus `incusd`) et l'UI Incus renvoie `403` depuis `vault-01` (source réelle du bridge, `curl --resolve`, TLS public validé), capacité `/` et pool Incus sous `diskWarnPercent`/`diskCriticalPercent` (dépassement du seuil critique = échec, seuil d'avertissement = `log_warn` non bloquant), **Tailscale si `/etc/nixlab/tailscale.authkey` est installé** (`tailscaled` actif et `BackendState=Running`, sinon ignoré ; avertit si l'IPv4 Tailscale diffère de `100.64.2.254`), tâches planifiées (minuteries actives et récentes, watchdog actif et récent, dernier contrôle approfondi réussi ou dans sa grâce), sauvegardes (fraîcheur snapshot ≤ `maxSnapshotAgeSeconds` et de chaque cible active ≤ `maxArchiveAgeSeconds` via `/var/lib/nixlab/backup-state.env` ; absence jamais observée : simple information pendant la grâce `maxSnapshotAgeSeconds`/`maxArchiveAgeSeconds` mémorisée dans `/var/lib/nixlab/health-state.env`, puis **échec bloquant** au-delà ; aucune cible active = même règle de grâce puis échec), certificats publics proches de l'expiration (< `tlsWarnDays`) signalés en avertissement non bloquant ; libère le verrou, liste des snapshots. Site IP interne (CA locale) **non** contrôlé ; drill et archives distantes réservés au contrôle hebdomadaire `nixlab-health --deep` | Déploiement effectué ; DNS public et certificats ACME valides ; Tailscale connecté s'il est configuré ; aucun autre contrôle de santé ne doit détenir le verrou plus de 30 s (sinon réessayer) |
| `all` | Les six étapes dans l'ordre (`host` inclut Tailscale s'il est configuré) | Réservé à l'installation / déploiement complet |

- `build-image.sh` n'a pas besoin d'être lancé séparément avant `all`.
- Comportement idempotent visé : seconde exécution sans effet destructeur ;
  l'étape `image` saute extraction/import si le SHA-256 du tarball est inchangé.
  Même logique de réutilisation pour le volume, le device `data` et les secrets
  déjà présents ; le cache/store Nix évite de reconstruire l'identique.
- **Rebuild optimisé, scopé et atomique** : toujours cibler l'étape la plus
  étroite qui couvre le changement (`configs` pour une modification applicative,
  etc.) plutôt que `all` ; ne jamais reconstruire l'inchangé. Les fichiers
  critiques (secrets, `authorized_keys`) sont écrits via fichier temporaire puis
  `mv` atomique.
- **Pas de rollback automatique ; générations de secours** : aucune annulation
  dans le code ; `deploy.sh configs` enregistre une génération `vault-01` et
  `cleanup.sh` garde toujours courant + précédent (hôte avec entrée GRUB,
  `vault-01`) pour un rollback manuel. Pour réinitialiser un état, effectuer
  l'opération destructive sur l'hôte (supprimer l'image, l'instance, le volume
  ou le fichier d'état concerné), puis reconstruire depuis le dépôt avec l'étape
  `deploy.sh` adaptée.
- Incus attend un **répertoire** extrait `rootfs/`, pas un fichier nommé `rootfs`.

### Assistant IA (`assistant-01`, `scripts/assistant.sh`)

Instance dédiée créée par `deploy.sh instances` ; configuration
`containers/assistant/configuration.nix` + `node-official.nix` (Node officiel
24.22.3 patché NixOS pour l'addon natif DSH). `nixlab-assistant.service`
(utilisateur `assistant`, `ProtectSystem=strict`, écriture limitée à
`/var/lib/nixlab-assistant`) :

- démarre en installant DSH `0.3.0-rc.4` par `npm` dans
  `/var/lib/nixlab-assistant/dsh` s'il manque (première fois ~3 min, ~830 Mo) ;
- copie les modèles Nix `/etc/nixlab/assistant/{cordis.patch.yml,AGENTS.md}`
  dans `DSH_HOME=/var/lib/nixlab-assistant/dsh-home` ;
- interroge Telegram (`getUpdates`, long polling 5 s), traite uniquement le chat
  `TELEGRAM_CHAT_ID`, appelle DSH en headless par message (session persistante
  `state/session-id`, timeout 900 s par défaut, mode de permission
  `danger-full-access` à chaque appel et `DSH_PERMISSION_MODE=danger-full-access`
  pour les nouvelles sessions/sous-agents, y compris hors workspace), envoie la
  réponse finale découpée ≤ 3 500 unités ;
- notifie les événements notifiables (`*.failed`, `*.warning`, `*.warn`,
  `*.error`, `*.critical`) détectés dans l'archive montée ro, avec cooldown par
  source dans `state/cooldowns/` (6 h) et 3 tentatives max par fait ; les
  `*.ok` ne sont jamais poussés par défaut ;
- le jeton Telegram n'est pas transmis au processus DSH enfant ;
  `OPENCODE_GO_API_KEY` l'est (exigé par DSH). L'IA lit tout le conteneur
  (archive, `/etc/nixlab/NixLab-AGENTS.md`, état) mais rien de l'hôte.
- `pinchtab` (CLI + `pinchtab.service`, utilisateur `assistant`) est disponible
  pour DSH : wrapper Nix sur `/run/current-system/sw/bin/pinchtab`, configuration
  `.../pinchtab-config.json`, Chromium du profil Nix du workspace. Le serveur
  écoute uniquement `127.0.0.1:9867` (aucun port publié).

Diagnostic : `sudo incus exec assistant-01 -- journalctl -u nixlab-assistant -n 80`
(ne pas afficher les secrets), `sudo incus exec assistant-01 -- systemctl status
nixlab-assistant`, `sudo incus exec assistant-01 -- systemctl status pinchtab`,
`sudo incus exec assistant-01 -- ls /var/lib/nixlab-assistant/state`.
Tests locaux : `bash tests/assistant.sh` (doublures DSH/curl, aucun envoi réel)
et `bash tests/events-journal.sh` ; sur l'hôte, `python3` est requis par le test
assistant (ex. `nix shell nixpkgs#python3 --command bash tests/assistant.sh`).
`deploy.sh verify` vérifie le service actif, la lisibilité de l'archive et le
montage `readonly=true`. Première installation DSH : ~3 min et ~1 GiB disque ;
`limits.memory=1GiB` suffit (pic mesuré ~935 Mo pendant npm).

### Nettoyage (`scripts/cleanup.sh`)

`scripts/cleanup.sh` (hôte, comme `deploy.sh` : admin, sudo interne ;
`lab.env` + `lib.sh`) est séparé du déploiement : `--dry-run`/`-n` = plan sans
modification, `--help`/`-h` = aide, aucun argument = nettoyage réel. Il ne touche
jamais aux secrets/configs (`/etc/nixlab`, `~/.config/nixlab`), au volume
`nixlab-vaultwarden`, aux snapshots/backups locaux ou distants, aux instances
Incus (configuration), à `/etc/nixos/hardware-configuration.nix`, à l'état ou au
workspace de l'assistant, à son installation DSH, ni au `/nix/store` hors GC.

- **Générations NixOS** : hôte (`/nix/var/nix/profiles/system`), `vault-01` et
  `assistant-01` (même profil dans chaque conteneur) → garde la courante + la
  précédente (plus grand numéro < courante), ne supprime jamais une génération >
  courante (cas rollback) ; en état normal, il ne reste donc que courante +
  précédente. Purge des autres par `nix-env --delete-generations`, puis
  `switch-to-configuration boot` (menu GRUB hôte, si des générations hôte sont
  supprimées) et `nix store gc` (hôte et chaque conteneur disponible). Si le
  profil d'un conteneur diffère de `/run/current-system`, la courante y est
  d'abord enregistrée (`nix-env --profile … --set`) ; instance absente/arrêtée
  ou `/run/current-system` illisible → profil et store du conteneur non nettoyés
  (avertissement).
- **Cache npm de l'assistant** : purge `.../_cacache` et `.../_logs` sous
  `/var/lib/nixlab-assistant/.npm` dans `assistant-01` ; caches régénérables,
  supprimés seulement s'ils existent. `dsh/`, `dsh-home/`, `state/` et
  `workspace/` (dont son profil Nix Chromium/Pinchtab) sont conservés.
- **Temporaires** : `$REPO_DIR/.cache` (rootfs/archive extraits), liens
  `result`/`result-*` du dépôt, `$HOME/.cache/nix`, `/tmp/nixlab-*`, images Incus
  sans alias ET non référencées par une instance (`volatile.base_image`) ; images
  avec alias (ex. `nixlab-nixos`) ou utilisées par une instance conservées.

### Sauvegardes hors déploiement (`scripts/backup.sh`)

`scripts/backup.sh` (nom système `nixlab-vault-backup` une fois empaqueté par
`hosts/homelab-01/backup.nix`) est le seul point d'entrée des sauvegardes ; il
n'ajoute aucune étape à `deploy.sh` (unités/timers installés par `host`).
Sous-commandes : `snapshot`, `list`, `export-daily`, `check-remote`, `drill [snapshot]`,
`restore <snapshot>`, `restore-archive <cible|fichier> [clé-SSH|age]
[dossier-sortie]`, `help` — voir §4 et §10.

- `/etc/nixlab/backup.conf` (0640 root:wheel, lisible par admin via `wheel` pour
  `verify`) : blocs INI `[nom]` non commentés = réglages rclone (`pass`
  **obscurci**) + `path` (sous-chemin du remote) + `day` (rétention facultative,
  entier ≥ 1, 1 si absent, ignoré pour les cibles kDrive à versionning serveur) ;
  lignes/blocs `#` ignorés (commenter un bloc désactive la cible). Source
  `~/.config/nixlab/backup.conf` : `pass` en clair, obscurci par `rclone obscure`
  lors de `deploy.sh host` ; éditer la source puis `deploy.sh host`.
  `backup.sh` valide les blocs actifs (nom `[a-z0-9][a-z0-9_-]*` unique sans
  collision `-`/`_`, `path` non vide ; `day` absent vaut 1, sinon entier ≥ 1,
  une valeur explicitement vide restant invalide), exige au moins un bloc actif,
  extrait pour rclone une config sans `path`/`day` (`rclone --config <(...)`,
  aucun fichier temporaire de secrets) et exige `/etc/nixlab/age-recipient.pub`
  non vide (clé publique SSH opérateur `ssh-ed25519 …` ou `age1…` par ligne ;
  chiffrement `age` obligatoire).
- Upload : préflight `rclone mkdir` par cible, `sha256` voisin ; cibles
  classiques : `.part` puis renommage et purge de rétention `day` limitée aux
  noms datés `${FULL_PREFIX}-<date>.tar.zst.age` (un `-latest` résiduel est
  ignoré par la rétention et par `restore-archive`). Une cible Infomaniak
  kDrive (`type = kdrive`, ou URL WebDAV `*.connect.kdrive.infomaniak.com`)
  reçoit toujours `${FULL_PREFIX}-latest.tar.zst.age` (+ `.sha256`) par
  `rclone copyto` direct sur ce nom stable (jamais `.part` + `moveto`) :
  kDrive conserve les versions de l'ancien contenu. Le `.sha256` stable est
  retiré avant l'écrasement puis renvoyé après l'archive ; si son envoi échoue,
  il reste absent et `check-remote`/`restore-archive` échouent au lieu de
  valider la nouvelle archive avec l'ancien checksum. Le script ne purge jamais
  cette cible (`day` y est ignoré). Refus si snapshot > `MAX_SNAPSHOT_AGE` ;
  état non secret `/var/lib/nixlab/backup-state.env` mis à jour atomiquement
  (`LAST_EXPORT_<NOM>_*`, lus par `verify`).
- `check-remote` (sans secret, sans téléchargement) : pour chaque cible active,
  relit `LAST_EXPORT_<NOM>_NAME`, vérifie que ce nom d'archive est bien préfixé
  `FULL_PREFIX-` et suffixé `.tar.zst.age`, qu'il figure dans le listing rclone
  de la cible, et que `${archive}.sha256` est lisible, formé de 64 hexadécimales
  et du nom de l'archive. Utilisé par `nixlab-health --deep` ; ne prouve ni le
  contenu ni la restaurabilité de l'archive distante.

### Santé hors déploiement (`scripts/health.sh`, `nixlab-health`)

Le détail des sondes, de la grâce et des codes de retour est en §4. Contrat
d'exploitation :

(Événements et notifications : voir §4 « Journal d'événements et notifications
Telegram » ; dossier `/var/lib/nixlab-events`, relais `nixlab-event-relay`,
unité de sortie `nixlab-notify@.service`, test manuel
`sudo nixlab-notify --test`, état du cooldown
`/var/lib/nixlab-event-relay/relay-state.env`, secret
`/etc/nixlab/telegram.env`.)

- `sudo nixlab-health` (ou `scripts/health.sh` depuis le clone) exécute le
  contrôle léger à la demande ; `sudo nixlab-health --deep` ajoute le drill
  SQLite (`nixlab-vault-backup drill`) et `check-remote`. Chaque invocation
  prend le verrou exclusif `/var/lib/nixlab/health.lock` (`flock -n -E 75`) ;
  si une autre exécution (timer léger, approfondi, `verify` ou manuel) le
  détient déjà, elle est ignorée avec le code 0 et le message « contrôle
  ignoré sans échec ».
- `nixlab-health.timer` déclenche le léger selon `cfg.health.schedule`
  (`*:3/15` par défaut, `Persistent = false`, `AccuracySec = 1min`) ;
  `nixlab-health-deep.timer` déclenche l'approfondi selon
  `cfg.health.deepSchedule` (`Sun *-*-* 03:37:00` par défaut,
  `Persistent = true`). Les services sont `Type=oneshot` (`Nice=10`,
  `TimeoutStartSec` 3 min pour le léger, 30 min pour l'approfondi), lancés par
  les timers installés par `deploy.sh host` (`nixos-rebuild switch`).
- `nixlab-schedule-watchdog.timer` (`*:2/5`, `Persistent=false`,
  `AccuracySec=30s`, décalé des ticks de santé) lance
  `nixlab-schedule-watchdog.service` (`scripts/watchdog.sh`) : vérifie que
  `nixlab-health.timer`, `nixlab-health-deep.timer`,
  `nixlab-vault-snapshot.timer` et `nixlab-vault-export.timer` sont actives et
  que leur dernière activité (`LastTriggerUSec`, à défaut
  `ActiveEnterTimestamp`) respecte `lightMaxAgeSeconds` (2700 s),
  `deepMaxAgeSeconds` (648000 s), `maxSnapshotAgeSeconds` (7200 s) et
  `maxArchiveAgeSeconds` (93600 s). Chaque anomalie est journalisée
  `[watchdog] AVERTISSEMENT : …` ; le service renvoie 1 → `OnFailure=` →
  publication d'un `unit.failed` (détail = lignes d'avertissement) ; s'il
  réussit, il publie `watchdog.ok`. Le contrôle léger vérifie aussi
  `nixlab-event-relay.service` actif, et en retour
  `nixlab-schedule-watchdog.timer` actif et déclenché depuis ≤
  `watchdogMaxAgeSeconds` (1200 s) ; les deux minuteries se couvrent
  mutuellement. Test : `sudo nixlab-schedule-watchdog` (CLI) ou
  `sudo systemctl start nixlab-schedule-watchdog.service`.
- État non secret `/var/lib/nixlab/health-state.env` : créé vide en 0644
  root:root par tmpfiles, mis à jour atomiquement par `scripts/health.sh`
  (`mkdir`/`tee`/`chmod`/`mv` via `sudo` quand `verify` tourne en `admin`) ;
  contient les horodatages `MISSING_*_SINCE` (dont `MISSING_DEEP_OK_SINCE`) et
  `LAST_DEEP_OK_EPOCH`, écrit après un contrôle approfondi terminé sans échec
  (code 0 ou 2 avertissements ; efface `MISSING_DEEP_OK_SINCE`).
- Verrou `/var/lib/nixlab/health.lock` : fichier vide persistant 0644 root:root
  créé par tmpfiles, jamais remplacé (inode stable) ; ouvert en lecture seule
  par `exec {fd}<` et verrouillé exclusivement via `flock` (util-linux). Le
  descripteur est libéré explicitement (`health_lock_release`) après les
  sondes ou par la fin du processus ; un processus interrompu libère le verrou
  côté noyau.
- Diagnostic : `systemctl status nixlab-health.service nixlab-health-deep.service nixlab-schedule-watchdog.service`,
  `journalctl -u nixlab-health -u nixlab-health-deep -u nixlab-schedule-watchdog`,
  `systemctl list-timers 'nixlab-*'`.
  Un code 2 (avertissement) marque aussi le service oneshot `failed` côté
  systemd jusqu'à son prochain succès ; `deploy.sh verify` n'échoue pas sur ces
  avertissements, et le léger ignore un deep en `exit-code 2` comme décrit en
  §4. Après correction de la cause d'un avertissement, `systemctl reset-failed
  nixlab-health-deep.service` enlève l'état `failed` résiduel sans attendre le
  prochain lundi.

### Journal d'événements et relais (`scripts/event.sh`, `scripts/event-relay.sh`)

- `nixlab-event trap <unité>` : lit l'état systemd et le journal de
  l'invocation de l'unité (via `nixlab-event-trap@.service`, groupe
  `systemd-journal`) et publie `unit.failed` ; `nixlab-event publish <kind>
  <source> [cause…]` publie un fait explicite (ex. `health.ok`).
- `nixlab-event-relay.service` tourne en continu (`Restart=always`,
  `DynamicUser`, sans réseau ni secret). Il scanne `inbox/` toutes les 2 s,
  archive dans `archive/AAAA/MM/` et purge les fichiers au-delà de
  `nixlab.events.archiveDays` (vérification horaire). Pour `unit.failed`, il
  applique le cooldown par source ; un échec d'envoi laisse le fichier dans
  `inbox/` et réessaie après 15 s. Les autres faits sont archivés sans
  notification.
- Diagnostic : `systemctl status nixlab-event-relay.service
  nixlab-notify.socket`, `journalctl -u nixlab-event-relay -u
  'nixlab-notify@*'`, `sudo ls -la /var/lib/nixlab-events/inbox` (les fichiers
  en attente y restent visibles ; le dossier est 2770 root:nixlab-events, donc
  inspection en `sudo`), `sudo cat /var/lib/nixlab-event-relay/relay-state.env`.
- Test : `bash tests/events-journal.sh` sur l'hôte (doublures `socat`/`curl`,
  aucun envoi réel) ; sur l'hôte déployé, `sudo nixlab-event publish test.ok
  nixlab-event.service` puis vérifier l'archive et
  `sudo systemd-run --wait --unit=nixlab-test
  --property=OnFailure=nixlab-event-trap@nixlab-test.service.service
  --property=Type=oneshot /run/current-system/sw/bin/false` (le trap publie
  `unit.failed`, le relais notifie après cooldown ; vérifier `sudo ls
  /var/lib/nixlab-events/archive` puis `sudo systemctl reset-failed
  nixlab-test.service`).

---

## 9. Secrets et persistance

| Secret | Origine | Emplacement | Notes |
| --- | --- | --- | --- |
| Token DNS Caddy | Poste de dev | `secrets/caddy.env` (ignoré Git) → `~/.config/nixlab/caddy.env` (hôte) → `/etc/nixlab/caddy.env` (0600) | Sans ce fichier, le setup s'arrête avant déploiement complet |
| `ADMIN_TOKEN` Vaultwarden | Généré sur l'hôte au premier passage | `~/.config/nixlab/vaultwarden.env` (0600) → instance `/etc/nixlab/vaultwarden.env` (0600) | Stable entre redéploiements ; rotation = remplacer le fichier + redistribuer |
| Clé SSH conteneurs | `bootstrap-host.sh` | `.ssh/` du poste ; clé publique agrégée via `NIXLAB_AUTHORIZED_KEYS_FILE` / `NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE` | Builds conteneur en `--impure` (lecture du fichier à l'évaluation) |
| Configuration sauvegardes distantes (identifiants rclone) | Poste de dev | `secrets/backup.conf` (ignoré Git, `pass` en clair) → `~/.config/nixlab/backup.conf` → `/etc/nixlab/backup.conf` (0640 root:wheel, `pass` obscurci, installé par `deploy.sh host`) | INI : blocs `[nom]` actifs = rclone + `path` + `day` facultatif (1 par défaut ; ignoré pour kDrive à versionning serveur) ; `#` ignorés ; gabarit `secrets/backup.conf.example` (LAN seul actif, exemple kDrive WebDAV commenté avec mot de passe d'application) ; jamais dans Git ni les journaux |
| Destinataire age (clé publique SSH opérateur, ou clé age1…) | Clé SSH du poste | `setup.ps1` copie la clé publique dans `~/.config/nixlab/backup-recipient.pub` → `/etc/nixlab/age-recipient.pub` (0644) par `deploy.sh host` (ou `NIXLAB_OPERATOR_PUBLIC_KEY_FILE` du clone) | Jamais dans Git ; fichier de destinataires age standard (clé SSH ou `age1…` par ligne) |
| Clé privée de connexion SSH de l'opérateur (ou clé age dédiée) | `bootstrap-windows.ps1` (clé SSH du poste) | Poste opérateur + gestionnaire de mots de passe (escrow) ; **jamais sur l'hôte** | Une seule clé privée contrôle l'accès SSH et le déchiffrement des archives (`age -d -i <clé privée SSH>`) ; indispensable au PRA ; `age` n'utilise pas ssh-agent (fournir le fichier de clé privée) |
| Clé d'authentification Tailscale (optionnelle) | Console d'administration Tailscale (clé pré-autorisée, réutilisable de préférence) | `secrets/tailscale.authkey` (ignoré Git, gabarit `secrets/tailscale.authkey.example`) → `~/.config/nixlab/tailscale.authkey` (0600, hôte) → `/etc/nixlab/tailscale.authkey` (0600 root, `deploy.sh host`/`tailscale`) | Une seule ligne brute `tskey-auth-…` ; jamais dans Git, le store Nix ni les journaux ; lue par `tailscaled-autoconnect.service` uniquement lors de l'enregistrement, pas à chaque connexion |
| Jeton du bot Telegram d'alertes et `chat_id` (optionnels) | BotFather et conversation privée avec le bot | `secrets/telegram.env` (ignoré Git, gabarit `secrets/telegram.env.example`) → `~/.config/nixlab/telegram.env` (0600, hôte) → `/etc/nixlab/telegram.env` (0600 root, `deploy.sh host`, atomique) | Deux lignes `TELEGRAM_BOT_TOKEN` / `TELEGRAM_CHAT_ID` sans placeholder ; jamais dans Git, le store Nix ni les journaux ; l'unité reçoit une copie via `LoadCredential`, le script transmet l'URL à `curl` par `--config` sur descripteur (jamais en argument) |

- **Clé SSH opérateur réutilisée** : `age` supporte les clés SSH (`ssh-ed25519`,
  `ssh-rsa`) — chiffrement avec la clé publique, déchiffrement avec la clé privée.
  Un seul secret à protéger/escrower, mais sa compromission donne à la fois
  l'accès SSH et le déchiffrement des archives ; la conserver protégée dans le
  gestionnaire de mots de passe. Les clés SSH ne sont pas post-quantiques
  (avertissement `age` v1.4+) ; alternative : clé `age` dédiée.
- **Clé Tailscale** : `tailscale up --auth-key` n'est appelé par le module nixpkgs
  que lorsque `BackendState` vaut `NeedsLogin`, `NeedsMachineAuth` ou `Stopped` ;
  une fois `Running`, l'état persistant de `tailscaled` suffit et la clé n'est plus
  lue. Une clé à usage unique convient au premier enregistrement mais doit être
  remplacée si l'état local de l'hôte est perdu ; une clé réutilisable et
  pré-autorisée simplifie ce cas et évite une approbation manuelle. La clé expire
  côté Tailscale (durée choisie à la création) : générer une nouvelle clé si une
  ré-authentification est nécessaire. Ne jamais l'afficher (le script ne valide
  que sa présence/forme).

- L'état non secret des derniers succès (`LAST_SNAPSHOT_*`, `LAST_EXPORT_<NOM>_*`
  avec `<NOM>` = nom de cible en majuscules, `-` → `_`) est dans
  `/var/lib/nixlab/backup-state.env` (0644, tmpfiles, écrit atomiquement par
  `scripts/backup.sh`) ; il ne contient aucun secret.
- L'état non secret des absences observées (`MISSING_SNAPSHOT_SINCE`,
  `MISSING_EXPORT_<NOM>_SINCE`, `MISSING_TARGETS_SINCE`,
  `MISSING_DEEP_OK_SINCE`) et du dernier contrôle approfondi réussi
  (`LAST_DEEP_OK_EPOCH`) est dans
  `/var/lib/nixlab/health-state.env` (0644 root:root, tmpfiles, écrit
  atomiquement par `scripts/health.sh`) ; il ne contient que des horodatages
  epoch, aucun secret.
- Le verrou `/var/lib/nixlab/health.lock` (0644 root:root, tmpfiles, fichier
  vide jamais remplacé) ne contient aucune donnée ; seul son inode porte le
  `flock` exclusif. Il sérialise toutes les exécutions de santé et `verify`.
- Persistance : volume Incus `nixlab-vaultwarden` (pool `nixlab-btrfs`) monté sur
  `/var/lib/vaultwarden`, survit au cycle de vie du conteneur ; un snapshot local
  n'est pas une sauvegarde hors site. Clé privée SSH (ou clé age dédiée) et
  `ADMIN_TOKEN` doivent être escrowés hors hôte.
- `backup.conf` créé vide en 0640 root:wheel par tmpfiles ; `age-recipient.pub`
  en 0644 ; `deploy.sh host` installe `backup.conf` depuis `~/.config/nixlab/`
  s'il existe (sinon avertit : exports hors site en échec). `/etc/nixlab` 0755
  pour la traversée par `deploy.sh verify`. `tailscale.authkey` n'est pas créé par
  tmpfiles : `deploy.sh host`/`tailscale` l'installe (0600 root, atomiquement)
  seulement depuis `~/.config/nixlab/tailscale.authkey` si elle existe ; sans clé,
  Tailscale reste simplement non connecté.
- Le service Vaultwarden charge `/etc/nixlab/vaultwarden.env` ; des tmpfiles créent
  le fichier vide à permissions restreintes avant le démarrage.
- Journal d'événements : `/var/lib/nixlab-events` (2770 root:nixlab-events,
  setgid, tmpfiles) contient `inbox/`, `archive/` et `dead-letter/` ; non
  secret, prévu pour un montage lecture seule dans un futur conteneur. Les
  faits sont immuables une fois publiés ; l'archive est purgée après
  `nixlab.events.archiveDays` (30 j).
- État anti-spam : `/var/lib/nixlab-event-relay/relay-state.env` (0600,
  `StateDirectory` géré par systemd pour `DynamicUser` du relais), contient
  `LAST_SENT_<SOURCE>=<epoch>` par source ; mis à jour atomiquement via
  fichier temporaire + `mv` par `scripts/event-relay.sh` ; non secret. Le
  relais est l'unique instance (service simple, pas de `flock`).
- Le secret source `/etc/nixlab/telegram.env` reste `0600 root` ; la copie
  éphémère créée par systemd (`LoadCredential`, `0440` dans
  `/run/credentials/nixlab-notify@….service/`) est acceptée par
  `scripts/notify.sh` car elle n'est lisible que par le service.
  `/etc/nixlab/telegram.env` n'est pas créé par tmpfiles : sans lui,
  `nixlab-notify.socket` et `nixlab-notify@` sont sautés par
  `ConditionFileNotEmpty` et les événements s'accumulent dans `inbox/` ;
  rotater = remplacer le fichier dans `~/.config/nixlab/` sur l'hôte puis
  `deploy.sh host`.
- Ne jamais committer les fichiers secrets ignorés, ne jamais les afficher dans les
  journaux ni les incorporer au store Nix. `.ssh/connections.conf` : local uniquement.

---

## 10. Parcours opérateur

### Bootstrap initial (poste Windows → hôte)

1. Copier `.ssh/connections.conf.example` → `.ssh/connections.conf` et renseigner
   hôte, utilisateur, port, chemin du clone distant, URL Git. `NIXLAB_SSH_HOST`
   doit correspondre à une **réservation DHCP** (interface/passerelle/DNS restent
   en DHCP ; cette adresse sert à l'écoute Caddy et aux vérifications).
2. `.\scripts\bootstrap-windows.ps1` : première connexion SSH interactive
   (empreinte ; mot de passe uniquement sur un hôte neuf, avant l'application de
   la config SSH clés-uniquement), clone du dépôt sur l'hôte (`dirname` quoté :
   chemins avec espaces supportés), clé Ed25519 dédiée, ajout de la clé publique
   dans `~/.ssh/authorized_keys` (doublon `grep -Fxq`, saut de ligne inséré si le
   fichier n'en finit pas un, modes 700/600), alias `ssh nixlab`, vérification
   non interactive sans mot de passe. Crée le marqueur `.ssh/bootstrap-success`
   (bootstrap Windows OK ; ne prouve pas qu'un déploiement NixOS/Incus a eu lieu).
3. Renseigner `secrets/caddy.env` (voir `secrets/caddy.env.example`).
4. (Optionnel) Pour Tailscale : créer une clé d'authentification dans la console
   Tailscale (pré-autorisée et réutilisable de préférence ; une clé à usage
   unique convient au premier enregistrement), copier
   `secrets/tailscale.authkey.example` vers `secrets/tailscale.authkey` puis
   remplacer le placeholder par la clé brute (les lignes `#` du gabarit sont
   ignorées, une seule ligne de clé est acceptée). Sans ce fichier, Tailscale
   n'est pas connecté et le setup n'est pas affecté.
5. Pour les sauvegardes hors site : utiliser la clé SSH de connexion de l'opérateur
   (déjà en place), clé privée dans le gestionnaire de mots de passe. `setup.ps1`
   copie la clé publique dans `~/.config/nixlab/backup-recipient.pub` ;
   `deploy.sh host` l'installe dans `/etc/nixlab/age-recipient.pub` (ou clé
   `age1…` dédiée). Renseigner `secrets/backup.conf` (INI, gabarit
   `secrets/backup.conf.example`) : bloc `[nom]` = rclone + `path` + `day`
   facultatif (1 par défaut), `pass` en clair dans la source (obscurci par
   `rclone obscure` à `deploy.sh host`) ;
   `setup.ps1` le transfère, sinon copier dans `~/.config/nixlab/backup.conf`
   (0600). Pour kDrive/WebDAV, l'URL est
   `https://<IDkDrive>.connect.kdrive.infomaniak.com` (ID = nombre après
   `/drive/` dans l'URL kDrive), avec `vendor = other`, l'e-mail du compte comme
   `user` et un **mot de passe d'application** (code d'application) Infomaniak
   comme `pass` — le mot de passe du compte ne convient pas ; le générer dans
   le Manager puis le révoquer s'il devient inutile. Cette cible kDrive (URL
   WebDAV, ou backend rclone natif `type = kdrive`) est reconnue
   automatiquement : le script réutilise le même fichier
   `nixlab-vaultwarden-full-latest.tar.zst.age` à chaque export (versionning
   côté Infomaniak), ignore `day` et ne purge jamais la cible. Ajout/modification/
   suppression : éditer `~/.config/nixlab/backup.conf` sur l'hôte puis
   `deploy.sh host` (§4, §8).
6. (Optionnel) Alertes Telegram : créer un bot dédié via `@BotFather`, envoyer
   `/start` en conversation privée avec lui, récupérer le `chat_id` numérique,
   copier `secrets/telegram.env.example` vers `secrets/telegram.env` et y placer
   `TELEGRAM_BOT_TOKEN` et `TELEGRAM_CHAT_ID` (aucun placeholder). Sans ce
   fichier, les alertes Telegram sont simplement désactivées.

`.\scripts\setup.ps1` exécute le parcours complet : bootstrap Windows, transfert
de `connections.conf`, de la clé publique opérateur, de `caddy.env` et, s'il
existent, `backup.conf`, `tailscale.authkey` et `telegram.env` dans `~/.nixlab-setup` (0700,
umask 077). Tous ces fichiers texte sont normalisés en LF (`sed 's/\r$//'`) avant
leur `install` (modes 600/644), puis `bootstrap-host.sh` et `deploy.sh all` sont
lancés sur l'hôte.

### Cycle courant (changement de configuration)

```bash
# Sur le poste de dev : modifier, committer, pousser
# Sur l'hôte :
GIT_EDITOR=true git pull --no-rebase
. ./scripts/lab.env    # requis par --impure
nix flake check --impure
./scripts/deploy.sh configs     # changement applicatif courant (vault-01)
./scripts/deploy.sh verify      # validation bout en bout (bloquant)
sudo nixlab-health              # contrôle léger à la demande (0 OK, 1 échec, 2 avertissement)
./scripts/cleanup.sh -n         # plan de nettoyage (aucune modification)
./scripts/cleanup.sh            # purge temporaires + générations (garde courant + précédent)
```

`./scripts/deploy.sh all` uniquement pour une installation complète. Changement
hôte : `deploy.sh host` (génère `/etc/nixos/hardware-configuration.nix` s'il
manque, jamais copié dans le dépôt) puis `verify`. `modules/container-base.nix`
(image `nixlab-base` **et** `vault-01`) : `image` (ou `all`) puis `configs` ;
`containers/vaultwarden/configuration.nix` : `configs` seul. Chaque `configs` crée
une nouvelle génération `vault-01` (rollback manuel possible).

### Santé périodique (fonctionnement normal)

```bash
sudo nixlab-health                              # contrôle léger immédiat
sudo nixlab-health --deep                       # + drill SQLite + archives distantes
systemctl status nixlab-health.service nixlab-health-deep.service
journalctl -u nixlab-health -u nixlab-health-deep
systemctl list-timers 'nixlab-health*'          # ticks 15 min + approfondi hebdomadaire
```

- Après un `deploy.sh host` (ou `all`), les timers sont actifs ; aucun rebuild
  n'est requis pour une exécution manuelle de `nixlab-health`. En cas d'échec,
  le journal indique la sonde et la cause ; corriger l'état puis relancer
  `sudo nixlab-health` (ou `deploy.sh verify` pour la validation complète).
- Si le journal affiche « une autre exécution de santé est en cours … contrôle
  ignoré sans échec », un contrôle léger, approfondi, manuel ou `verify` détient
  déjà le verrou : laisser finir celui-ci. `deploy.sh verify` attend le verrou
  jusqu'à 30 s puis échoue avec la même indication s'il reste occupé.
- Pendant la grâce initiale, `aucun snapshot/export enregistré` est normal et
  visible dans le journal ; le dépassement des seuils `maxSnapshotAgeSeconds` /
  `maxArchiveAgeSeconds` depuis la première observation d'absence devient
  bloquant. Pour réarmer volontairement une grâce après un changement de cible,
  supprimer le marqueur correspondant dans `/var/lib/nixlab/health-state.env`
  (état non critique, jamais un secret).
- `nixlab-health --deep` est le seul contrôle automatisé qui exerce réellement
  la restauration locale (drill) et interroge les cibles distantes ; il ne
  remplace pas le drill de restauration hors site avec la clé privée de
  l'opérateur (`restore-archive`).

### Journal d'événements et notifications Telegram (optionnelles, hors chatbot)

```bash
systemctl status nixlab-event-relay.service nixlab-notify.socket
sudo nixlab-event publish test.ok nixlab-event.service     # fait silencieux → archive/
sudo ls -la /var/lib/nixlab-events/inbox/ /var/lib/nixlab-events/archive/
journalctl -u nixlab-event-relay -u 'nixlab-notify@*'      # diagnostic relais/envoi
sudo nixlab-notify --test                                  # message de test direct
systemctl cat nixlab-event-trap@.service                   # publication des OnFailure=
systemctl list-units 'nixlab-notify@*'                     # instances récentes
```

- Un échec (`exit-code`, `signal`, timeout) des unités `nixlab-health`,
  `nixlab-health-deep`, `nixlab-vault-snapshot` ou `nixlab-vault-export` lance
  automatiquement `nixlab-event-trap@<unité>.service` via leur `OnFailure=` ;
  il en va de même pour leurs quatre minuteries (`.timer`) et pour
  `nixlab-schedule-watchdog.service` et `.timer`. Le trap publie un fait
  `unit.failed` dans `inbox/` (jamais Telegram directement) ; le relais décide
  ensuite de notifier. Le code santé `2` (avertissement) publie aussi un
  `unit.failed` (`exit-code 2`).
- Les succès de santé/watchdog publient `health.ok`, `deep.ok` ou
  `watchdog.ok` (faits silencieux archivés) ; `nixlab-event publish` permet
  d'ajouter un fait explicite.
- **Tâches planifiées** : un échec du service ou de sa minuterie déclenche
  la publication d'un `unit.failed` puis l'alerte (le message d'un service
  indique sa minuterie `⏰ Planification :`). Le watchdog vérifie toutes les 5 min que les 4
  minuteries sont actives et que leur dernière activité respecte les seuils ;
  en cas de manquement, `nixlab-schedule-watchdog.service` échoue et publie
  `unit.failed` avec le détail (`minuterie … non active` ou `sans dernière
  activité depuis …s`). Le contrôle
  léger vérifie en retour le watchdog et l'existence d'un `--deep` réussi
  récent (`LAST_DEEP_OK_EPOCH`, grâce initiale `MISSING_DEEP_OK_SINCE`).
  Limite : si santé et watchdog sont tous deux arrêtés (ou hôte éteint), aucune
  alerte locale n'est possible ; une sonde externe serait nécessaire.
- Sans `/etc/nixlab/telegram.env` (ou s'il est vide), le socket et l'unité de
  notification sont sautés par `ConditionFileNotEmpty` : aucun échec, les
  événements restent dans `inbox/`. Une même source n'est notifiée qu'une fois
  par 6 h (`nixlab.notify.cooldownSeconds`) ; un échec d'envoi (Telegram
  indisponible, refus, relais sans réponse) laisse le fichier dans `inbox/` et
  il est réessayé toutes les 15 s, sans consommer le cooldown. Un
  événement invalide est isolé dans `dead-letter/`. Aucun message de
  rétablissement en v1.
- Telegram est un service cloud : les messages quittent le tailnet ; ils ne
  contiennent que hôte, unité, résultat, statut, heure, déclencheur et au plus
  deux lignes d'erreur/avertissement de nos scripts (jamais de secret ni de
  journal brut). Une panne de Telegram ou de l'hôte empêche toute alerte ;
  le relais et le service d'envoi ne détiennent aucun secret commun.

### Tailscale (optionnel, au setup ou plus tard)

- **Au setup** : déposer la clé brute dans `secrets/tailscale.authkey` avant
  `.\scripts\setup.ps1` ; elle est transférée dans
  `~/.config/nixlab/tailscale.authkey` (0600) sur l'hôte, puis
  `deploy.sh host` l'installe dans `/etc/nixlab/tailscale.authkey` (0600) et
  démarre la connexion non interactive.
- **Plus tard, sans rebuild** (clone de l'hôte déjà à jour avec le module
  `tailscale.nix`, donc après un premier `deploy.sh host`) : copier
  `secrets/tailscale.authkey` sur l'hôte dans
  `~/.config/nixlab/tailscale.authkey` (`chmod 600`), puis :

```bash
./scripts/deploy.sh tailscale
./scripts/deploy.sh verify
sudo tailscale status
```

  `deploy.sh tailscale` installe la clé si nécessaire (écriture atomique) et
  démarre `tailscaled`, `tailscaled-autoconnect.service` et
  `tailscaled-set.service` ; il échoue si la clé ou une unité amont manque. Si
  le clone de l'hôte n'a pas encore la configuration Tailscale, lancer d'abord
  `./scripts/deploy.sh host`.
- **Nom et adresse** : le nom Tailscale/MagicDNS est forcé à `nixlab` par
  `--hostname=nixlab` (`extraUpFlags` + `extraSetFlags` /
  `tailscaled-set.service`). L'adresse IPv4 n'est pas choisie par l'hôte :
  Tailscale l'attribue à l'enregistrement. Pour obtenir `100.64.2.254`, un
  administrateur du tailnet la modifie dans la console Tailscale (Machines → …
  → modifier l'IPv4 / IP pool, fonction beta), après le premier enregistrement.
  `deploy.sh tailscale`, `deploy.sh host` et `verify` affichent l'adresse
  actuelle et avertissent si elle diffère ; aucune commande de l'hôte ne peut
  la forcer.
- **Accès SSH via Tailscale** : `--ssh` est appliqué à l'enregistrement et par
  `tailscaled-set.service`. Depuis une autre machine du tailnet :
  `ssh admin@nixlab` (ou `ssh admin@100.64.2.254`). Le port 22 de l'IP Tailscale
  est alors intercepté par Tailscale SSH, qui authentifie par identité du
  tailnet ; l'OpenSSH par clés reste en place pour le LAN. L'autorisation vient
  de la politique ACL du tailnet (section `ssh`) et, si elle est personnalisée,
  d'un grant autorisant le port 22 : sans règle adaptée, la connexion est
  refusée. Exemple de règle limitée à `admin` (adapter `src`/`dst` à la policy,
  `autogroup:self` pour un appareil personnel non tagué) :

```json
"ssh": [
  {
    "action": "check",
    "src": ["<ton-compte-tailnet>"],
    "dst": ["autogroup:self"],
    "users": ["admin"]
  }
]
```

  `action: "check"` demande une revalidation dans le navigateur ; `"accept"`
  la supprime. La policy par défaut (si elle n'a jamais été modifiée) autorise
  en check mode les appareils personnels pour `root` et non-root : la
  restreindre à `users: ["admin"]` pour conserver l'invariant « admin seul ».
  Les connexions SSH en cours vers l'IP Tailscale peuvent être coupées une
  fois à l'activation de `--ssh`.
- **Rotation** : remplacer `~/.config/nixlab/tailscale.authkey` sur l'hôte par
  une nouvelle clé puis `./scripts/deploy.sh tailscale`. Si l'hôte est déjà
  `Running`, l'ancienne clé n'est pas relue : pour forcer un ré-enregistrement,
  faire `sudo tailscale logout` puis `./scripts/deploy.sh tailscale`.
- **Désactiver** : `sudo tailscale logout` (retire l'hôte du tailnet), supprimer
  `/etc/nixlab/tailscale.authkey` et `~/.config/nixlab/tailscale.authkey` ; le
  démon reste installé mais non connecté et `tailscaled-autoconnect.service` est
  sauté par `ConditionPathExists`. `sudo tailscale down` coupe seulement le
  trafic sans retirer l'appareil.

### Sauvegardes et restauration (sur l'hôte)

```bash
sudo nixlab-vault-backup list                 # snapshots locaux (168 max)
sudo nixlab-vault-backup snapshot             # snapshot froid manuel (idem horaire)
sudo nixlab-vault-backup drill [snapshot]     # vérif SQLite non destructive
sudo nixlab-vault-backup restore <snapshot>   # RESTAURATION destructive explicite
sudo nixlab-vault-backup restore-archive <cible> <clé-privée-SSH|age> [dossier]  # drill/restauration hors site
sudo nixlab-vault-backup export-daily         # archive full chiffrée vers les cibles déclarées
sudo nixlab-vault-backup check-remote         # présence + format .sha256 distants (sans téléchargement)
systemctl list-timers 'nixlab-vault-*'        # planification horaire / quotidienne
```

- Timers : `nixlab-vault-snapshot.timer` (horaire, 168 snapshots = 7 j) et
  `nixlab-vault-export.timer` (quotidien 02:15 Europe/Paris ; archives
  `nixlab-vaultwarden-full-<AAAAMMJJ>.tar.zst.age` ; rétention par cible dans
  `/etc/nixlab/backup.conf`). Exception kDrive Infomaniak : même fichier
  `nixlab-vaultwarden-full-latest.tar.zst.age` remplacé chaque jour, versions
  conservées par le serveur, aucune purge du script. Pour restaurer une version
  antérieure kDrive, remettre en version courante depuis l'interface kDrive
  **l'archive et son `.sha256` issus du même export**, puis lancer
  `restore-archive <cible>` (le script télécharge et vérifie les deux fichiers).
- Restauration hors site : `sudo nixlab-vault-backup restore-archive <cible>
  <clé-privée-SSH|age> [dossier-sortie]` (`<cible>` = nom de `backup.conf` ou
  fichier `.tar.zst.age`) vérifie SHA-256, déchiffre age, décompresse zstd et
  contrôle SQLite ; avec un dossier, y dépose `volume.tar` (0600) à réinjecter via
  l'outillage Incus, puis valider (`drill`, `verify`). PRA hôte perdu :
  reconstruire depuis le dépôt (`bootstrap-*`, `deploy.sh host image instances
  secrets configs`), apporter la clé privée SSH + `ADMIN_TOKEN`, restaurer la
  dernière archive hors site, puis `verify` (§4).
- Ne jamais committer `secrets/backup.conf` (contient les identifiants rclone,
  déjà couvert par `secrets/*.conf` dans `.gitignore`).

Pas de rollback automatique : `cleanup.sh` préserve toujours la génération
courante et la précédente pour l'hôte, `vault-01` et `assistant-01`. Rollback
manuel : hôte `sudo nixos-rebuild switch --rollback` (entrée GRUB conservée) ;
`vault-01` et `assistant-01` via leur profil NixOS. En cas d'état incohérent,
détruire directement l'élément concerné sur l'hôte, puis relancer l'étape
`deploy.sh` correspondante pour reconstruire l'état sain depuis le dépôt.

---

## 11. Invariants, recommandations connues et pièges

### Invariants du projet (à respecter dans tout changement)

- `nixlab.*` est la seule source des constantes ; les scripts ne recopient jamais
  de valeurs (dérivation via `facts.nix`/`lab.env`).
- Pas de secrets dans Git ni dans le store Nix ; pas de compilation dans les
  conteneurs (l'hôte copie la clôture construite).
- **Vaultwarden jamais exposé directement** ; `8222` reste interne. Dans
  `vault-01` (nftables), 22/8222 ne sont acceptés que depuis
  `cfg.network.gateway` (`extraInputRules`) ; pas d'entrée dans
  `allowedTCPPorts` (sinon acceptation pour tout le bridge).
- **UI/API Incus** : `incusd` n'écoute que sur `127.0.0.1:8443` ; Caddy expose
  `incus.<domaine>:8443` sur `hostLanIp`, avec `@admin remote_ip private_ranges
  100.64.0.0/10` → `reverse_proxy`, `@bridge remote_ip <cfg.network.subnet>` →
  `403` avant `@admin`, repli `403`. Le backend **vérifie** le certificat
  (`tls_trust_pool` + `tls_server_name 127.0.0.1`) : ne pas réintroduire
  `tls_insecure_skip_verify`. `8443` reste ouvert (Caddy : LAN/VPN, `verify`) ;
  ne jamais exposer `incusd` directement.
- **SSH hôte et conteneurs** : clés uniquement, **sans root** (`PermitRootLogin=no`
  via `lib.mkDefault`) ; hôte : `PasswordAuthentication` et
  `KbdInteractiveAuthentication` à `false`, `PermitEmptyPasswords=false`,
  `AllowUsers=[admin]`, `LoginGraceTime=30` (tous `lib.mkDefault` ; surcharge
  locale possible, rouvrir root exige aussi `AllowUsers`) ; `MaxAuthTries` par
  défaut (scripts `ssh -i` sans `IdentitiesOnly`). Conteneurs : plus de clés ni
  de SSH root, `admin` seul compte SSH, sudo NOPASSWD **limité à `admin`** (plus
  de NOPASSWD pour `%wheel`, règle avec mot de passe conservée) ou `incus exec` ;
  la clé `admin` vaut root (risque accepté, encadré par le pare-feu
  source-gateway). Mot de passe `admin` hôte : `sudo` et console Proxmox/ttyS0.
  Pour les connexions entrantes **depuis le tailnet** vers l'IP Tailscale,
  Tailscale SSH (`--ssh`) intercepte le port 22 et authentifie par identité
  selon l'ACL du tailnet, pas avec `sshd`/`authorized_keys` : la policy par
  défaut autorise en check mode `root` et non-root pour ses propres appareils.
  Pour conserver « `admin` seul, sans root » sur le tailnet, restreindre la
  règle `ssh` à `users: ["admin"]` (et vérifier les grants du port 22), ou
  désactiver `--ssh` ; l'OpenSSH sur le LAN reste clés uniquement/sans root.
- **Pare-feu hôte et bridge** : `incusbr0` n'est **pas** une interface de
  confiance ; seules les règles *supplémentaires* limitées au bridge sont DNS
  (TCP/UDP 53) et DHCP (UDP 67) conteneurs → hôte. Ports globaux
  22/80/443/8443 (et ICMP echo via `allowPing`) joignables depuis le bridge ;
  l'UI Incus en exclut le sous-réseau (`@bridge` → 403). Conteneurs →
  Internet via NAT Incus (`ipv4.nat=true`). `checkReversePath=true` (strict) ;
  n'utiliser `"loose"` que pour un routage asymétrique (ex. Tailscale subnet
  router).
- **Tailscale (optionnel)** : client simple uniquement (`useRoutingFeatures =
  "none"`), pas de subnet router ni exit node ; `checkReversePath = true`
  conservé et `--accept-dns=false` pour ne pas toucher au DNS
  DHCP/NetworkManager. La clé reste hors dépôt (`/etc/nixlab/tailscale.authkey`,
  0600), lue au runtime par le service (jamais `builtins.readFile`, jamais dans
  le store) ; `tailscaled-autoconnect.service` reste conditionné par
  `ConditionPathExists` pour qu'une absence de clé soit sans effet. `verify` ne
  contrôle Tailscale que si la clé est installée. Nom Tailscale/MagicDNS
  `nixlab` (`--hostname=nixlab` dans `extraUpFlags` et `extraSetFlags` ; les
  services `tailscaled-autoconnect` et `tailscaled-set` sont conditionnés par
  la clé). L'IPv4 `100.64.2.254` est une **cible documentée**, pas une valeur
  imposée : Tailscale attribue l'adresse et seul un admin peut la changer dans
  la console (IP pool, beta) ; `deploy.sh`/`verify` avertissent si elle diffère.
- **TLS** : sites publics = ACME DNS-01, validés **sans `-k`** par `verify` ;
  site IP = `tls internal` via CA locale Caddy (racine
  `/var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt`, 0600
  caddy, `sudo`) ; `verify` ne contrôle pas le site IP. Backend Incus épinglé
  (§4) ; si `server.crt` est régénéré, `reload caddy` (sinon 502).
- **`hardware-configuration.nix`** : vit uniquement sur l'hôte dans
  `/etc/nixos/hardware-configuration.nix`, importé par chemin absolu par
  `hosts/homelab-01/configuration.nix` ; jamais copié ni commité dans le dépôt.
  `bootstrap-host.sh` et `deploy.sh host` le génèrent s'il manque (échec de
  `deploy.sh` s'il reste absent).
- Un seul orchestrateur de référence : `deploy.sh` (Bash). `setup.ps1` reste un
  parcours de préparation secondaire — ne pas en faire un second orchestrateur.
- Pas de nouvelle couche d'abstraction sans besoin opérationnel démontré.
- **Réseau de l'hôte** : tout via DHCP (adresse, passerelle, DNS) ; seule
  exception, l'IP LAN de l'hôte (`NIXLAB_SSH_HOST` / `nixlab.network.hostLanIp`,
  réservation DHCP). Ne jamais coder en dur interface, adresse, passerelle ou DNS
  côté hôte ; le réseau interne Incus reste dans `nixlab.network.*`.
- **Pas de rollback automatique ; générations préservées** : aucune logique
  d'annulation dans le code ; `deploy.sh configs` enregistre une génération pour
  `vault-01` et `assistant-01` ; `cleanup.sh` garde toujours courant + précédent
  (hôte : entrée GRUB ; `vault-01`/`assistant-01` : profil) ; il ne supprime que
  temporaires, images Incus sans alias/non utilisées et générations plus anciennes (jamais > courante, ni
  secrets/configs, volume, sauvegardes, instances, `hardware-configuration.nix`).
  Toute opération destructive se fait sur l'hôte, puis l'état sain est reconstruit
  depuis le dépôt (`deploy.sh`).
- **Sauvegardes** : snapshot local horaire froid de `nixlab-vaultwarden` (arrêt
  du seul `vaultwarden` + `sync`, redémarrage par trap ; `localKeep` 168 max, 7 j) ;
  cibles rclone hors dépôt dans `/etc/nixlab/backup.conf` (0640 root:wheel ; blocs
  `[nom]` actifs = rclone + `path` + `day` facultatif (1 par défaut), `pass`
  obscurci ; `#` ignorés ;
  cibles kDrive Infomaniak (`type = kdrive` ou URL WebDAV) : fichier stable
  `${FULL_PREFIX}-latest.tar.zst.age` écrasé par `copyto` direct, versionné par
  le serveur, jamais purgé, `day` ignoré ; autres cibles : `.part` + renommage,
  noms datés + purge `day` limitée aux noms datés) ;
  archives full autonomes chiffrées `age` (`/etc/nixlab/age-recipient.pub` = clé
  publique SSH opérateur ou `age1…`, clé privée jamais sur l'hôte) ;
  `export-daily` refuse un snapshot périmé (`maxSnapshotAgeSeconds`) ;
  `restore`/`restore-archive` explicites ; `verify` bloquant (état `running`,
  services, `/alive`, exposition Incus loopback + refus 403 bridge, TLS public
  sans `-k` et expiration, 301 + destination, négatif 8222, capacité, timers,
  fraîcheur par cible et absence prolongée après grâce ; site IP non contrôlé).
- **Santé** : `scripts/health.sh` est l'unique définition des sondes partagées
  `verify`/`nixlab-health` ; seuils et planifications dans `nixlab.health.*`
  (jamais recopiés dans les scripts) ; `nixlab-health` léger toutes les 15 min
  (`*:3/15`, décalé de la fenêtre froide du snapshot de :00, sans rattrapage), approfondi hebdomadaire (`Sun *-*-* 03:37:00`,
  `Persistent`) ; verrou `flock` exclusif unique `/var/lib/nixlab/health.lock`
  (léger/approfondi/manuel : non bloquant, ignoré code 0 si déjà tenu ;
  `verify` : attente 30 s puis échec) sérialisant aussi les accès à
  `health-state.env` ; état de grâce non secret
  `/var/lib/nixlab/health-state.env` (absence jamais vue : grâce puis échec) ;
  codes 0/1/2 ; pas de ntfy ni de sonde externe à ce stade ; le site IP par CA
  interne reste non contrôlé.
- **Rebuild optimisé et scopé (atomique)** : cibler l'étape `deploy.sh` la plus
  étroite, réutiliser l'inchangé (cache Nix, SHA-256 image, volume/device/secret)
  et basculer les écritures critiques par temporaire + `mv` ; jamais de
  reconstruction globale sans besoin. `modules/container-base.nix` exige `image`
  (ou `all`) + `configs`.
- **LF partout** : anciens et nouveaux fichiers ; normaliser les sorties Windows
  (`\r` : clés, `connections.conf`, `caddy.env`, `backup.conf`) selon le motif
  `bootstrap-host.sh` (`sed 's/\r$//'` + `mv` atomique) ; `setup.ps1` normalise
  en LF tous les fichiers de `~/.nixlab-setup` avant `install` — voir §2.

### Recommandations d'évolution connues (revue d'architecture)

1. **Résolu (2026-12-17) — Accès API Incus restreint** : `incusd` en loopback
   `127.0.0.1:8443` ; Caddy `incus.<domaine>:8443` restreint `@admin` (LAN/VPN),
   `@bridge` → `403` avant `@admin`, repli `403`.
2. **Résolu (2026-12-16) — Sauvegarde/restauration** : snapshots froids horaires
   (168 max, 7 j), exports full quotidiens `age` vers `backup.conf`, garde de
   fraîcheur, `verify` bloquant, `drill`, `restore` et `restore-archive` ; reste à
   l'opérateur : escrow de la clé privée SSH (ou age) et d'`ADMIN_TOKEN`, drill sur
   l'hôte au déploiement.
3. **Résolu (2026-12-17) — `verify` bloquant** : état `running`, services, TLS
   public sans `-k`, 301, négatif 8222, sauvegardes ; échec = `die` ; site IP non
   contrôlé.
4. **P1 — Un seul parcours opérateur** : clarifier les recoupements entre
   `setup.ps1`, `bootstrap-windows.ps1`, `provision-ssh.sh`, `bootstrap-host.sh`,
   `deploy.sh` ; garder les helpers internes, supprimer seulement l'inutilisé vérifié.
5. **Résolu (2026-12-17) — Duplications, `allowUnfree`, rpfilter** :
   `TRUSTED_PROXIES = cfg.network.gateway`, `allowUnfree` retiré,
   `checkReversePath = true`, `trustedInterfaces` remplacé par DNS/DHCP ciblés.
   Reste ouvert : assertions réseau (CIDR/adresses).
6. **Résolu (2026-12-17) — SSH root et sudo** : clés root supprimées,
   `PermitRootLogin=no`, sudo NOPASSWD limité à `admin`, `nix copy` via `admin` ;
   hôte : `AllowUsers=[admin]`, `PermitEmptyPasswords=false`,
   `LoginGraceTime=30`, `MaxAuthTries` par défaut.
7. **Résolu (2026-12-17) — TLS backend Incus épinglé** : `tls_trust_pool` +
   `tls_server_name 127.0.0.1`, `skip_install_trust` conservé, CA interne
   documentée, `caddy.after = [ "incus.service" ]`, `verify` sans `-k` public.
8. **P0 — Inscriptions Vaultwarden ouvertes** : `SIGNUPS_ALLOWED = true` reste
   inchangé par les P1 ; à traiter séparément (fermer les inscriptions après
   création des comptes ou les encadrer).
9. **Résolu (2026-12-20) — Sondes complétées et contrôle périodique** :
   `scripts/health.sh` partagé par `verify` et `nixlab-health` ; ajout des
   tests négatifs Incus (loopback `incusd`, `403` bridge), de `/alive`
   (base SQLite), des seuils disque, de l'expiration TLS, de la destination du
   `301` et de la grâce d'absence de sauvegarde devenue bloquante ; timer léger
    15 min, approfondi hebdomadaire (`drill` + `check-remote`). Reste ouvert :
    sonde externe, site IP par CA interne, et téléchargement/vérification
    complète d'une archive distante. Les notifications Telegram (hôte,
    hors chatbot) sont résolues par `scripts/notify.sh` et
    `hosts/homelab-01/notify.nix` ; ntfy n'est pas utilisé.
10. **Résolu (2026-12-20) — Alertes des tâches planifiées** : `OnFailure=` aussi
    sur les 4 minuteries et le watchdog, contexte `TriggeredBy=` dans les
    messages, `scripts/watchdog.sh` (`nixlab-schedule-watchdog.timer` chaque
    5 min) + contrôle léger réciproque (fraîcheur des minuteries santé/watchdog,
    `LAST_DEEP_OK_EPOCH` / `MISSING_DEEP_OK_SINCE`). Reste ouvert : une sonde
    externe si santé et watchdog sont arrêtés ensemble ; pas d'alerte de
    rétablissement.

### Pièges rencontrés au déploiement réel (leçons à ne pas réapprendre)

- `incus image import` depuis un **répertoire** exige euid root (le groupe
  `incus-admin` ne suffit pas) → sudo dans `build-image.sh`.
- Hôte dans une VM Proxmox VE : activer `services.qemuGuest.enable = true` dans
  `hosts/homelab-01/configuration.nix` pour que l'agent invité QEMU soit en
  service (rapport d'IP, arrêt propre). Sans lui, PVE affiche « L'agent invité
  n'est pas en service ». Ne pas confondre avec l'agent invité Incus (réservé
  aux VM, pas aux conteneurs LXC).
- SSH hôte clés uniquement, root refusé (`AllowUsers=[admin]`) : perte de clé =
  console Proxmox/ttyS0 (mot de passe `admin`) ou surcharge locale
  `PasswordAuthentication`/`KbdInteractiveAuthentication` (`lib.mkDefault`) ;
  rouvrir root exige aussi de surcharger `AllowUsers`. Un `NIXLAB_SSH_USER`
  différent de `admin` dans `.ssh/connections.conf` serait refusé.
- Session SSH et groupe `incus-admin` : le groupe est appliqué par le
  `nixos-rebuild switch` de l'étape `host`, mais la session SSH courante a
  fixé ses groupes supplémentaires au login (avant le rebuild) ; le socket
  `/var/lib/incus/unix.socket` est alors inaccessible (`permission denied`).
  Toutes les invocations `incus` passent donc par le wrapper `incus()` de
  `scripts/lib.sh` (préfixe `sudo`), y compris les helpers partagés. Ne pas
  appeler `incus` directement sans ce wrapper dans les scripts d'exploitation."
- Chemins du store Nix extraits = répertoires `0555` : `rm -rf` échoue même pour le
  propriétaire (set -e tue le script) → `rm -rf ... 2>/dev/null || sudo rm -rf`.
- `hardware-configuration.nix` copié dans le dépôt = UUID disque figé : si le
  disque réel diffère, `initrd timeout` au boot. Le fichier reste dans
  `/etc/nixos/` sur l'hôte et est importé par chemin absolu.
- Conteneur LXC : le sandbox Nix échoue (« kernel namespaces ») →
  `system.installer.channel.disableSandbox = true` dans `container-base.nix`
  (service oneshot avec marqueur, `restartIfChanged = false`).
- `nix copy --to "ssh://root@ip?identity-file=..."` : `identity-file` n'est **pas**
  un réglage Nix (ignoré) ; SSH utilise sa clé par défaut. Root SSH conteneur
  supprimé : cible `ssh://admin@ip` (via `ADMIN_USER`, `trusted-users`) ;
  `NIX_SSHOPTS="-i <clé> -p <port>"` fournit clé et port.
- Caddy hôte : un « active » de `systemctl` ne prouve pas que Caddy sert (démon
  orphelin possible) ; après un switch où le démon tournait mal, faire
  `sudo systemctl restart caddy` (le reload seul peut échouer en HTTP 400).
- TLS backend Incus : `server.crt` est une feuille auto-signée (SAN `127.0.0.1`,
  `::1` et hostname à la génération — « nixos », pas `homelab-01`) ; Caddy le
  lit au chargement. Si Incus le régénère (suppression de `/var/lib/incus`,
  bascule PKI/cluster), `systemctl reload caddy` (sinon 502 fail-closed) ;
  `caddy.after = incus.service` pour le premier démarrage ; ne pas remettre
  `tls_insecure_skip_verify`.
- CA interne Caddy : si `/var/lib/caddy` est effacé, la CA est régénérée →
  redistribuer `root.crt` (0600 caddy, lecture `sudo` ; ne jamais copier
  `root.key`). Contrôle manuel par IP :
  `curl --cacert <root.crt> https://<HOST_LAN_IP>/`.
- Caddy : des blocs de site `:80`/`:443` **sans hôte** désactivent le HTTPS
  automatique (aucun certificat émis, handshake rejeté). Qualifier les sites par
  IP/hôte ; `globalConfig` du module nixpkgs est une vraie option `types.lines` ;
  une syntaxe invalide = échec de **build** (`caddy fmt`), pas runtime.
- Restriction UI Incus : `remote_ip` évalue l'IP source **réelle** (pas
  `X-Forwarded-For`) ; un NAT/proxy amont SNATé lui ferait voir une source privée
  et contournerait la règle. `private_ranges` couvre RFC 1918, loopback, ULA,
  pas `100.64.0.0/10` (Tailscale) : d'où son ajout. Le sous-réseau du bridge
  (RFC 1918) est exclu par `@bridge remote_ip <cfg.network.subnet>` → 403, à
  garder **avant** `@admin` ; sinon un conteneur atteint l'UI Incus.
- Un conteneur résiduel avec un device proxy sur `:443` de l'hôte fait écouter
  `incusd` sur ce port et casse le handshake TLS de Caddy (curl erreur 35).
  L'architecture actuelle n'a **aucun** conteneur Caddy : Caddy tourne sur l'hôte.
- `virtualisation.incus.agent.enable` dans un conteneur LXC = boucle de
  redémarrage → `start-limit-hit` → état `degraded` (l'agent attend des disques
  9p/cdrom de VM). Ne jamais réinjecter le module agent côté conteneur.
- `extraInputRules` (backend **nftables** seulement) s'ajoute à `input-allow`
  **après** les règles de `allowedTCPPorts` : ne pas remettre 22/8222 dans
  `allowedTCPPorts`, sinon acceptés pour tout le bridge. Le module OpenSSH
  ajoute 22 par défaut → `services.openssh.openFirewall = false`,
  `allowedTCPPorts = [ ]`. `nixlab-base` reste en DHCP/iptables ; `vault-01` est
  le seul conteneur en nftables.
- `checkReversePath = true` = `strict` (défaut 26.11 : `loose`). Ne passer à
  `"loose"` que pour un routage asymétrique (ex. routeur de sous-réseau
  Tailscale, source `100.x` arrivant par le LAN, alors que `@admin` mentionne
  `100.64.0.0/10`) ; sinon les paquets sont abandonnés en prerouting.
- Tailscale non interactif : `services.tailscale.authKeyFile` pointe sur
  `/etc/nixlab/tailscale.authkey` par une **chaîne** (pas un chemin littéral
  Nix) pour que la clé ne soit jamais copiée dans le store. Le service amont
  boucle tant que `BackendState` n'est pas `Running` ; sans
  `ConditionPathExists`, une absence de clé le laisserait en attente/échec.
  Utiliser une clé pré-autorisée (sinon `NeedsMachineAuth` exige une action dans
  la console) ; une clé à usage unique ne permet pas un ré-enregistrement après
  perte de l'état local de `tailscaled`. Ne pas passer `useRoutingFeatures` à
  `client`/`both` : le module nixpkgs forcerait alors `checkReversePath` à
  `"loose"`.
- Nom et IPv4 Tailscale : `--hostname=nixlab` dans `extraUpFlags`/`extraSetFlags`
  est la seule façon de fixer le nom côté client ; `tailscaled-set.service`
  réapplique le nom à chaud (nécessite d'ajouter `ConditionPathExists` à cette
  unité aussi, sinon elle s'exécuterait sans clé). **Ne pas chercher de flag
  `--ip` ou `--address`** : `tailscale up` n'offre aucun moyen de choisir son
  adresse 100.x ; l'IPv4 100.64.2.254 se règle après enregistrement dans la
  console Tailscale (édition de l'IPv4 / IP pool, beta). Un contrôle bloquant
  de cette IPv4 casserait le setup automatique : `deploy.sh` se contente d'un
  avertissement.
- Tailscale SSH (`--ssh` dans `extraUpFlags`/`extraSetFlags`) : le port 22 de
  l'IP Tailscale reçu depuis le tailnet est intercepté par Tailscale, pas par
  `sshd` ; l'OpenSSH par clés reste valable pour le LAN. L'autorisation dépend
  de la policy ACL du tailnet (bloc `ssh` ; grant port 22 si la policy est
  personnalisée), **pas** de `authorized_keys` ni du pare-feu local. La policy
  par défaut autorise en check mode `root` et non-root pour ses propres
  appareils : sans règle `ssh` restreinte à `users: ["admin"]`, l'accès
  Tailscale SSH ne respecte pas l'invariant « admin seul, sans root ». L'ACL
  ne peut pas être modifiée par l'hôte ; elle se règle dans Access Controls
  de la console. Activer `--ssh` peut couper les connexions SSH existantes
  vers l'IP Tailscale (reconnecter une fois) ; ne pas retirer `--ssh` pour
  corriger un refus ACL (le flux SSH par clés sur l'IP Tailscale serait alors
  de nouveau traité par `sshd`).
- `systemctl is-system-running` renvoie un code non nul dès que l'état n'est pas
  `running` (`degraded`, `starting`…) : sous `set -e`, capturer sortie **et**
  code sans interrompre le script, puis exiger la chaîne `running` ; ne pas
  conclure trop tôt après un restart (boucle de restart avant `start-limit-hit`).
- `$?` après un pipeline = code de sortie du **dernier** maillon ; capturer le vrai
  exit avec `${PIPESTATUS[0]}` (bash), sinon un échec masqué passe inaperçu.
- `verify` : ne pas tester le 301 via `curl … | grep -q` sous `pipefail`
  (`grep -q` ferme le tube → SIGPIPE/141) ; capturer `%{http_code}` et comparer
  à `301`. Les URLs publiques sont validées **sans `-k`** (ACME) ; le site IP
  interne n'est pas contrôlé.
- Windows/CRLF : un fichier généré ou transféré depuis Windows (clé publique
  `*.pub`, `authorized_keys`, config SSH, `caddy.env`, `backup.conf`) peut
  contenir des `\r` qui cassent Bash, Nix et SSH ; normaliser via `sed 's/\r$//'`
  avant écriture, comme `scripts/bootstrap-host.sh` (`awk` de dédoublonnage +
  `mv` atomique) et `scripts/setup.ps1` (normalise en LF **tous** les fichiers
  texte de `~/.nixlab-setup` avant `install`). Côté Nix,
  `modules/container-base.nix` retire aussi le `\r` final des clés lues.
- `authorized_keys` sans saut de ligne final : un `>>` colle la nouvelle clé à
  la dernière ligne. `bootstrap-windows.ps1` insère un `\n` si le fichier est
  non vide et ne finit pas par un saut de ligne, après le test de doublon
  `grep -Fxq` ; conserver ce test et les modes 700/600.
- PowerShell → Bash : quoter les résultats de `dirname` dans les commandes
  distantes (`"$(dirname '…')"`), sinon un chemin contenant des espaces est
  découpé et `mkdir`/clone échouent ; appliqué dans `setup.ps1` et
  `bootstrap-windows.ps1`.
- `flake.regenerate-lock` n'existe dans **aucune** version de Nix (attribut
  halluciné) : un tel bloc dans `flake.nix` fait échouer toute évaluation du flake.
- `nix flake check` / `nix build .#…` sans `--impure` échouent ou n'évaluent pas
  la même chose (import absolu de `hardware-configuration.nix`, env
  `NIXLAB_SSH_HOST`/`NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE`) : toujours
  `--impure`, avec `scripts/lab.env` chargé (§10, §12).
- Rollout conteneur : `container-base.nix` est dans `nixlab-base` **et**
  `vault-01` ; sans `deploy.sh image` (ou `all`), l'image Incus reste périmée
  pour les prochaines instances ; `configs` met à jour `vault-01` existant.
- `send_to_terminal` ne peut pas envoyer de caractères de contrôle (Ctrl+C, Échap) :
  éditeurs interactifs infranchissables → tuer le processus depuis une autre session
  puis finaliser avec `git commit --no-edit` / `GIT_EDITOR=true`.
- Bash `set -u` : les affectations d'un même `local a=… b="${a}…"` étendent toutes
  les références avant affectation → « unbound variable ». Une affectation par
  ligne (bug attrapé par le harnais simulé de `scripts/backup.sh`).
- `incus storage volume snapshot restore` sur le volume de `vault-01` exige que
  l'instance soit arrêtée (volume non utilisé) → `restore` arrête `vault-01`,
  restaure, redémarre et vérifie le HTTP local ; si la restauration échoue,
  l'instance reste arrêtée (erreur visible, aucun redémarrage automatique).
- **Ne jamais planifier la sonde de santé légère à :00** : le snapshot froid
  horaire (`nixlab-vault-snapshot.timer`, `OnCalendar=hourly`,
  `AccuracySec=1min`) arrête Vaultwarden quelques secondes à :00 (observé
  02:00:04–02:00:09 et 03:00:22–03:00:28). Une sonde lancée en même temps reçoit
  un `502` transitoire sur `https://vault.nixlab.qenta.fr:443` et déclenche une
  fausse alerte « Caddy inaccessible ». Défaut corrigé : `health.schedule` =
  `*:3/15` (:03/:18/:33/:48), après la fenêtre froide même avec le retard
  `AccuracySec` du snapshot ; le watchdog reste à `*:2/5`.
- **Un code 2 d'avertissement n'est pas un échec en cascade** :
  `nixlab-health-deep.service` sort en code 2 quand un seuil d'avertissement est
  franchi (ex. `/` à 81 % ≥ 80 %) ; systemd marque alors le oneshot `failed`
  jusqu'à son prochain succès (une semaine). Le contrôle léger doit ignorer ce
  `exit-code 2` (sinon chaque tick de 15 min échoue sur « dernière exécution
  planifiée en échec » et alerte en boucle après le cooldown de 6 h) ; il
  enregistre aussi `LAST_DEEP_OK_EPOCH` pour un deep terminé en code 2, la tâche
  s'étant bien exécutée. Après correction de la cause, `systemctl reset-failed
  nixlab-health-deep.service` nettoie l'état `failed` résiduel.
- **Espace disque après des déploiements répétés** : chaque `deploy.sh host`
  crée une génération NixOS (et des chemins de store) ; le disque hôte de 32 G
  est passé de 76 % à 81 % après une série de rebuilds le 2026-12-20 (alerte
  disque réelle, pas un faux positif). Lancer `./scripts/cleanup.sh --dry-run`
  puis `./scripts/cleanup.sh` (garde courant + précédent, GC du store) après une
  rafale de déploiements ; ne pas relever `diskWarnPercent` pour masquer.
  Le 2026-12-20, le nettoyage a supprimé les générations 8 à 14, une image Incus
  temporaire et les caches avant GC.
- **Socket systemd `Accept=yes` et service d'envoi** : le service de notification
  hérite du socket en stdin/stdout ; seul le protocole `OK`/`ERR` doit sortir
  sur stdout, tous les journaux vont sur stderr (`StandardError=journal`). Le
  relais lit la dernière ligne non vide de la réponse `socat` ; un service qui
  journalise sur stdout casse le protocole. Les événements JSON sont écrits en
  `.tmp` puis `mv` dans `inbox/` (jamais lus à moitié) ; un fait refusé par
  Telegram reste dans `inbox/` et est réessayé sans consommer le cooldown.
- **Dossier d'événements partagé** : tmpfiles crée `/var/lib/nixlab-events` et
  ses sous-dossiers en `2770 root:nixlab-events` (setgid) pour que les fichiers
  publiés par le trap (DynamicUser + groupe) ou par santé/watchdog (root)
  restent accessibles au relais. `ProtectSystem=strict` exige
  `ReadWritePaths` explicite pour le dossier ; le trap n'a que `inbox/` en
  écriture et le relais écrit dans tout le dossier (`archive/`, `dead-letter/`).
  Un test local rapide : `tests/events-journal.sh` (doublures `socat`/`curl`).
- **`%n` et `systemd-run`** : dans une vraie unité,
  `OnFailure=nixlab-event-trap@%n.service` se résout correctement et le trap
  reçoit `%i` = unité complète (testé avec une unité temporaire sous
  `/run/systemd/system/` : `nixlab-test-onfailure.service` → trap
  `nixlab-event-trap@nixlab-test-onfailure.service.service`). En revanche
  `systemd-run --property=OnFailure=…@%n.service` n'étale pas `%n` (unité
  invalide) : fournir explicitement `…@<unité>.service.service`. `/bin/false`
  n'existe pas sur NixOS minimal : utiliser `/run/current-system/sw/bin/false`.

---

## 12. Validation (checklist avant de déclarer un changement terminé)

Sur l'hôte NixLab (jamais depuis le poste Windows) :

```bash
. ./scripts/lab.env    # requis par --impure
nix flake check --impure
nix build --impure .#nixosConfigurations.homelab-01.config.system.build.toplevel
nix build --impure .#nixosConfigurations.nixlab-base.config.system.build.tarball
nix build --impure .#nixosConfigurations.vault-01.config.system.build.toplevel
nix eval --raw --impure --file scripts/facts.nix
bash -n scripts/health.sh scripts/backup.sh scripts/deploy.sh scripts/watchdog.sh scripts/notify.sh scripts/event.sh scripts/event-relay.sh
bash tests/events-journal.sh   # régression locale du journal d'événements (doublures, aucun envoi)
```

Après un déploiement explicitement demandé :

```bash
./scripts/deploy.sh verify
# bloquant : état systemd running, vaultwarden/caddy actifs, TLS public sans -k,
# redirection 301 + destination, négatif 8222, exposition Incus (loopback + 403
# bridge), /alive, capacité, timers/fraîcheur/absence prolongée ; Tailscale si
# configuré ; site IP/CA non contrôlé
sudo nixlab-health                    # léger : 0 OK, 1 échec, 2 avertissement
sudo nixlab-health --deep             # + drill dernier snapshot + check-remote
systemctl list-timers 'nixlab-health*' 'nixlab-vault-*'
systemctl is-failed nixlab-health.service nixlab-health-deep.service
```

Nettoyage (hôte, sur demande explicite) :

```bash
bash -n scripts/cleanup.sh scripts/deploy.sh scripts/health.sh
./scripts/cleanup.sh --dry-run          # plan seul
./scripts/cleanup.sh                    # purge ; courant + précédent conservés
nix-env --profile /nix/var/nix/profiles/system --list-generations                 # hôte
incus exec vault-01 -- nix-env --profile /nix/var/nix/profiles/system --list-generations
./scripts/deploy.sh verify              # services/TLS intacts
```

Contrôles SSH (clés uniquement, root refusé) :

```bash
# Hôte
sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin|permitemptypasswords|allowusers|logingracetime) '
# attendu : passwordauthentication no / kbdinteractiveauthentication no /
#           permitrootlogin no / permitemptypasswords no / allowusers admin /
#           logingracetime 30
ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password admin@<ip> true   # refus sans demande de mot de passe
ssh -o BatchMode=yes root@<ip> true                                                   # refus (root SSH désactivé)
# Conteneur
incus exec vault-01 -- sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication|permitrootlogin) '
# attendu : permitrootlogin no / passwordauthentication no / kbdinteractiveauthentication no
incus exec vault-01 -- sudo -l -U admin | grep 'NOPASSWD: ALL'
incus exec vault-01 -- sh -c "grep -RhE 'NOPASSWD|^%wheel' /etc/sudoers /etc/sudoers.d 2>/dev/null"
# attendu : une seule règle NOPASSWD (admin) ; aucune règle %wheel … NOPASSWD
```

Pare-feu, DNS/DHCP et NAT :

```bash
sudo nft list chain inet nixos-fw input-allow
# hôte : 22/80/443/8443 globaux ; DNS 53 tcp/udp + DHCP 67 udp seulement sur incusbr0 ; ICMP echo (allowPing)
incus exec vault-01 -- nft list chain inet nixos-fw input-allow
# vault-01 : « ip saddr 10.20.10.1 tcp dport { 22, 8222 } accept » (source gateway seule)
incus network show incusbr0 | grep -E 'ipv4\.(address|nat)'   # 10.20.10.1/24, ipv4.nat: true
incus exec vault-01 -- resolvectl status | grep -A1 'DNS Servers'   # 10.20.10.1
incus exec vault-01 -- curl -fsS --max-time 10 https://example.com/ >/dev/null   # DNS + NAT sortant
# Un conteneur créé depuis l'image nixlab-base (DHCP) valide en plus le bail DHCP.
```

TLS (sans `-k` pour le public) et UI Incus :

```bash
curl -fsS --max-time 10 https://vault.<domaine>/ >/dev/null           # ACME DNS-01 validé
curl -fsS --max-time 10 https://incus.<domaine>:8443/ >/dev/null      # LAN/Tailscale, attendu 200
curl -sS -o /dev/null -w '%{http_code}\n' --max-time 10 https://incus.<domaine>:8443/   # source externe : 403
# Depuis vault-01 (bridge) : 403 attendu ; LAN/Tailscale/loopback → 200
incus exec vault-01 -- curl -ksS --max-time 10 --resolve incus.<domaine>:8443:<HOST_LAN_IP> -o /dev/null -w '%{http_code}\n' https://incus.<domaine>:8443/
# Accès par IP via CA interne (site tls internal, hors verify ; ne jamais copier root.key) :
sudo cat /var/lib/caddy/.local/share/caddy/pki/authorities/local/root.crt > /tmp/nixlab-caddy-root.crt
curl --cacert /tmp/nixlab-caddy-root.crt -fsS --max-time 10 https://<HOST_LAN_IP>/ >/dev/null
sudo ss -ltnp | grep ':8443'   # Caddy hostLanIp:8443 ; incusd 127.0.0.1:8443 uniquement
```

Contrôles Tailscale (hôte, uniquement si la clé est installée) :

```bash
sudo test -s /etc/nixlab/tailscale.authkey && systemctl is-active tailscaled
sudo tailscale status --json --peers=false | jq -r .BackendState   # attendu : Running
sudo tailscale status | head -n1   # nom attendu : nixlab
sudo tailscale ip --4              # IPv4 souhaitée : 100.64.2.254 (avertissement seulement, non imposable par l'hôte)
systemctl cat tailscaled-autoconnect.service | grep -F ConditionPathExists
# attendu : ConditionPathExists=/etc/nixlab/tailscale.authkey
systemctl cat tailscaled-set.service | grep -F -- '--ssh'
# attendu : la ligne tailscale set … contient « --hostname=nixlab --ssh »
systemctl cat tailscaled-set.service | grep -F ConditionPathExists
# depuis une autre machine du tailnet (ACL « ssh » requise, idéalement users: ["admin"]) :
ssh admin@nixlab              # ou ssh admin@100.64.2.254
# activation/renouvellement sans rebuild après avoir déposé la clé sur l'hôte :
./scripts/deploy.sh tailscale
# après une nouvelle clé ou une perte d'état : sudo tailscale logout ; ./scripts/deploy.sh tailscale
```

Fichier matériel (hôte uniquement, hors dépôt) :

```bash
test -s /etc/nixos/hardware-configuration.nix
git ls-files hosts/homelab-01/hardware-configuration.nix   # doit ne rien renvoyer (depuis la racine du clone)
```

Contrôles de sauvegarde sur l'hôte (une fois `backup.conf` fourni) :

```bash
sudo nixlab-vault-backup list
sudo systemctl start nixlab-vault-snapshot.service   # puis list : snapshot nixlab-hourly-<UTC>
sudo nixlab-vault-backup drill                        # PRAGMA integrity_check=ok
sudo systemctl start nixlab-vault-export.service      # puis vérifier chaque cible + sha256
sudo nixlab-vault-backup restore-archive <cible> <clé-privée-SSH|age>   # drill hors site (SHA-256 + SQLite)
systemctl list-timers 'nixlab-vault-*'
```

Contrôles Telegram sur l'hôte (une fois `/etc/nixlab/telegram.env` installé) :

```bash
sudo nixlab-notify --test                                   # message reçu sur le téléphone
systemctl status nixlab-event-relay.service nixlab-notify.socket
systemctl cat nixlab-notify@.service | grep -E 'LoadCredential|DynamicUser|StandardInput'
systemctl cat nixlab-health.service nixlab-health-deep.service nixlab-vault-snapshot.service nixlab-vault-export.service nixlab-schedule-watchdog.service | grep 'OnFailure='
systemctl cat nixlab-health.timer nixlab-health-deep.timer nixlab-vault-snapshot.timer nixlab-vault-export.timer nixlab-schedule-watchdog.timer | grep 'OnFailure='
# attendu : OnFailure=nixlab-event-trap@%n.service sur les services, minuteries et le watchdog
sudo systemd-run --wait --unit=nixlab-test --property=OnFailure=nixlab-event-trap@nixlab-test.service.service --property=Type=oneshot /run/current-system/sw/bin/false
# attendu : fait unit.failed dans inbox/ puis archive/ après passage du relais ;
#           puis sudo systemctl reset-failed nixlab-test.service
sudo ls -la /var/lib/nixlab-events/inbox /var/lib/nixlab-events/archive
journalctl -u nixlab-event-relay -u 'nixlab-notify@*'        # relais + envoi
sudo nixlab-event publish test.ok nixlab-event.service       # fait silencieux archivé
bash tests/events-journal.sh                                 # régression locale sans envoi réel
sudo nixlab-health                                        # doit inclure « tâches planifiées » et « dernier contrôle approfondi »
sudo nixlab-health --deep                                 # enregistre LAST_DEEP_OK_EPOCH dans health-state.env
systemctl list-timers 'nixlab-*' --all                    # 5 minuteries actives (health, deep, snapshot, export, watchdog)
systemctl is-failed nixlab-schedule-watchdog.service      # inactive/success attendu
```

Pour un changement localisé, valider d'abord la seule configuration ou étape
concernée ; n'escalader vers la checklist complète que si nécessaire. Avant
commit, vérifier les fins de ligne (`git diff --check`, aucun `\r`).

Localement (Windows) : `bash -n scripts/*.sh` si Bash est disponible, sinon
relecture statique ; vérifier que `hosts/homelab-01/hardware-configuration.nix`
n'est pas suivi par Git. L'absence d'hôte Incus empêche de conclure à un
déploiement réel réussi — le dire explicitement plutôt que de prétendre au
contraire.

---

## 13. Glossaire

| Terme | Définition |
| --- | --- |
| **Clôture (closure)** | Ensemble transitif des dérivations Nix nécessaires à un système ; copiée de l'hôte vers l'instance par `nix copy`. |
| **Toplevel** | Dérivation racine d'un système NixOS (`system.build.toplevel`) activée par `switch-to-configuration`. |
| **Tarball** | Artefact `system.build.tarball` de `nixlab-base` : archive NixOS importable dans Incus. |
| **Preseed** | Configuration déclarative passée à `incus admin init` (bridge, pool, profil) dans `hosts/homelab-01/incus.nix`. |
| **Volume Incus** | Volume de stockage persistant attaché à une instance (ici `nixlab-vaultwarden`). |
| **Contrôle négatif** | Vérification qu'une exposition **ne doit pas** exister (ex. `HOST_LAN_IP:8222` injoignable). |
| **Matcher `@admin`** | Condition Caddy `remote_ip private_ranges 100.64.0.0/10` (RFC 1918, loopback, ULA, Tailscale) autorisant le proxy vers `incusd` ; `@bridge` (bridge) et le repli renvoient `403`. |
| **`hardware-configuration.nix`** | Fichier matériel propre à l'hôte, généré dans `/etc/nixos/` et importé par chemin absolu ; jamais copié dans le dépôt. |
| **Évaluation impure** | Évaluation Nix lisant l'environnement hôte (`NIXLAB_SSH_HOST`, `NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE`) et important `/etc/nixos/hardware-configuration.nix` par chemin absolu ; d'où `--impure` pour `nix flake check`, `nix build` et `facts.nix`. |
| **Rebuild scopé (atomique)** | Reconstruction limitée au périmètre modifié (étape `deploy.sh` et configuration concernées), en réutilisant l'état/les artefacts inchangés ; bascule atomique des fichiers critiques par temporaire + `mv`. |
| **Sans rollback automatique** | Aucune annulation automatique dans le code ; `cleanup.sh` garde toujours courant + précédent ; remise à zéro sur l'hôte puis reconstruction depuis le dépôt. |
| **Génération de secours** | Génération NixOS précédente (plus grand numéro < courante) conservée par `cleanup.sh` : hôte (profil `/nix/var/nix/profiles/system`, entrée GRUB), `vault-01` et `assistant-01` ; rollback manuel (`nixos-rebuild switch --rollback` hôte). |
| **Snapshot froid** | Snapshot Btrfs COW du volume Vaultwarden pris service `vaultwarden` arrêté (puis `sync`), avec redémarrage systématique du service par trap ; fenêtre d'indisponibilité de quelques secondes. |
| **Cible distante** | Bloc INI `[nom]` non commenté de `/etc/nixlab/backup.conf` (réglages rclone + `path` + `day` facultatif, 1 par défaut) ; ajout, suppression et modification hors dépôt sans changer le code. Un backend rclone `type = kdrive` ou une URL WebDAV `*.connect.kdrive.infomaniak.com` active le mode kDrive : fichier stable `-latest`, versionning serveur, aucune purge, `day` ignoré. |
| **Archive full** | Export complet autonome (tar → zstd → chiffrement age) du dernier snapshot froid, envoyé quotidiennement à chaque cible active déclarée dans `/etc/nixlab/backup.conf` ; aucune dépendance incrémentale. Nom daté pour les cibles classiques, nom stable `-latest` pour kDrive. |
