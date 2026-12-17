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
| Projet | Homelab NixOS + Incus : Caddy (hôte) + Vaultwarden (conteneur) |
| Hôte | `homelab-01`, NixOS headless, nixpkgs `nixos-26.11` (épinglé dans `flake.lock`) |
| Matériel | `/etc/nixos/hardware-configuration.nix` sur l'hôte uniquement, importé par chemin absolu ; jamais copié dans le dépôt |
| Instance | `vault-01` (conteneur LXC NixOS), Vaultwarden sur `0.0.0.0:8222` |
| Domaine de base | `nixlab.qenta.fr` → `https://vault.nixlab.qenta.fr:443`, `https://incus.nixlab.qenta.fr:8443` (UI/API restreinte LAN/VPN, `403` sinon) |
| Réseau Incus | bridge `incusbr0`, `10.20.10.0/24`, passerelle `10.20.10.1`, `vault-01` = `10.20.10.20` |
| Réseau hôte | tout automatique via DHCP (adresse, passerelle, DNS) ; seule l'IP de l'hôte est définie dans la conf (`NIXLAB_SSH_HOST`, réservation DHCP) |
| Rollback / état | aucun rollback dans le code : toute remise à zéro est faite directement sur l'hôte puis reconstruite sainement depuis le dépôt |
| Rebuild | optimisé et scopé : ne reconstruire que le modifié (étapes `deploy.sh`, cache Nix, SHA-256 image), écritures atomiques |
| Fins de ligne | LF partout, anciens et nouveaux fichiers (attention aux `\r` Windows, notamment clés : normalisation type `bootstrap-host.sh` et `setup.ps1` avant `install`) |
| Image de base | alias Incus `nixlab-nixos` (tarball NixOS, `system.build.tarball`) |
| Stockage | pool Incus Btrfs `nixlab-btrfs` (8 GiB), volume `nixlab-vaultwarden` → `/var/lib/vaultwarden` |
| Sauvegardes | snapshot froid horaire local Btrfs (168 max, 7 j max) ; export full quotidien chiffré `age` vers les cibles distantes actives déclarées hors dépôt dans `/etc/nixlab/backup.conf` (fichier INI unique : blocs `[nom]` non commentés = réglages rclone + `path` + `day`, `pass` obscurci au déploiement, au moins un bloc actif, ajout/suppression/modification libres) avec garde de fraîcheur ; CLI `nixlab-vault-backup` (`snapshot`/`export-daily`/`drill`/`restore`/`restore-archive`) ; `verify` bloquant sur timers et fraîcheur par cible |
| Admin | utilisateur `admin` (SSH **clés uniquement** sur l'hôte et les conteneurs ; mot de passe réservé à `sudo` et à la console Proxmox/ttyS0 ; sudo wheel sans mot de passe dans les conteneurs) |
| Déploiement | `./scripts/deploy.sh <étape>` — étapes : `host image instances secrets configs verify all` |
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
  `backup.conf` s'il existe) avant leur `install` ; ne jamais committer de CRLF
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
  `admin@<NIXLAB_SSH_HOST>`. **SSH hôte en clés uniquement** :
  `PasswordAuthentication` et `KbdInteractiveAuthentication` à `false` via
  `lib.mkDefault` (surcharge locale non versionnée possible pour l'accès de
  secours) ; le mot de passe `admin` reste réservé à `sudo` et à la console
  Proxmox/ttyS0. Commandes non interactives :
  `ssh -o BatchMode=yes admin@<ip> '...'`.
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
              │         └─ @admin remote_ip private_ranges 100.64.0.0/10 ; sinon 403
              ├─ incusd : cycle de vie des instances (pas d'agent invité en LXC)
              ├─ pool Incus « nixlab-btrfs » (Btrfs, 8 GiB)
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
- Le port `8222` est ouvert dans le pare-feu du conteneur pour le trafic du bridge
  uniquement ; contrôle négatif explicite dans `deploy.sh verify` sur `HOST_LAN_IP:8222`.
- Pare-feu hôte : `22` (SSH, clés uniquement), `80` (redirection HTTPS), `443`
  (Vaultwarden), `8443` (interface Incus). `8443` reste ouvert car c'est **Caddy**
  qui écoute sur `hostLanIp` (accès LAN/VPN et contrôle `verify`) ; le démon
  `incusd` n'écoute que sur `127.0.0.1:8443`. Ne pas retirer `8443` sans revoir
  Caddy et `verify`.
- **UI/API Incus** : le site Caddy `incus.<domaine>:8443` n'autorise que
  `@admin remote_ip private_ranges 100.64.0.0/10` (RFC 1918, loopback, ULA +
  plan Tailscale) → `reverse_proxy https://127.0.0.1:8443` ; toute autre source
  reçoit `403` (`handle { respond 403 }`). `remote_ip` porte sur l'IP source
  réelle du pair (pas `X-Forwarded-For`).
- **SSH** : clés uniquement sur l'hôte comme dans les conteneurs
  (`PasswordAuthentication` et `KbdInteractiveAuthentication` à `false` via
  `lib.mkDefault`, surcharge locale possible) ; le mot de passe `admin` reste
  pour `sudo` et la console Proxmox/ttyS0 (accès de secours).
- TLS : domaines publics via plugin DNS **Infomaniak** (challenge DNS-01, token dans
  `/etc/nixlab/caddy.env`) ; accès par IP de l'hôte via CA interne (`tls internal`,
  site qualifié par IP + redirection `http://IP` → HTTPS ; `skip_install_trust`).
  `verify` utilise `-k` ; la racine de la CA interne peut nécessiter une installation
  manuelle sur les clients.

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
  export`) après garde de fraîcheur (refus si plus vieux que
  `nixlab.backup.maxSnapshotAgeSeconds`, 2 h) et préflight `rclone mkdir` par
  cible, compresse (`zstd`), chiffre avec `age --recipients-file` sur
  `/etc/nixlab/age-recipient.pub` (fichier de destinataires : clé **publique** SSH
  de l'opérateur ou clé `age1…`, une par ligne, provisionné hors dépôt) et envoie
  l'archive full autonome
  `nixlab-vaultwarden-full-<AAAAMMJJ>.tar.zst.age` + `.sha256` par `rclone`
  (upload `.part` puis renommage) vers chaque cible active de `/etc/nixlab/backup.conf`
  (fichier INI unique : chaque bloc `[nom]` non commenté porte les réglages
  rclone + `path` = sous-chemin du remote + `day` = rétention en archives
  quotidiennes ; lignes/blocs commentés ignorés ; ex. `[lan]` SMB3 day=7, bloc
  `[webdav]` commenté par défaut). Ajouter, modifier ou supprimer un stockage =
  éditer `~/.config/nixlab/backup.conf` sur l'hôte puis `deploy.sh host` (aucun
  code à changer ; `pass` en clair dans le fichier déployé est obscurci par
  rclone par `deploy.sh host`). Chaque cible est
  tentée indépendamment ; aucune purge avant upload OK ; seuls les fichiers préfixés
  `${FULL_PREFIX}-<date>.tar.zst.age` sont gérés (les autres fichiers sont ignorés).
  Les derniers succès sont consignés dans l'état non secret
  `/var/lib/nixlab/backup-state.env` (écrit atomiquement).
- **Restauration** : `nixlab-vault-backup drill [snapshot]` (non destructif :
  export, extraction, `PRAGMA integrity_check` SQLite, clés RSA) et
  `nixlab-vault-backup restore <snapshot>` (explicite : arrêt de `vault-01`,
  `incus storage volume snapshot restore`, redémarrage, vérif HTTP). Aucun
  rollback automatique. Hors site : `nixlab-vault-backup restore-archive
  <cible|fichier> [<clé-privée-SSH|age>] [<dossier-sortie>]` (`<cible>` = nom
  déclaré dans `backup.conf`) télécharge,
  vérifie `sha256sum -c`, déchiffre `age`, décompresse `zstd`, extrait et contrôle
  SQLite (la clé privée SSH de l'opérateur ou clé age n'est jamais stockée sur
  l'hôte : argument ou `NIXLAB_AGE_IDENTITY_FILE`). Appliquer ensuite via
  `incus storage volume import` (ou extraction/réinjection dans le volume).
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

---

## 5. Composition Nix

`flake.nix` définit trois configurations (`nixosConfigurations`) :

| Configuration | Rôle | Artefact |
| --- | --- | --- |
| `homelab-01` | Système hôte (Caddy, Incus, SSH, pare-feu) | `system.build.toplevel` |
| `nixlab-base` | Image NixOS minimale, modèle des instances Incus | `system.build.tarball` |
| `vault-01` | Configuration de l'instance Vaultwarden | `system.build.toplevel` |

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
- `checks` du flake : force l'évaluation complète des trois configurations
  (`nix flake check` attrape les erreurs de syntaxe et les assertions).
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
  bruyant, aucun fallback codé en dur) — exception : le paquet Nix
  `nixlab-vault-backup` (unités des timers) reçoit les constantes `cfg.*` injectées
  au build par le module hôte, sans `nix eval` à l'exécution. L'évaluation est
  impure car `nixlab.network.hostLanIp` lit `NIXLAB_SSH_HOST` depuis
  l'environnement (`.ssh/connections.conf`).
- `lab.env` charge aussi `.ssh/connections.conf` (paramètres SSH locaux, ignoré
  par Git) ; les variables locales peuvent remplacer les valeurs du flake.
- `facts.nix` émet aussi `SNAPSHOT_PREFIX`, `FULL_PREFIX`, `LOCAL_KEEP`,
  `MAX_SNAPSHOT_AGE`, `MAX_ARCHIVE_AGE` (options `nixlab.backup.*`). Les cibles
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
| `image.alias` | `nixlab-nixos` |
| `image.volume` | `nixlab-vaultwarden` |
| `image.pool` / `poolSize` | `nixlab-btrfs` / `8GiB` |
| `vaultwardenPort` | `8222` (interne, jamais publié) |
| `incusUiPort` | `8443` (écoute `127.0.0.1:8443` du démon, backend Caddy) |
| `vaultPublicPort` / `incusPublicPort` | `443` / `8443` (Caddy sur `hostLanIp` ; site Incus restreint `@admin`, `403` sinon) |
| `adminUser` | `admin` |
| `backup.snapshotPrefix` / `backup.fullPrefix` | `nixlab-hourly` / `nixlab-vaultwarden-full` |
| `backup.localKeep` | `168` (7 j × 24 h) |
| `backup.dailySchedule` | `*-*-* 02:15:00` (OnCalendar systemd, heure locale) |
| `backup.maxSnapshotAgeSeconds` / `backup.maxArchiveAgeSeconds` | `7200` (2 h) / `93600` (26 h) |

Assertions du module : CIDR contenant un point, domaine sans schéma ni sous-domaine,
rétention locale (`localKeep`) et seuils de fraîcheur (`maxSnapshotAgeSeconds`,
`maxArchiveAgeSeconds`) ≥ 1. Les rétentions par cible distante (`rétention` dans
`backup.conf`) sont validées par `scripts/backup.sh` et `setup.ps1`.

---

## 7. Arborescence et responsabilités

```text
flake.nix                          Composition des 3 configurations NixOS
flake.lock                         Épinglage nixpkgs (suivi Git)
modules/common.nix                 Options nixlab.* partagées (source de vérité)
modules/container-base.nix         Socle NixOS des conteneurs
hosts/homelab-01/configuration.nix Composition système de l'hôte (admin, Caddy, pare-feu, SSH clés seules, restriction UI Incus)
hosts/homelab-01/networking.nix    Réseau LAN hôte : NetworkManager en DHCP intégral, aucune IP/passerelle/DNS statique
hosts/homelab-01/incus.nix         Daemon, preseed (bridge, pool, profil), écoute loopback uniquement
hosts/homelab-01/backup.nix        Sauvegardes : timers systemd (snapshot horaire + export full quotidien) et CLI nixlab-vault-backup
containers/base/configuration.nix  Modèle d'image minimal (DHCP)
containers/vaultwarden/configuration.nix  Vaultwarden :8222, réseau statique, pare-feu
scripts/facts.nix                  Conversion options flake → affectations shell
scripts/lab.env                    Environnement partagé des scripts (exige nix eval)
scripts/lib.sh                     Helpers : log/log_warn/die/require_cmd/instance_ready/
                                   wait_instance/incus_instance_ip/volume_path/age_pub
scripts/bootstrap-host.sh          Préparation hôte : Nix flakes, clés SSH conteneurs, hardware-configuration.nix généré s'il manque
scripts/build-image.sh             Build tarball → extraction rootfs → import Incus (sudo)
scripts/deploy.sh                  Orchestration : host image instances secrets configs verify all
scripts/backup.sh                  CLI nixlab-vault-backup : snapshot froid, export-daily vers cibles déclarées, drill, restore, restore-archive, list
scripts/setup.ps1                  Parcours PowerShell de préparation + déploiement complet (clé publique destinataire, backup.conf ; normalise en LF tous les fichiers transférés)
scripts/bootstrap-windows.ps1      Bootstrap Windows : clone distant (dirname quoté), clé Ed25519, ajout sûr dans authorized_keys (saut de ligne), alias ssh nixlab
scripts/provision-ssh.sh           Provisionnement des paramètres SSH et de la clé publique
secrets/caddy.env.example          Exemple sans secret du token DNS Caddy
secrets/backup.conf.example        Gabarit INI unique : blocs [nom] (rclone + path + day ; pass en clair, LAN seul par défaut, WebDAV commenté)
.ssh/connections.conf.example      Modèle des paramètres SSH locaux (ignoré par Git)
quality/                           Dossier local ignoré Git — exclu de l'analyse agent (§2) sauf demande explicite
reference_docs/                    Dossier local ignoré Git — exclu de l'analyse agent (§2) sauf demande explicite
.githooks/pre-commit              Hook : connexions, secrets, LF/whitespace, structure backup.conf, syntaxe Bash/PowerShell/Nix
```

- `hardware-configuration.nix` **n'est pas dans l'arborescence du dépôt** : il
  vit uniquement sur l'hôte dans `/etc/nixos/hardware-configuration.nix`
  (généré par `nixos-generate-config`), importé par chemin absolu dans
  `hosts/homelab-01/configuration.nix`. Jamais copié ni commité (UUID disque
  spécifique à la machine) ; `bootstrap-host.sh` et `deploy.sh host` le génèrent
  s'il manque, `deploy.sh host` échoue s'il reste absent.
- Hypothèses matérielles propres à cette machine : GRUB `/dev/sda`, NAT `ens18`.
- `TRUSTED_PROXIES` dans `containers/vaultwarden/configuration.nix` recopie des
  valeurs réseau existant dans `common.nix` : duplication connue, à dériver de
  `nixlab.*` lors d'une prochaine modification (§11).

---

## 8. Scripts : contrat par étape (`deploy.sh`)

Chaque script d'exploitation source `scripts/lab.env` (relatif à son emplacement)
puis `scripts/lib.sh` ; exception : `scripts/backup.sh` accepte aussi le mode
empaqueté par Nix (`hosts/homelab-01/backup.nix` injecte `cfg.*` en variables
d'environnement et source `lib.sh` avant lui — aucune valeur recopiée). Ordre sûr
de `all` : **`host → image → instances → secrets → configs → verify`** (secrets
*avant* configs : l'`EnvironmentFile` sans « - » ferait échouer le boot du service
si l'env était absent).

| Étape | Effet | Préconditions |
| --- | --- | --- |
| `host` | Vérifie `/etc/nixos/hardware-configuration.nix` et le génère via `nixos-generate-config` s'il manque (jamais copié dans le dépôt ; échec s'il reste absent), applique la config NixOS de l'hôte (`nixos-rebuild`), installe `/etc/nixlab/caddy.env` (0600), `/etc/nixlab/age-recipient.pub` (0644, clé **publique** SSH de l'opérateur depuis `~/.config/nixlab/backup-recipient.pub` ou `NIXLAB_OPERATOR_PUBLIC_KEY_FILE`) et, s'il existe, `/etc/nixlab/backup.conf` (0640 root:wheel, cibles + rclone) depuis `~/.config/nixlab/` | `nixos-generate-config` et `nixos-rebuild` sur l'hôte ; `secrets/caddy.env` présent sur le poste ; sudo via tty ; fichier de sauvegarde optionnel (avertissement s'il manque) |
| `image` | Build tarball, compare SHA-256 avec l'image Incus, extrait `rootfs/` + import si changé | Nix sur l'hôte ; import = euid root (sudo) |
| `instances` | Crée `vault-01` + volume `nixlab-vaultwarden` monté sur `/var/lib/vaultwarden` | Image `nixlab-nixos` importée |
| `secrets` | Génère `ADMIN_TOKEN` aléatoire sur l'hôte (`~/.config/nixlab/vaultwarden.env`, 0600) et le pousse dans l'instance (0600) | Instance démarrée |
| `configs` | Build toplevel `vault-01`, `nix copy` de la clôture par SSH vers l'IP Incus, activation via `incus exec` + `switch-to-configuration` | Clés SSH conteneurs en place ; secret déjà distribué |
| `verify` | Contrôles fonctionnels bout en bout, **y compris contrôle négatif** `HOST_LAN_IP:8222` ; contrôles **bloquants** des sauvegardes (minuteries actives, services non en échec, fraîcheur snapshot ≤ `maxSnapshotAgeSeconds` et de chaque cible active déclarée dans `/etc/nixlab/backup.conf` ≤ `maxArchiveAgeSeconds` via `/var/lib/nixlab/backup-state.env`, avertissement si aucun passage encore) et liste des snapshots locaux | Déploiement effectué |
| `all` | Les six étapes dans l'ordre | Réservé à l'installation / déploiement complet |

- Pour un changement applicatif courant : `./scripts/deploy.sh configs` seul.
- `bootstrap-host.sh` et `deploy.sh host` génèrent
  `/etc/nixos/hardware-configuration.nix` s'il manque ; `deploy.sh host` échoue
  (`die`) s'il reste absent. Aucune copie dans le dépôt.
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
- **Aucun rollback dans le code** : les scripts ne prévoient ni annulation ni
  retour arrière. Pour réinitialiser un état, effectuer l'opération destructive
  directement sur l'hôte (supprimer l'image, l'instance, le volume ou le fichier
  d'état concerné), puis reconstruire sainement depuis le dépôt avec l'étape
  `deploy.sh` adaptée.
- Incus attend un **répertoire** extrait `rootfs/`, pas un fichier nommé `rootfs`.

### Sauvegardes hors déploiement (`scripts/backup.sh`)

`scripts/backup.sh` (nom système `nixlab-vault-backup` une fois empaqueté par
`hosts/homelab-01/backup.nix`) est le seul point d'entrée des sauvegardes ; il
n'ajoute aucune étape à `deploy.sh` (installation des unités/timers via l'étape
`host` existante). Sous-commandes : `snapshot`, `list`, `export-daily`,
`drill [snapshot]`, `restore <snapshot>`, `restore-archive <cible|fichier>
[clé-SSH|age] [dossier-sortie]`, `help` — voir §4 et §10.

- Fichier unique `/etc/nixlab/backup.conf` (0640 root:wheel, lisible par admin
  via le groupe `wheel` pour `verify`) : un bloc INI `[nom]` non commenté par
  cible (`nom` = remote rclone et clé d'état), contenant les réglages rclone
  (`type`, `host`, `user`, `pass` **obscurci**, …) + `path = sous-chemin` du
  remote (cible `nom:path`) + `day = rétention` (archives quotidiennes, entier ≥ 1).
  Les lignes et blocs commentés (`#`) sont ignorés : commenter un bloc `[nom]`
  désactive la cible. Le fichier source `~/.config/nixlab/backup.conf` contient
  `pass` en clair ; `deploy.sh host` l'obscurcit avec `rclone obscure` avant
  installation. Ajout/modification/suppression libres (éditer
  `~/.config/nixlab/backup.conf` puis `deploy.sh host`). `scripts/backup.sh`
  charge et valide les blocs actifs (nom `[a-z0-9][a-z0-9_-]*` unique sans
  collision `-`/`_`, `path` non vide, `day` entier ≥ 1), exige au moins un bloc
  actif, extrait pour rclone une config sans `path`/`day` (`rclone --config <(...)`,
  aucun fichier temporaire de secrets) et échoue si le destinataire
  `/etc/nixlab/age-recipient.pub` est absent/vide. Le chiffrement `age` est
  obligatoire ; ce fichier de destinataires accepte la clé publique SSH de
  l'opérateur (`ssh-ed25519 …`) ou une clé `age1…` (une par ligne).
- Upload : préflight `rclone mkdir` par cible ; `.part` puis renommage ; `sha256`
  téléversé à côté de l'archive ; purge de rétention (par cible, valeur `day`)
  seulement après upload vérifié et uniquement des fichiers
  `${FULL_PREFIX}-<date>.tar.zst.age` ; garde de fraîcheur dans `export-daily`
  (refus si dernier snapshot > `MAX_SNAPSHOT_AGE`) ; état non secret
  `/var/lib/nixlab/backup-state.env` mis à jour atomiquement (clés
  `LAST_EXPORT_<NOM>_*` par cible, lues par `verify`).

---

## 9. Secrets et persistance

| Secret | Origine | Emplacement | Notes |
| --- | --- | --- | --- |
| Token DNS Caddy | Poste de dev | `secrets/caddy.env` (ignoré Git) → `~/.config/nixlab/caddy.env` (hôte) → `/etc/nixlab/caddy.env` (0600) | Sans ce fichier, le setup s'arrête avant déploiement complet |
| `ADMIN_TOKEN` Vaultwarden | Généré sur l'hôte au premier passage | `~/.config/nixlab/vaultwarden.env` (0600) → instance `/etc/nixlab/vaultwarden.env` (0600) | Stable entre redéploiements ; rotation = remplacer le fichier + redistribuer |
| Clé SSH conteneurs | `bootstrap-host.sh` | `.ssh/` du poste ; clé publique agrégée via `NIXLAB_AUTHORIZED_KEYS_FILE` / `NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE` | Builds conteneur en `--impure` (lecture du fichier à l'évaluation) |
| Configuration sauvegardes distantes (fusionnée, contient les identifiants rclone) | Poste de dev | `secrets/backup.conf` (ignoré Git, `pass` en clair) → `~/.config/nixlab/backup.conf` → `/etc/nixlab/backup.conf` (0640 root:wheel, `pass` obscurcis par rclone, installé par `deploy.sh host`) | Fichier INI unique : blocs `[nom]` non commentés = réglages rclone + `path` + `day` ; lignes/blocs commentés ignorés ; gabarit `secrets/backup.conf.example` (LAN seul par défaut, WebDAV commenté) ; aucune clé en dur dans le dépôt ; jamais dans les journaux |
| Destinataire age (clé publique SSH opérateur, ou clé age1…) | Clé SSH du poste | `setup.ps1` copie la clé publique dans `~/.config/nixlab/backup-recipient.pub` → `/etc/nixlab/age-recipient.pub` (0644) par `deploy.sh host` (ou `NIXLAB_OPERATOR_PUBLIC_KEY_FILE` du clone) | Jamais dans Git ; fichier de destinataires age standard (clé SSH ou `age1…` par ligne) |
| Clé privée de connexion SSH de l'opérateur (ou clé age dédiée) | `bootstrap-windows.ps1` (clé SSH du poste) | Poste opérateur + gestionnaire de mots de passe (escrow) ; **jamais sur l'hôte** | Une seule clé privée contrôle l'accès SSH et le déchiffrement des archives (`age -d -i <clé privée SSH>`) ; indispensable au PRA ; `age` n'utilise pas ssh-agent (fournir le fichier de clé privée) |

- **Clé SSH opérateur réutilisée** : `age` supporte les clés SSH (`ssh-ed25519`,
  `ssh-rsa`) — chiffrement avec la clé publique, déchiffrement avec la clé privée.
  Un seul secret à protéger/escrower, mais sa compromission donne à la fois
  l'accès SSH et le déchiffrement des archives ; la conserver protégée dans le
  gestionnaire de mots de passe. Les clés SSH ne sont pas post-quantiques
  (avertissement `age` v1.4+) ; alternative : clé `age` dédiée.

- L'état non secret des derniers succès (`LAST_SNAPSHOT_*`, `LAST_EXPORT_<NOM>_*`
  avec `<NOM>` = nom de cible en majuscules, `-` → `_`) est dans
  `/var/lib/nixlab/backup-state.env` (0644, tmpfiles, écrit atomiquement par
  `scripts/backup.sh`) ; il ne contient aucun secret.
- Persistance : volume Incus `nixlab-vaultwarden` (pool `nixlab-btrfs`) monté sur
  `/var/lib/vaultwarden`. Survit au cycle de vie du conteneur. Sauvegardes :
  snapshots froids horaires locaux (`nixlab-hourly-*`, 168 max et 7 j max) et
  exports full quotidiens chiffrés hors site (rétention par cible dans
  `backup.conf`) ; un snapshot local n'est pas une sauvegarde hors site.
  Clé privée SSH de l'opérateur (ou clé age dédiée) et `ADMIN_TOKEN` doivent être
  escrowés hors hôte.
- `backup.conf` est créé vide en 0640 root:wheel par tmpfiles au boot (lisible
  par admin/wheel pour `verify`) ; `age-recipient.pub` en 0644 ; `deploy.sh host`
  installe `backup.conf` depuis `~/.config/nixlab/` s'il existe (sinon avertit :
  les exports hors site échouent tant que non configuré). `/etc/nixlab` est 0755
  pour la traversée par `deploy.sh verify`.
- Le service Vaultwarden charge `/etc/nixlab/vaultwarden.env` ; des tmpfiles créent
  le fichier vide à permissions restreintes avant le démarrage.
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
4. Pour les sauvegardes hors site : utiliser la clé SSH de connexion de l'opérateur
   (celle du poste, déjà en place), conserver la clé privée dans le gestionnaire de
   mots de passe. `setup.ps1` copie automatiquement la clé publique SSH dans
   `~/.config/nixlab/backup-recipient.pub` ; `deploy.sh host` l'installe dans
   `/etc/nixlab/age-recipient.pub` (destinataire age ; pour une clé age dédiée,
   remplacer ce fichier par une clé `age1…`). Renseigner `secrets/backup.conf` au
   format INI (gabarit `secrets/backup.conf.example`, LAN seul par défaut, WebDAV
   commenté) : chaque bloc `[nom]` non commenté déclare les réglages rclone + `path`
   = sous-chemin du remote + `day` = rétention en archives quotidiennes ; `pass`
   est écrit en clair dans ce fichier source et obscurci par `rclone obscure` lors
   de `deploy.sh host`. Commenter un bloc `[nom]` désactive la cible. `setup.ps1`
   transfère ce fichier unique ; sinon le copier dans `~/.config/nixlab/backup.conf`
   (0600). Pour ajouter, modifier ou supprimer une cible plus tard : éditer
   `~/.config/nixlab/backup.conf` sur l'hôte puis `./scripts/deploy.sh host`.

`.\scripts\setup.ps1` exécute le parcours complet : bootstrap Windows, transfert
de `connections.conf`, de la clé publique opérateur, de `caddy.env` et, s'il
existe, `backup.conf` dans `~/.nixlab-setup` (0700, umask 077). Tous ces fichiers
texte sont normalisés en LF (`sed 's/\r$//'`) avant leur `install` (modes
600/644), puis `bootstrap-host.sh` et `deploy.sh all` sont lancés sur l'hôte.

### Cycle courant (changement de configuration)

```bash
# Sur le poste de dev : modifier, committer, pousser
# Sur l'hôte :
GIT_EDITOR=true git pull --no-rebase
nix flake check
./scripts/deploy.sh configs     # changement applicatif courant
./scripts/deploy.sh verify      # validation bout en bout
```

`./scripts/deploy.sh all` uniquement pour une installation ou un déploiement complet.

Pour un changement de configuration de l'hôte : `./scripts/deploy.sh host`
(génère `/etc/nixos/hardware-configuration.nix` s'il manque, jamais copié dans
le dépôt), puis `./scripts/deploy.sh verify`.

### Sauvegardes et restauration (sur l'hôte)

```bash
sudo nixlab-vault-backup list                 # snapshots locaux (168 max)
sudo nixlab-vault-backup snapshot             # snapshot froid manuel (idem horaire)
sudo nixlab-vault-backup drill [snapshot]     # vérif SQLite non destructive
sudo nixlab-vault-backup restore <snapshot>   # RESTAURATION destructive explicite
sudo nixlab-vault-backup restore-archive <cible> <clé-privée-SSH|age> [dossier]  # drill/restauration hors site
sudo nixlab-vault-backup export-daily         # archive full chiffrée vers les cibles déclarées
systemctl list-timers 'nixlab-vault-*'        # planification horaire / quotidienne
```

- Timers : `nixlab-vault-snapshot.timer` (horaire, 168 snapshots = 7 j) et
  `nixlab-vault-export.timer` (quotidien 02:15 Europe/Paris ; archives
  `nixlab-vaultwarden-full-<AAAAMMJJ>.tar.zst.age` ; rétention par cible dans
  `/etc/nixlab/backup.conf`).
- Restauration hors site : `sudo nixlab-vault-backup restore-archive <cible>
  <clé-privée-SSH|age> [dossier-sortie]` (`<cible>` = nom déclaré dans
  `backup.conf`, ou chemin d'un fichier `.tar.zst.age`) vérifie SHA-256,
  déchiffre age avec la clé privée SSH de
  l'opérateur (ou clé age), décompresse zstd, contrôle SQLite ; avec un dossier
  de sortie il y dépose `volume.tar` (0600) à réinjecter via l'outillage Incus
  (`incus storage volume import` ou extraction vers le volume), puis valider
  (`drill`, `verify`). En PRA hôte perdu : reconstruire l'hôte depuis le dépôt
  (`bootstrap-*`, `deploy.sh host image instances secrets configs`), apporter la
  clé privée SSH de l'opérateur + `ADMIN_TOKEN`, restaurer la dernière archive
  hors site, puis `./scripts/deploy.sh verify`.
- Ne jamais committer `secrets/backup.conf` (contient les identifiants rclone,
  déjà couvert par `secrets/*.conf` dans `.gitignore`).

En cas d'état incohérent, aucun rollback automatisé : détruire directement
l'élément concerné sur l'hôte, puis relancer l'étape `deploy.sh` correspondante
pour reconstruire l'état sain depuis le dépôt.

---

## 11. Invariants, recommandations connues et pièges

### Invariants du projet (à respecter dans tout changement)

- `nixlab.*` est la seule source des constantes ; les scripts ne recopient jamais
  de valeurs (dérivation via `facts.nix`/`lab.env`).
- Pas de secrets dans Git ni dans le store Nix ; pas de compilation dans les
  conteneurs (l'hôte copie la clôture construite).
- Vaultwarden jamais exposé directement ; `8222` reste interne.
- **UI/API Incus** : `incusd` n'écoute que sur `127.0.0.1:8443` ; seul Caddy
  expose `incus.<domaine>:8443` sur `hostLanIp`, avec
  `@admin remote_ip private_ranges 100.64.0.0/10` → `reverse_proxy` et repli
  `handle { respond 403 }`. `8443` reste ouvert au pare-feu car c'est le port
  d'écoute de Caddy (LAN/VPN et `verify`) : ne pas le retirer sans revoir Caddy
  et `verify` ; ne jamais exposer `incusd` directement.
- **SSH hôte** : clés uniquement (`PasswordAuthentication` et
  `KbdInteractiveAuthentication` à `false` via `lib.mkDefault`, surcharge locale
  possible pour l'accès de secours) ; le mot de passe `admin` reste réservé à
  `sudo` et à la console Proxmox/ttyS0. Les conteneurs appliquent déjà clés
  uniquement.
- **`hardware-configuration.nix`** : vit uniquement sur l'hôte dans
  `/etc/nixos/hardware-configuration.nix`, importé par chemin absolu par
  `hosts/homelab-01/configuration.nix` ; jamais copié ni commité dans le dépôt.
  `bootstrap-host.sh` et `deploy.sh host` le génèrent s'il manque (échec de
  `deploy.sh` s'il reste absent).
- Un seul orchestrateur de référence : `deploy.sh` (Bash). `setup.ps1` reste un
  parcours de préparation secondaire — ne pas en faire un second orchestrateur.
- Pas de nouvelle couche d'abstraction sans besoin opérationnel démontré.
- **Réseau de l'hôte** : tout est configuré automatiquement via DHCP (adresse,
  passerelle, DNS) ; la seule exception est l'IP LAN de l'hôte définie dans la
  configuration (`NIXLAB_SSH_HOST` / `nixlab.network.hostLanIp`, réservation DHCP).
  Ne jamais coder en dur d'interface, d'adresse, de passerelle ou de DNS côté hôte ;
  le réseau interne Incus reste déclaré dans `nixlab.network.*`.
- **Aucun rollback** : ne jamais ajouter de logique de rollback/annulation dans
  le code ; toute opération destructive se fait directement sur l'hôte et l'état
  sain est reconstruit à partir du dépôt (`deploy.sh`).
- **Sauvegardes** : snapshot local horaire froid limité au volume
  `nixlab-vaultwarden` (arrêt du seul service `vaultwarden` + `sync` + redémarrage
  systématique par trap) ; rétention locale dérivée de `nixlab.backup.localKeep`
  (168 max et 7 j max) ; cibles/rclone déclarés hors dépôt dans
  `/etc/nixlab/backup.conf` (0640 root:wheel ; blocs INI `[nom]` non commentés =
  réglages rclone + `path` + `day`, `pass` obscurci au déploiement ; lignes/blocs
  commentés ignorés ; ajout/suppression/modification libres sans changer le code) ;
  archives hors site full (aucune chaîne incrémentielle), autonomes, chiffrées
  `age` (destinataire fichier `/etc/nixlab/age-recipient.pub` = clé publique SSH
  de l'opérateur ou clé age `age1…`, même clé privée que l'accès SSH jamais sur
  l'hôte) ; aucune clé en dur dans le dépôt ;
  `export-daily` refuse un snapshot périmé (`maxSnapshotAgeSeconds`) ;
  `restore`/`restore-archive` sont des actions opérateur explicites (aucun
  rollback automatique) ; `deploy.sh verify` est bloquant sur timers, échecs de
  service et fraîcheur par cible (état non secret).
- **Rebuild optimisé et scopé (atomique)** : privilégier l'étape `deploy.sh` la
  plus étroite, réutiliser tout ce qui est inchangé (cache Nix, image SHA-256,
  volume/device/secret existants) et basculer les écritures critiques par
  fichier temporaire + `mv` ; ne jamais relancer une reconstruction globale sans
  besoin.
- **LF partout** : anciens et nouveaux fichiers ; normaliser les sorties
  Windows (`\r`, notamment clés, `connections.conf`, `caddy.env`, `backup.conf`)
  selon le motif `bootstrap-host.sh` (`sed 's/\r$//'` + `mv` atomique) ; côté
  PowerShell `setup.ps1` normalise en LF tous les fichiers texte de
  `~/.nixlab-setup` avant `install` — voir §2.

### Recommandations d'évolution connues (revue d'architecture)

1. **Résolu (2026-12-17) — Restreindre l'accès à l'API Incus** : `incusd`
   n'écoute que sur `127.0.0.1:8443` ; Caddy expose `incus.<domaine>:8443` sur
   `hostLanIp` mais restreint le site par le matcher `@admin`
   (`remote_ip private_ranges 100.64.0.0/10`) avec repli `403`. `8443` reste
   ouvert au pare-feu car c'est le port d'écoute de Caddy (accès LAN/VPN et
   `verify`).
2. **Résolu (2026-12-16) — Stratégie de sauvegarde/restauration** : snapshots froids
   horaires locaux (168 max, 7 j), exports full quotidiens chiffrés `age` vers les
   cibles déclarées dans `/etc/nixlab/backup.conf` (fichier unique, ex. LAN SMB3
   et/ou WebDAV, rétention par cible), garde de fraîcheur et `verify` bloquant, drill
   local `nixlab-vault-backup drill`, restauration locale `restore` et hors site
   `restore-archive`. Reste à la charge
   de l'opérateur : escrow hors hôte de la clé privée SSH de l'opérateur (ou clé
   age dédiée) et d'`ADMIN_TOKEN`, et exécution du drill sur l'hôte lors du
   déploiement.
3. **P1 — Rendre `verify` bloquant** : certains contrôles sont tolérés (`|| true`,
   avertissement HTTP). Décider des critères bloquants (instance démarrée, services
   actifs, backend joignable, redirection HTTP, non-exposition `8222`).
4. **P1 — Un seul parcours opérateur** : clarifier les recoupements entre
   `setup.ps1`, `bootstrap-windows.ps1`, `provision-ssh.sh`, `bootstrap-host.sh`,
   `deploy.sh` ; garder les helpers internes, supprimer seulement l'inutilisé vérifié.
5. **P1 — Duplications restantes** : dériver `TRUSTED_PROXIES` de `nixlab.*` ;
   renforcer les assertions réseau (cohérence CIDR/adresses) si le réseau évolue ;
   vérifier si `allowUnfree` est réellement nécessaire sur l'hôte.

### Pièges rencontrés au déploiement réel (leçons à ne pas réapprendre)

- `incus image import` depuis un **répertoire** exige euid root (le groupe
  `incus-admin` ne suffit pas) → sudo dans `build-image.sh`.
- Hôte dans une VM Proxmox VE : activer `services.qemuGuest.enable = true` dans
  `hosts/homelab-01/configuration.nix` pour que l'agent invité QEMU soit en
  service (rapport d'IP, arrêt propre). Sans lui, PVE affiche « L'agent invité
  n'est pas en service ». Ne pas confondre avec l'agent invité Incus (réservé
  aux VM, pas aux conteneurs LXC).
- SSH hôte en clés uniquement : en cas de perte de clé, l'authentification par
  mot de passe est refusée. Utiliser la console Proxmox/ttyS0 (mot de passe
  `admin`) ou une surcharge locale non versionnée réactivant
  `PasswordAuthentication`/`KbdInteractiveAuthentication` (`lib.mkDefault`).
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
  un réglage Nix (warning, paramètre ignoré) ; SSH utilise sa clé par défaut.
- Caddy hôte : un « active » de `systemctl` ne prouve pas que Caddy sert (démon
  orphelin possible) ; après un switch où le démon tournait mal, faire
  `sudo systemctl restart caddy` (le reload seul peut échouer en HTTP 400).
- Caddy : des blocs de site `:80`/`:443` **sans hôte** désactivent le HTTPS
  automatique (aucun certificat émis, handshake rejeté). Qualifier les sites par
  IP/hôte ; `globalConfig` du module nixpkgs est une vraie option `types.lines` ;
  une syntaxe invalide = échec de **build** (`caddy fmt`), pas runtime.
- Restriction UI Incus : `remote_ip` de Caddy évalue l'IP source **réelle** du
  pair (pas `X-Forwarded-For`). Un NAT/proxy amont qui SNATe le trafic lui ferait
  voir une source privée et contournerait la règle. `private_ranges` couvre
  RFC 1918, loopback et ULA, pas `100.64.0.0/10` (Tailscale) : d'où l'ajout
  explicite de cette plage.
- Un conteneur résiduel avec un device proxy sur `:443` de l'hôte fait écouter
  `incusd` sur ce port et casse le handshake TLS de Caddy (curl erreur 35).
  L'architecture actuelle n'a **aucun** conteneur Caddy : Caddy tourne sur l'hôte.
- `virtualisation.incus.agent.enable` dans un conteneur LXC = boucle de
  redémarrage → `start-limit-hit` → état `degraded` (l'agent attend des disques
  9p/cdrom de VM). Ne jamais réinjecter le module agent côté conteneur.
- Un état systemd « running » observé peu après un restart peut précéder la boucle
  de restart (avant `start-limit-hit`) : ne jamais conclure trop tôt.
- `$?` après un pipeline = code de sortie du **dernier** maillon ; capturer le vrai
  exit avec `${PIPESTATUS[0]}` (bash), sinon un échec masqué passe inaperçu.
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

---

## 12. Validation (checklist avant de déclarer un changement terminé)

Sur l'hôte NixLab (jamais depuis le poste Windows) :

```bash
nix flake check
nix build .#nixosConfigurations.homelab-01.config.system.build.toplevel
nix build .#nixosConfigurations.nixlab-base.config.system.build.tarball
nix build .#nixosConfigurations.vault-01.config.system.build.toplevel
nix eval --raw --impure --file scripts/facts.nix
```

Après un déploiement explicitement demandé :

```bash
./scripts/deploy.sh verify    # doit être 100 % vert, contrôle négatif 8222 inclus
```

Contrôles SSH (clés uniquement) et UI Incus :

```bash
sudo sshd -T | grep -E '^(passwordauthentication|kbdinteractiveauthentication) '
# attendu : passwordauthentication no / kbdinteractiveauthentication no
ssh -o PubkeyAuthentication=no -o PreferredAuthentications=password admin@<ip> true
# attendu : refus sans demande de mot de passe (secours = console Proxmox/ttyS0)
# UI Incus depuis le LAN ou Tailscale (attendu 200) :
curl -kfsS --max-time 10 https://incus.<domaine>:8443/ >/dev/null
# UI Incus depuis une source externe hors plages (attendu 403) :
curl -ksS -o /dev/null -w '%{http_code}\n' --max-time 10 https://incus.<domaine>:8443/
sudo ss -ltnp | grep ':8443'   # Caddy hostLanIp:8443 ; incusd 127.0.0.1:8443 uniquement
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
| **Matcher `@admin`** | Condition Caddy `remote_ip private_ranges 100.64.0.0/10` (RFC 1918, loopback, ULA, Tailscale) qui seule autorise le proxy vers `incusd` ; repli `403`. |
| **`hardware-configuration.nix`** | Fichier matériel propre à l'hôte, généré dans `/etc/nixos/` et importé par chemin absolu ; jamais copié dans le dépôt. |
| **Évaluation impure** | Évaluation Nix lisant l'environnement hôte (`NIXLAB_SSH_HOST`) ; requise pour les builds de conteneurs et `facts.nix`. |
| **Rebuild scopé (atomique)** | Reconstruction limitée au périmètre modifié (étape `deploy.sh` et configuration concernées), en réutilisant l'état/les artefacts inchangés ; bascule atomique des fichiers critiques par temporaire + `mv`. |
| **Sans rollback** | Règle de conception : aucune annulation automatique dans le code ; la remise à zéro est faite directement sur l'hôte, puis l'état sain est reconstruit depuis le dépôt. |
| **Snapshot froid** | Snapshot Btrfs COW du volume Vaultwarden pris service `vaultwarden` arrêté (puis `sync`), avec redémarrage systématique du service par trap ; fenêtre d'indisponibilité de quelques secondes. |
| **Cible distante** | Bloc INI `[nom]` non commenté de `/etc/nixlab/backup.conf` (réglages rclone + `path` + `day`) ; ajout, suppression et modification hors dépôt sans changer le code. |
| **Archive full** | Export complet autonome (tar → zstd → chiffrement age) du dernier snapshot froid, envoyé quotidiennement à chaque cible active déclarée dans `/etc/nixlab/backup.conf` ; aucune dépendance incrémentale. |
