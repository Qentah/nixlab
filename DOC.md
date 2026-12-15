# Architecture détaillée de NixLab

Cette documentation décrit l’architecture effectivement déclarée dans le dépôt. Les configurations Nix sont la source de vérité pour le système ; les scripts orchestrent les opérations sans remplacer les déclarations Nix. Les valeurs d’exemple sont celles du dépôt et doivent être adaptées à l’environnement avant exploitation.

## 1. Vue d’ensemble

NixLab déploie un hôte NixOS headless, nommé `homelab-01`, qui exécute Incus, Caddy et les outils d’administration. Incus gère une instance système NixOS, `vault-01`, qui exécute Vaultwarden. Le déploiement est effectué depuis l’hôte par les scripts Bash et Incus ; les configurations des instances sont évaluées et construites sur l’hôte, puis leur clôture Nix est copiée en SSH et activée dans le conteneur.

```text
Poste opérateur
  └─ SSH interactif ──> hôte NixOS homelab-01
                          ├─ Caddy : HTTP/HTTPS, terminaison TLS et reverse proxy
                          ├─ incusd : cycle de vie, exécution et fichiers des instances
                          ├─ pool Incus « nixlab-btrfs » (Btrfs, 8 Gio)
                          └─ bridge Incus incusbr0 (NAT)
                               └─ vault-01 (NixOS / conteneur LXC)
                                    ├─ Vaultwarden : TCP 8222
                                    └─ volume Incus monté sur /var/lib/vaultwarden
```

Les conteneurs partagent le noyau de l’hôte : ils ne sont pas des machines virtuelles. Le dépôt ne fournit ni haute disponibilité ni système de sauvegarde/restauration.

## 2. Composition Nix

Le [flake.nix](./flake.nix) épingle nixpkgs sur `nixos-26.11` et définit trois configurations :

| Configuration | Rôle | Construction principale |
| --- | --- | --- |
| `homelab-01` | Système hôte, Caddy et Incus | `config.system.build.toplevel` |
| `nixlab-base` | Image NixOS minimale servant de modèle Incus | `config.system.build.tarball` |
| `vault-01` | Configuration NixOS de l’instance Vaultwarden | `config.system.build.toplevel` |

Le flake injecte dans les deux configurations de conteneur `modules/common.nix`, `modules/container-base.nix` et le module LXC fourni par nixpkgs. Le module nixpkgs Vaultwarden est ajouté seulement à `vault-01`. Les fichiers applicatifs de conteneur ne tentent donc pas d’importer eux-mêmes un module qui dépend de `pkgs`.

[modules/common.nix](./modules/common.nix) définit le namespace `nixlab.*` : domaine, réseau Incus, instance, image, pool et sa taille, ports, volume et utilisateur d’administration. [scripts/facts.nix](./scripts/facts.nix) évalue ces options et produit des affectations shell ; [scripts/lab.env](./scripts/lab.env) charge ces valeurs ainsi que les paramètres SSH locaux. Les scripts ne doivent pas recopier ces constantes.

### Modules de l’hôte

[hosts/homelab-01/configuration.nix](./hosts/homelab-01/configuration.nix) importe la configuration matérielle générée, le réseau et Incus. Il configure le compte `admin`, Nix Flakes, OpenSSH, le pare-feu, NAT, les paquets d’exploitation et Caddy. Le fichier [hosts/homelab-01/hardware-configuration.nix](./hosts/homelab-01/hardware-configuration.nix) est généré : ne pas le modifier manuellement.

[hosts/homelab-01/networking.nix](./hosts/homelab-01/networking.nix) active NetworkManager pour recevoir par DHCP l’adresse de `ens18`, la passerelle et les DNS. `NIXLAB_SSH_HOST` dans `.ssh/connections.conf` doit correspondre à une réservation DHCP et sert seulement d’adresse d’écoute à Caddy et de cible aux vérifications. Le déploiement transmet cette valeur via l’environnement et évalue Nix en mode impur.

[hosts/homelab-01/incus.nix](./hosts/homelab-01/incus.nix) active Incus et utilise un preseed pour déclarer le bridge, le pool de stockage `nixlab-btrfs` et le profil `default`. Le bridge utilise le NAT Incus ; le pool utilise le pilote Btrfs et une image de stockage de 8 Gio gérée par Incus, avec les fonctionnalités copy-on-write. L’interface HTTPS Incus écoute sur le loopback (`127.0.0.1:8443`) et est publiée par Caddy, pas directement sur le LAN.

### Modules des conteneurs

[containers/base/configuration.nix](./containers/base/configuration.nix) garde le modèle de base minimal et utilise DHCP. [modules/container-base.nix](./modules/container-base.nix) fournit aux conteneurs le compte d’administration, les clés SSH autorisées, sudo sans mot de passe pour `wheel`, OpenSSH, Nix Flakes et les outils communs. Les clés publiques sont lues à l’évaluation via `NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE`, qui pointe sur le fichier agrégé `NIXLAB_AUTHORIZED_KEYS_FILE` généré par `scripts/bootstrap-host.sh`; les constructions correspondantes sont donc lancées avec `--impure`.

Le module désactive le sandbox uniquement pour l’initialisation du canal Nix (`system.installer.channel.disableSandbox = true`), car le conteneur ne fournit pas les namespaces noyau requis. Le déploiement ne compile pas dans le conteneur : l’hôte copie la clôture construite.

Le module nixpkgs Incus guest-agent n’est pas chargé dans LXC. Son initialisation attend un périphérique 9p/CD-ROM adapté aux VM. Les opérations requises sur les conteneurs sont fournies par `incusd` côté hôte (`incus exec`, transfert de fichiers, IP et arrêt/redémarrage).

[containers/vaultwarden/configuration.nix](./containers/vaultwarden/configuration.nix) configure Vaultwarden sur `0.0.0.0:8222`, ferme les inscriptions, définit le domaine public, les en-têtes de proxy de confiance, le pare-feu et le réseau statique. Le service charge `/etc/nixlab/vaultwarden.env` pour son secret. Des règles tmpfiles créent ce fichier vide avec des permissions restreintes avant le démarrage ; l’étape `secrets` génère le token sur l’hôte et le distribue avant l’étape `configs`.

## 3. Réseau, accès et TLS

Les valeurs du namespace `nixlab.*` comprennent le bridge `incusbr0`, le sous-réseau `10.20.10.0/24`, sa passerelle `10.20.10.1`, l’adresse `10.20.10.20` de `vault-01`, l’adresse LAN de l’hôte fournie par `NIXLAB_SSH_HOST` dans `.ssh/connections.conf` (obtenue par DHCP), le domaine `nixlab.qenta.fr`, le port interne Vaultwarden `8222` et l’interface Incus sur `8443`.

Le pare-feu hôte autorise SSH `22`, HTTP `80`, HTTPS `443` et le port public Incus `8443`. Le bridge Incus est de confiance. Caddy écoute sur l’adresse `NIXLAB_SSH_HOST` (qui doit être réservée par DHCP), redirige l’HTTP vers HTTPS et relaie :

- `https://vault.nixlab.qenta.fr:443` vers `10.20.10.20:8222` ;
- `https://incus.nixlab.qenta.fr:8443` vers l’interface Incus sur le loopback hôte `127.0.0.1:8443`.

Les domaines publics sont configurés avec le plugin DNS Infomaniak de Caddy et un challenge DNS ; le token est chargé depuis `/etc/nixlab/caddy.env`. L’accès HTTPS par adresse IP de l’hôte utilise `tls internal`. La validation de `deploy.sh verify` utilise `-k` pour les URLs et vérifie aussi la réponse HTTP. La racine de la CA interne peut nécessiter une installation manuelle sur les clients.

Le port Vaultwarden `8222` est ouvert dans le pare-feu du conteneur pour le trafic du bridge, mais n’est pas publié par Caddy sur un port hôte direct ni ajouté aux ports LAN autorisés du pare-feu. `verify` réalise explicitement un contrôle négatif sur `HOST_LAN_IP:8222`.

## 4. Persistance et gestion des secrets

L’étape `instances` crée le volume Incus `nixlab-vaultwarden` dans le pool `nixlab-btrfs`, puis le monte dans `vault-01` à `/var/lib/vaultwarden`. Le volume survit au cycle de vie du conteneur ; ce n’est pas une sauvegarde.

`deploy.sh secrets` génère un `ADMIN_TOKEN` aléatoire directement sur l’hôte s’il n’existe pas encore, le conserve dans `~/.config/nixlab/vaultwarden.env` en permissions `0600`, puis le transmet à l’instance via Incus en permissions `0600`. Le token n’est ni écrit dans le dépôt ni incorporé au store Nix. Il reste stable lors des redéploiements ; sa rotation nécessite de remplacer ce fichier et de redéployer le secret. Le token DNS Caddy est fourni séparément depuis le poste de construction dans `secrets/caddy.env` (ignoré par Git), puis transféré par SSH dans `~/.config/nixlab/caddy.env` sur l’hôte ; l’étape `host` l’installe dans `/etc/nixlab/caddy.env` en permissions `0600`. Sans ce fichier sur le poste, le setup s’arrête avant le déploiement complet.

Ne jamais ajouter les fichiers secrets ignorés au dépôt, les afficher dans les journaux ou les incorporer au store Nix. Le fichier `.ssh/connections.conf` contient des paramètres locaux ; ne pas le committer ni révéler ses valeurs.

## 5. Scripts d’exploitation

Chaque script source `scripts/lab.env` relativement à son propre emplacement puis charge `scripts/lib.sh` pour les fonctions partagées. `lab.env` exige Nix et dérive les constantes avec `nix eval --raw --impure --file scripts/facts.nix`. Il charge également `.ssh/connections.conf` si présent. Les variables locales peuvent remplacer les valeurs exportées du flake.

- [scripts/bootstrap-host.sh](./scripts/bootstrap-host.sh) active les fonctionnalités Nix dans la configuration utilisateur et crée au besoin la clé SSH pour les conteneurs. Il ne clone pas le dépôt et ne déploie rien.
- [scripts/build-image.sh](./scripts/build-image.sh) construit le tarball NixOS, extrait l’archive dans un dossier `rootfs/`, prépare les métadonnées et importe l’image dans Incus sous l’alias configuré. Incus attend un répertoire extrait `rootfs/`, pas un fichier nommé `rootfs`. Le script compare le SHA-256 du tarball avec la propriété de l’image avant toute extraction ; si l’image est identique, l’extraction et l’import sont ignorés.
- [scripts/deploy.sh](./scripts/deploy.sh) implémente les étapes `host`, `image`, `instances`, `secrets`, `configs`, `verify`, et `all`. Le script de préparation SSH supprime les anciennes ressources NixLab avant le déploiement initial. `all` exécute exactement `host → image → instances → secrets → configs → verify` et reste réservé aux installations ou déploiements complets ; pour un changement applicatif courant, lancer `configs` directement. L’étape `secrets` génère localement le token Vaultwarden si nécessaire et le copie vers l’instance.
- [scripts/lib.sh](./scripts/lib.sh) centralise journalisation, vérifications de commandes, attente de démarrage et résolution d’adresse IP Incus.

`configs` construit localement le toplevel `vault-01`, copie sa clôture par SSH vers l’IP Incus, puis active `switch-to-configuration` avec `incus exec`. L’étape requiert les clés SSH configurées et le secret généré sur l’hôte doit avoir été distribué auparavant.

## 6. Arborescence et responsabilités

```text
flake.nix                          Composition des configurations NixOS
flake.lock                         Versions d’entrées Nix verrouillées
modules/common.nix                 Options nixlab.* partagées
modules/container-base.nix         Socle NixOS des conteneurs
hosts/homelab-01/configuration.nix Composition système de l’hôte
hosts/homelab-01/networking.nix    Réseau LAN hôte
hosts/homelab-01/incus.nix         Daemon, bridge, pool et profil Incus
containers/base/configuration.nix  Configuration du modèle d’image
containers/vaultwarden/configuration.nix
                                   Application et réseau de Vaultwarden
scripts/facts.nix                  Conversion des options flake en shell
scripts/lab.env                    Environnement partagé des scripts
scripts/lib.sh                     Helpers shell partagés
scripts/bootstrap-host.sh          Préparation des clés et de Nix
scripts/build-image.sh             Construction/import de l’image Incus
scripts/deploy.sh                  Orchestration des étapes d’exploitation
secrets/caddy.env.example          Exemple sans secret du token Caddy
.ssh/connections.conf.example      Modèle de paramètres SSH locaux
```

## 7. Exploitation et validation

Consulter [README.md](./README.md) pour le parcours opérateur. Le dépôt ne contient pas de suite de tests automatisée. Les vérifications statiques et builds à exécuter sur un hôte Nix ou en CI sont :

```bash
nix flake check
nix build .#nixosConfigurations.homelab-01.config.system.build.toplevel
nix build .#nixosConfigurations.nixlab-base.config.system.build.tarball
nix build .#nixosConfigurations.vault-01.config.system.build.toplevel
nix eval --raw --impure --file scripts/facts.nix
```

La validation locale Windows ne doit pas lancer Nix. Si Bash est disponible, la syntaxe des scripts shell peut être vérifiée par `bash -n scripts/*.sh`. Après un déploiement explicitement demandé, `./scripts/deploy.sh verify` constitue le contrôle fonctionnel bout en bout, y compris le contrôle négatif du port `8222`. L’absence d’hôte Incus empêche de conclure à un déploiement réel réussi.
