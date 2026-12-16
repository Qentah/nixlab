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
| Instance | `vault-01` (conteneur LXC NixOS), Vaultwarden sur `0.0.0.0:8222` |
| Domaine de base | `nixlab.qenta.fr` → `https://vault.nixlab.qenta.fr:443`, `https://incus.nixlab.qenta.fr:8443` |
| Réseau Incus | bridge `incusbr0`, `10.20.10.0/24`, passerelle `10.20.10.1`, `vault-01` = `10.20.10.20` |
| Réseau hôte | tout automatique via DHCP (adresse, passerelle, DNS) ; seule l'IP de l'hôte est définie dans la conf (`NIXLAB_SSH_HOST`, réservation DHCP) |
| Rollback / état | aucun rollback dans le code : toute remise à zéro est faite directement sur l'hôte puis reconstruite sainement depuis le dépôt |
| Rebuild | optimisé et scopé : ne reconstruire que le modifié (étapes `deploy.sh`, cache Nix, SHA-256 image), écritures atomiques |
| Fins de ligne | LF partout, anciens et nouveaux fichiers (attention aux `\r` Windows, notamment clés : normalisation type `bootstrap-host.sh`) |
| Image de base | alias Incus `nixlab-nixos` (tarball NixOS, `system.build.tarball`) |
| Stockage | pool Incus Btrfs `nixlab-btrfs` (8 GiB), volume `nixlab-vaultwarden` → `/var/lib/vaultwarden` |
| Admin | utilisateur `admin` (SSH par clé, sudo wheel sans mot de passe dans les conteneurs) |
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
  atomique, comme `scripts/bootstrap-host.sh` avant de composer `authorized_keys`
  ; ne jamais committer de CRLF et vérifier les octets en cas de doute.
- Hook local `git config core.hooksPath .githooks` : `.githooks/pre-commit` exécute
  `scripts/check-connections.sh` puis refuse les secrets/paramètres locaux indexés,
  tout CR (LF partout) et la syntaxe Bash/Nix invalide (contrôles Nix conditionnels).
- Accès SSH autonome à l'hôte : clé `~/.ssh/id_ed25519` du poste installée dans
  `authorized_keys` de `admin@<NIXLAB_SSH_HOST>`. Commandes non interactives :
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
              ├─ incusd : cycle de vie des instances (pas d'agent invité en LXC)
              ├─ pool Incus « nixlab-btrfs » (Btrfs, 8 GiB)
              └─ bridge incusbr0 (NAT, 10.20.10.0/24)
                   └─ vault-01 (NixOS / LXC)
                        ├─ Vaultwarden : TCP 8222 (jamais exposé directement)
                        └─ volume Incus monté sur /var/lib/vaultwarden
```

- Les conteneurs partagent le noyau de l'hôte : séparation de services, **pas**
  l'isolation de VM. Pas de HA, pas de sauvegarde fournie par le dépôt.
- Réseau LAN de l'hôte : **tout est automatique via DHCP** (adresse, passerelle,
  DNS gérés par NetworkManager) ; la seule valeur connue de la conf est l'IP LAN
  de l'hôte (`NIXLAB_SSH_HOST` dans `.ssh/connections.conf`, réservation DHCP,
  exposée par `nixlab.network.hostLanIp`) pour qualifier Caddy et les
  vérifications. Le réseau interne Incus (bridge, sous-réseau, IP de `vault-01`)
  reste un domaine séparé déclaré dans `nixlab.network.*`.
- Le port `8222` est ouvert dans le pare-feu du conteneur pour le trafic du bridge
  uniquement ; contrôle négatif explicite dans `deploy.sh verify` sur `HOST_LAN_IP:8222`.
- Pare-feu hôte : `22` (SSH), `80` (redirection HTTPS), `443` (Vaultwarden),
  `8443` (interface Incus — voir §11 : recommandation de restreindre ce port).
- TLS : domaines publics via plugin DNS **Infomaniak** (challenge DNS-01, token dans
  `/etc/nixlab/caddy.env`) ; accès par IP de l'hôte via CA interne (`tls internal`,
  site qualifié par IP + redirection `http://IP` → HTTPS ; `skip_install_trust`).
  `verify` utilise `-k` ; la racine de la CA interne peut nécessiter une installation
  manuelle sur les clients.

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

- Conséquence : **tous les scripts exigent `nix eval`** (échec bruyant, aucun
  fallback codé en dur). L'évaluation est impure car `nixlab.network.hostLanIp`
  lit `NIXLAB_SSH_HOST` depuis l'environnement (`.ssh/connections.conf`).
- `lab.env` charge aussi `.ssh/connections.conf` (paramètres SSH locaux, ignoré
  par Git) ; les variables locales peuvent remplacer les valeurs du flake.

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
| `incusUiPort` | `8443` (démon sur loopback hôte, publié par Caddy) |
| `vaultPublicPort` / `incusPublicPort` | `443` / `8443` |
| `adminUser` | `admin` |

Assertions du module : CIDR contenant un point, domaine sans schéma ni sous-domaine.

---

## 7. Arborescence et responsabilités

```text
flake.nix                          Composition des 3 configurations NixOS
flake.lock                         Épinglage nixpkgs (suivi Git)
modules/common.nix                 Options nixlab.* partagées (source de vérité)
modules/container-base.nix         Socle NixOS des conteneurs
hosts/homelab-01/configuration.nix Composition système de l'hôte (admin, Caddy, pare-feu)
hosts/homelab-01/hardware-configuration.nix  Généré — ne pas modifier à la main
hosts/homelab-01/networking.nix    Réseau LAN hôte : NetworkManager en DHCP intégral, aucune IP/passerelle/DNS statique
hosts/homelab-01/incus.nix         Daemon, preseed (bridge, pool, profil), écoute loopback
containers/base/configuration.nix  Modèle d'image minimal (DHCP)
containers/vaultwarden/configuration.nix  Vaultwarden :8222, réseau statique, pare-feu
scripts/facts.nix                  Conversion options flake → affectations shell
scripts/lab.env                    Environnement partagé des scripts (exige nix eval)
scripts/lib.sh                     Helpers : log/log_warn/die/require_cmd/instance_ready/
                                   wait_instance/incus_instance_ip/volume_path/age_pub
scripts/bootstrap-host.sh          Préparation poste/hôte : Nix flakes, clé SSH conteneurs
scripts/build-image.sh             Build tarball → extraction rootfs → import Incus (sudo)
scripts/deploy.sh                  Orchestration : host image instances secrets configs verify all
scripts/setup.ps1                  Parcours PowerShell de préparation + déploiement complet
scripts/bootstrap-windows.ps1      Bootstrap Windows : clone distant, clé Ed25519, alias ssh nixlab
scripts/provision-ssh.sh           Provisionnement des paramètres SSH et de la clé publique
secrets/caddy.env.example          Exemple sans secret du token DNS Caddy
.ssh/connections.conf.example      Modèle des paramètres SSH locaux (ignoré par Git)
.githooks/pre-commit              Hook : connexions, secrets, LF partout, syntaxe Bash/Nix
```

- `hardware-configuration.nix` est généré : ne jamais l'éditer manuellement.
- Aucune adresse DNS n'est codée en dur : `vault-01` (IP statique) utilise comme
  DNS la passerelle du pont Incus, c'est-à-dire le dnsmasq que le DHCP du pont
  distribue aux conteneurs en DHCP (`containers/base`).
- Hypothèses matérielles propres à cette machine : GRUB `/dev/sda`, NAT `ens18`.
- `TRUSTED_PROXIES` dans `containers/vaultwarden/configuration.nix` recopie des
  valeurs réseau existant dans `common.nix` : duplication connue, à dériver de
  `nixlab.*` lors d'une prochaine modification (§11).

---

## 8. Scripts : contrat par étape (`deploy.sh`)

Chaque script source `scripts/lab.env` (relatif à son emplacement) puis
`scripts/lib.sh`. Ordre sûr de `all` : **`host → image → instances → secrets →
configs → verify`** (secrets *avant* configs : l'`EnvironmentFile` sans « - »
ferait échouer le boot du service si l'env était absent).

| Étape | Effet | Préconditions |
| --- | --- | --- |
| `host` | Applique la config NixOS de l'hôte (`nixos-rebuild`), installe `/etc/nixlab/caddy.env` (0600) | `secrets/caddy.env` présent sur le poste ; sudo via tty |
| `image` | Build tarball, compare SHA-256 avec l'image Incus, extrait `rootfs/` + import si changé | Nix sur l'hôte ; import = euid root (sudo) |
| `instances` | Crée `vault-01` + volume `nixlab-vaultwarden` monté sur `/var/lib/vaultwarden` | Image `nixlab-nixos` importée |
| `secrets` | Génère `ADMIN_TOKEN` aléatoire sur l'hôte (`~/.config/nixlab/vaultwarden.env`, 0600) et le pousse dans l'instance (0600) | Instance démarrée |
| `configs` | Build toplevel `vault-01`, `nix copy` de la clôture par SSH vers l'IP Incus, activation via `incus exec` + `switch-to-configuration` | Clés SSH conteneurs en place ; secret déjà distribué |
| `verify` | Contrôles fonctionnels bout en bout, **y compris contrôle négatif** `HOST_LAN_IP:8222` | Déploiement effectué |
| `all` | Les six étapes dans l'ordre | Réservé à l'installation / déploiement complet |

- Pour un changement applicatif courant : `./scripts/deploy.sh configs` seul.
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

---

## 9. Secrets et persistance

| Secret | Origine | Emplacement | Notes |
| --- | --- | --- | --- |
| Token DNS Caddy | Poste de dev | `secrets/caddy.env` (ignoré Git) → `~/.config/nixlab/caddy.env` (hôte) → `/etc/nixlab/caddy.env` (0600) | Sans ce fichier, le setup s'arrête avant déploiement complet |
| `ADMIN_TOKEN` Vaultwarden | Généré sur l'hôte au premier passage | `~/.config/nixlab/vaultwarden.env` (0600) → instance `/etc/nixlab/vaultwarden.env` (0600) | Stable entre redéploiements ; rotation = remplacer le fichier + redistribuer |
| Clé SSH conteneurs | `bootstrap-host.sh` | `.ssh/` du poste ; clé publique agrégée via `NIXLAB_AUTHORIZED_KEYS_FILE` / `NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE` | Builds conteneur en `--impure` (lecture du fichier à l'évaluation) |

- Persistance : volume Incus `nixlab-vaultwarden` (pool `nixlab-btrfs`) monté sur
  `/var/lib/vaultwarden`. Survit au cycle de vie du conteneur ; **ce n'est pas une
  sauvegarde**. Aucune procédure de sauvegarde/restauration n'est fournie : à définir
  et tester avant tout usage avec des données importantes (§11).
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
   (empreinte/mot de passe), clone du dépôt sur l'hôte, clé Ed25519 dédiée,
   installation de la clé publique, alias `ssh nixlab`, vérification sans
   interaction. Crée le marqueur `.ssh/bootstrap-success` (bootstrap Windows OK ;
   ne prouve pas qu'un déploiement NixOS/Incus a eu lieu).
3. Renseigner `secrets/caddy.env` (voir `secrets/caddy.env.example`).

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
- **Rebuild optimisé et scopé (atomique)** : privilégier l'étape `deploy.sh` la
  plus étroite, réutiliser tout ce qui est inchangé (cache Nix, image SHA-256,
  volume/device/secret existants) et basculer les écritures critiques par
  fichier temporaire + `mv` ; ne jamais relancer une reconstruction globale sans
  besoin.
- **LF partout** : anciens et nouveaux fichiers ; normaliser les sorties
  Windows (`\r`, notamment clés) selon le motif `bootstrap-host.sh`
  (`sed 's/\r$//'` + `mv` atomique) — voir §2.

### Recommandations d'évolution connues (revue d'architecture, non appliquées)

1. **P0 — Restreindre l'accès à l'API Incus** : `8443` traverse le pare-feu hôte et
   Caddy publie l'interface d'administration. La limiter au LAN/VPN d'admin ou la
   retirer de l'entrée publique.
2. **P0 — Stratégie de sauvegarde/restauration** : cible indépendante de l'hôte,
   fréquence, rétention, procédure de restauration testée. Un snapshot local n'est
   pas une sauvegarde.
3. **P1 — Rendre `verify` bloquant** : certains contrôles sont tolérés (`|| true`,
   avertissement HTTP). Décider des critères bloquants (instance démarrée, services
   actifs, backend joignable, redirection HTTP, non-exposition `8222`).
4. **P1 — Un seul parcours opérateur** : clarifier les recoupements entre
   `setup.ps1`, `bootstrap-windows.ps1`, `provision-ssh.sh`, `bootstrap-host.sh`,
   `deploy.sh` ; garder les helpers internes, supprimer seulement l'inutilisé vérifié.
5. **P1 — Duplications restantes** : dériver `TRUSTED_PROXIES` de `nixlab.*` ;
   renforcer les assertions réseau (cohérence CIDR/adresses) si le réseau évolue ;
   SSH hôte : `PasswordAuthentication` encore à `true` — transition vers clés seules
   après validation de l'accès de secours ; vérifier si `allowUnfree` est réellement
   nécessaire sur l'hôte.

### Pièges rencontrés au déploiement réel (leçons à ne pas réapprendre)

- `incus image import` depuis un **répertoire** exige euid root (le groupe
  `incus-admin` ne suffit pas) → sudo dans `build-image.sh`.
- Chemins du store Nix extraits = répertoires `0555` : `rm -rf` échoue même pour le
  propriétaire (set -e tue le script) → `rm -rf ... 2>/dev/null || sudo rm -rf`.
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
  `*.pub`, `authorized_keys`, config SSH) peut contenir des `\r` qui cassent Bash,
  Nix et SSH ; normaliser via `sed 's/\r$//'` avant écriture, comme
  `scripts/bootstrap-host.sh` (`awk` de dédoublonnage + `mv` atomique). Côté Nix,
  `modules/container-base.nix` retire aussi le `\r` final des clés lues.
- `flake.regenerate-lock` n'existe dans **aucune** version de Nix (attribut
  halluciné) : un tel bloc dans `flake.nix` fait échouer toute évaluation du flake.
- `send_to_terminal` ne peut pas envoyer de caractères de contrôle (Ctrl+C, Échap) :
  éditeurs interactifs infranchissables → tuer le processus depuis une autre session
  puis finaliser avec `git commit --no-edit` / `GIT_EDITOR=true`.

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

Pour un changement localisé, valider d'abord la seule configuration ou étape
concernée ; n'escalader vers la checklist complète que si nécessaire. Avant
commit, vérifier les fins de ligne (`git diff --check`, aucun `\r`).

Localement (Windows) : `bash -n scripts/*.sh` si Bash est disponible, sinon
relecture statique. L'absence d'hôte Incus empêche de conclure à un déploiement
réel réussi — le dire explicitement plutôt que de prétendre au contraire.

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
| **Évaluation impure** | Évaluation Nix lisant l'environnement hôte (`NIXLAB_SSH_HOST`) ; requise pour les builds de conteneurs et `facts.nix`. |
| **Rebuild scopé (atomique)** | Reconstruction limitée au périmètre modifié (étape `deploy.sh` et configuration concernées), en réutilisant l'état/les artefacts inchangés ; bascule atomique des fichiers critiques par temporaire + `mv`. |
| **Sans rollback** | Règle de conception : aucune annulation automatique dans le code ; la remise à zéro est faite directement sur l'hôte, puis l'état sain est reconstruit depuis le dépôt. |
