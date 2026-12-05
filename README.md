# Brief de construction --- Homelab NixOS + Incus

## Accès SSH rapide

Pour obtenir l'accès SSH à la machine, il suffit de décommenter l'option
`services.openssh.enable = true;` dans le `configuration.nix` de l'hôte
(`hosts/homelab-01/configuration.nix`), puis de rebuilder :

```bash
sudo nixos-rebuild switch
```

Se connecter ensuite depuis un poste du réseau :

```bash
ssh admin@<ip-de-la-machine>
```

Valeurs par défaut : utilisateur `admin`, mot de passe `admin`, port `22`
(mot de passe d'amorçage à changer après la première connexion ; passage à
l'authentification par clé recommandé).

Si l'IP, l'utilisateur ou le mot de passe de votre machine diffèrent de ces
valeurs, déposer les vôtres dans `.ssh/connections.conf` : ce fichier est
local et ignoré par Git (copier le gabarit `.ssh/connections.conf.example`
pour démarrer ; ne jamais committer le fichier rempli).

## 1. Mission

Construire un dépôt Git reproductible permettant de déployer un petit
environnement de services sur **un hôte NixOS minimal, sans interface
graphique**, en utilisant :

-   **NixOS** pour le système hôte ;
-   **Incus** pour créer et gérer les conteneurs système ;
-   **Nix Flakes** pour décrire et construire les configurations ;
-   **Caddy** comme reverse proxy et point d'entrée HTTP/HTTPS ;
-   **Vaultwarden** comme gestionnaire de mots de passe personnel ;
-   **SSH** pour l'administration et le déploiement.

Le dépôt doit être compréhensible, documenté et utilisable par un
opérateur humain ou un autre agent IA. L'objectif initial est
volontairement réduit à deux services. Il ne faut pas transformer ce
projet en plateforme complexe.

**Décision d'architecture importante :** utiliser Incus, et non les
conteneurs natifs `containers.*` de NixOS. Les services doivent être des
instances indépendantes gérées par Incus.

## 2. Résultat attendu

À la fin de la première itération, un administrateur doit pouvoir :

1.  installer NixOS sur une machine physique ou virtuelle sans
    environnement graphique ;
2.  se connecter à cette machine en SSH ;
3.  installer/activer Incus et initialiser son stockage et son réseau ;
4.  construire ou importer une image NixOS compatible Incus ;
5.  créer deux instances NixOS :
    -   `caddy-01`
    -   `vault-01`
6.  appliquer leurs configurations déclaratives depuis le dépôt ;
7.  accéder à Vaultwarden via un nom DNS HTTPS servi par Caddy ;
8.  redéployer une configuration après un changement Git ;
9.  sauvegarder les données persistantes de Vaultwarden.

Le processus doit être le plus simple possible, avec des commandes
explicites et des erreurs compréhensibles. Un script shell est
préférable à un orchestrateur maison.

## 3. Architecture cible

``` text
                    Internet / LAN
                          |
                    DNS vault.example.tld
                          |
                    TCP 80 / 443
                          |
                 +------------------+
                 | Hôte NixOS       |
                 | headless         |
                 |                  |
                 | Incus            |
                 | SSH              |
                 | Firewall         |
                 +--------+---------+
                          |
                   Réseau Incus
                   10.20.10.0/24
                          |
             +------------+------------+
             |                         |
      +------+-------+          +------+--------+
      | caddy-01     |          | vault-01      |
      | NixOS        |          | NixOS         |
      |              |          |               |
      | Caddy        |--------->| Vaultwarden   |
      | TCP 80/443   |  8222    | TCP 8222      |
      +--------------+          +------+--------+
                                       |
                                Volume persistant
                                /var/lib/...
                                données Vaultwarden
```

Adresses d'exemple à adapter à la configuration réseau réelle :

  Élément                            Adresse
  -------------------------- ---------------
  Passerelle / hôte Incus       `10.20.10.1`
  `caddy-01`                   `10.20.10.10`
  `vault-01`                   `10.20.10.20`
  Port interne Vaultwarden        `8222/tcp`

Ces adresses sont des valeurs de départ, pas des contraintes.
Centraliser les valeurs réseau dans la configuration afin d'éviter les
duplications.

### Flux réseau

-   Le trafic entrant HTTP/HTTPS doit atteindre Caddy.
-   Caddy termine TLS et relaie les requêtes vers `vault-01:8222`.
-   Vaultwarden ne doit pas être directement exposé à Internet.
-   Le port `8222` doit être accessible uniquement depuis Caddy et, si
    nécessaire, depuis un réseau d'administration.
-   Le pare-feu de l'hôte et le routage/forwarding doivent être
    configurés explicitement.

**Attention :** ouvrir les ports 80 et 443 dans le pare-feu de l'hôte ne
les redirige pas automatiquement vers le conteneur Caddy. Choisir et
documenter une méthode fonctionnelle : adresse LAN propre au conteneur,
routage/bridge, ou périphériques proxy Incus. Ne pas laisser cette étape
implicite.

## 4. Périmètre fonctionnel

### Hôte NixOS

L'hôte doit rester minimal et headless. Il fournit uniquement les
fonctions de plateforme :

-   accès SSH ;
-   Nix avec Flakes activés ;
-   Incus et son daemon ;
-   stockage Incus ;
-   réseau Incus ;
-   règles de pare-feu ;
-   outils de diagnostic et de déploiement indispensables.

Pas de bureau graphique, pas de Kubernetes, pas de Docker, pas de Docker
Compose, pas de conteneurs natifs NixOS.

### Instance `caddy-01`

-   Système : NixOS dans un conteneur Incus.
-   Service : Caddy via le module NixOS `services.caddy`.
-   Rôle : reverse proxy HTTPS.
-   Configuration déclarative versionnée dans Git.
-   Reverse proxy vers `10.20.10.20:8222` (ou la valeur centralisée
    correspondante).
-   Certificats automatiques si DNS et connectivité entrante le
    permettent.

### Instance `vault-01`

-   Système : NixOS dans un conteneur Incus.
-   Service : Vaultwarden via le module NixOS disponible dans la version
    nixpkgs épinglée.
-   Écoute sur le réseau interne, port `8222`.
-   Inscription publique désactivée par défaut.
-   Domaine public configuré avec l'URL HTTPS.
-   Données persistantes hors du système éphémère du conteneur.
-   Secrets fournis à l'exécution, jamais intégrés au dépôt ni stockés
    en clair dans le Nix store.

### Persistance et sauvegardes

-   Utiliser un volume Incus persistant monté dans l'instance
    Vaultwarden.
-   Vérifier le répertoire de données réellement utilisé par le module
    NixOS de la version nixpkgs retenue. Ne pas supposer un chemin sans
    le vérifier.
-   Sauvegarder la base SQLite, les pièces jointes et les fichiers
    associés de manière cohérente.
-   Prévoir une sauvegarde externe chiffrée, par exemple avec Restic.
-   Documenter une procédure de restauration et la tester au moins une
    fois.

## 5. Dépôt Git attendu

Commencer avec une structure simple, qui pourra évoluer :

``` text
homelab/
├── flake.nix
├── flake.lock
├── README.md
├── hosts/
│   └── homelab-01/
│       ├── configuration.nix
│       ├── incus.nix
│       └── networking.nix
├── containers/
│   ├── caddy/
│   │   └── configuration.nix
│   └── vaultwarden/
│       └── configuration.nix
├── modules/
│   └── common.nix
├── secrets/
│   └── .sops.yaml
└── scripts/
    ├── bootstrap-host.sh
    ├── build-image.sh
    ├── deploy.sh
    ├── backup.sh
    └── restore.sh
```

Adapter cette arborescence si une structure plus idiomatique NixOS est
préférable, mais conserver une séparation claire entre l'hôte et les
instances.

## 6. Principes Nix et gestion de configuration

-   Utiliser un `flake.nix` avec une version nixpkgs explicitement
    épinglée dans `flake.lock`.
-   Déclarer les configurations hôte et conteneurs en Nix.
-   Éviter les valeurs dupliquées : noms, adresses, domaines, ports et
    chemins doivent être centralisés quand c'est raisonnable.
-   Utiliser `nix flake check` comme contrôle de base.
-   Utiliser `nix build` pour construire les artefacts nécessaires.
-   Ne pas mettre de secrets dans les fichiers Nix suivis par Git.
-   Utiliser SOPS + age (ou une solution équivalente documentée) pour
    les secrets.
-   Les clés de déchiffrement ne doivent jamais être copiées dans le
    store Nix.
-   Épingler les versions et documenter les mises à jour.

Ne pas créer de framework de déploiement complexe. Le but est que les
fichiers Nix soient la source de vérité et que les scripts ne fassent
que relier les étapes.

## 7. Point technique critique : image NixOS pour Incus

Ne pas supposer qu'un alias `nixos-base` existe déjà dans Incus. Une
image compatible doit être disponible avant de lancer les instances.

L'agent doit étudier et choisir une méthode maintenable pour fournir une
image NixOS utilisable par Incus. Options à évaluer :

1.  construire une image adaptée à Incus avec un outil de génération
    NixOS tel que `nixos-generators`, si le format et les
    fonctionnalités nécessaires sont toujours pris en charge ;
2.  utiliser une image NixOS Incus existante provenant d'une source
    fiable, après vérification de sa maintenance, de son format et de sa
    compatibilité.

La méthode retenue doit être documentée et automatisée autant que
possible dans `scripts/build-image.sh` ou un script équivalent.

L'image de base doit inclure le minimum nécessaire pour le premier accès
et le déploiement : - démarrage/init compatible avec un conteneur
système Incus ; - SSH ; - Nix et les outils nécessaires au déploiement
; - utilisateur d'administration non-root avec clé SSH ; - configuration
réseau adaptée à Incus.

Ne pas considérer cette partie comme résolue tant qu'un test réel de
création, démarrage et connexion SSH à une instance n'a pas été
effectué.

## 8. Processus de déploiement minimal

Le parcours visé doit ressembler à ceci, avec des commandes réellement
implémentées et testées :

### Étape A --- Installation de l'hôte

1.  Installer NixOS minimal sans interface graphique.
2.  Configurer le réseau, le nom d'hôte et SSH.
3.  Activer Nix Flakes.
4.  Cloner le dépôt dans un répertoire d'administration.
5.  Appliquer la configuration NixOS de l'hôte.

### Étape B --- Initialisation Incus

1.  Installer/activer Incus via NixOS.
2.  Initialiser Incus de façon non interactive ou documenter les
    réponses nécessaires.
3.  Configurer le backend de stockage.
4.  Créer/configurer le bridge réseau et son sous-réseau.
5.  Vérifier que l'hôte et les instances peuvent communiquer.

Les choix de stockage (par exemple `dir` ou ZFS) doivent être
explicités. Ne pas imposer ZFS si le matériel ou les besoins ne le
justifient pas.

### Étape C --- Image et instances

1.  Construire ou importer l'image NixOS Incus.
2.  Vérifier l'image et lui attribuer un alias local documenté.
3.  Créer les volumes persistants nécessaires.
4.  Lancer `caddy-01` et `vault-01`.
5.  Vérifier le démarrage et l'accès SSH.

### Étape D --- Déploiement des configurations

1.  Vérifier le dépôt avec `nix flake check`.
2.  Construire les configurations/closures.
3.  Copier ou déployer les closures vers les instances.
4.  Activer la configuration sur chaque instance.
5.  Vérifier l'état des services et leur connectivité.

Privilégier une méthode NixOS standard (par exemple `nixos-rebuild` avec
déploiement distant lorsque cela fonctionne avec l'image et la version
retenues). Si une autre méthode est nécessaire, expliquer pourquoi et la
garder simple.

### Étape E --- Vérification

Prévoir des vérifications automatisables : - instances Incus démarrées
; - SSH fonctionnel ; - Caddy actif ; - Vaultwarden actif ; - Caddy
capable de joindre Vaultwarden ; - accès HTTPS au domaine ; - absence
d'exposition publique directe du port Vaultwarden.

### Commandes opérateur souhaitées

Le README doit aboutir à un parcours du type :

``` bash
# Sur l'hôte
nix flake check
./scripts/build-image.sh
./scripts/deploy.sh all
./scripts/backup.sh
```

Ces commandes sont des objectifs d'interface, pas des commandes
garanties par défaut. Les scripts doivent être implémentés, cohérents
avec les outils choisis et testés. Ne pas laisser de commandes fictives
dans la documentation.

## 9. Sécurité minimale

-   SSH par clé, désactiver l'authentification par mot de passe si
    l'accès de secours est assuré.
-   Pare-feu activé sur l'hôte et les instances.
-   Seuls les ports nécessaires sont ouverts.
-   Vaultwarden non exposé directement.
-   Inscription désactivée par défaut.
-   Secrets hors Git et hors Nix store.
-   Volume persistant distinct pour les données.
-   Sauvegardes chiffrées, avec procédure de restauration.
-   Mises à jour maîtrisées via les révisions Git et `flake.lock`.

Les conteneurs Incus partagent le noyau de l'hôte. Ils fournissent une
séparation utile pour les services, mais ne sont pas équivalents à des
machines virtuelles pour l'isolation. Si une isolation forte devient une
exigence, réévaluer l'usage de machines virtuelles Incus.

## 10. Hors périmètre de la première version

Ne pas ajouter pour le moment :

-   Kubernetes, Nomad ou orchestrateur ;
-   Docker ou Docker Compose ;
-   monitoring complet et stack de métriques ;
-   SSO, LDAP ou gestion multi-tenant ;
-   cluster Incus ou haute disponibilité ;
-   service mesh ;
-   automatisation sophistiquée ;
-   base de données externe pour Vaultwarden sans besoin identifié ;
-   séparation réseau complexe en plusieurs VLAN dès le premier commit.

Prévoir une architecture extensible, mais ne pas construire ces éléments
maintenant.

## 11. Méthode de travail demandée à l'agent IA

Travailler par petites étapes vérifiables.

### Première passe : cadrage technique

Avant de générer tous les fichiers :

1.  vérifier les versions actuelles de NixOS, Incus, nixpkgs et des
    outils de génération d'image ;
2.  vérifier la disponibilité et les options exactes des modules NixOS
    Incus, Caddy et Vaultwarden ;
3.  déterminer la méthode réelle de construction/import d'une image
    NixOS compatible Incus ;
4.  identifier les prérequis réseau pour exposer Caddy ;
5.  noter les décisions qui dépendent de l'environnement physique.

Ne pas inventer d'options NixOS, de commandes Incus ou de chemins de
données. Vérifier les options dans les sources/version épinglées.

### Deuxième passe : squelette fonctionnel

Créer : - le flake et son lock ; - la configuration minimale de l'hôte
; - les configurations des deux instances ; - les scripts de bootstrap,
build d'image et déploiement ; - un README opérateur ; - un exemple de
configuration non secrète ; - les règles d'exclusion Git pour les
secrets et artefacts locaux.

### Troisième passe : tests

Valider dans cet ordre : 1. `nix flake check` ; 2. build de la
configuration hôte ; 3. build de l'image ; 4. création et démarrage
d'une instance de test ; 5. connexion SSH ; 6. déploiement Caddy ; 7.
déploiement Vaultwarden ; 8. test du reverse proxy ; 9. test de
persistance après redémarrage ; 10. test de sauvegarde et restauration.

Si aucun hôte Incus n'est disponible, effectuer tous les contrôles
statiques et builds possibles, puis signaler clairement les tests non
réalisés. Ne jamais prétendre qu'un déploiement réel a été testé s'il ne
l'a pas été.

## 12. Questions à laisser configurables

Ne pas bloquer le démarrage du dépôt sur des informations encore
inconnues. Utiliser des valeurs d'exemple clairement identifiées et
regrouper les paramètres à adapter :

-   nom d'hôte ;
-   domaine public Vaultwarden ;
-   adresses IP et sous-réseau ;
-   interface réseau physique ;
-   méthode d'exposition de Caddy (IP LAN, bridge/routage ou proxy
    Incus) ;
-   backend de stockage Incus ;
-   clé SSH d'administration ;
-   méthode et clé age pour SOPS ;
-   destination des sauvegardes.

Documenter les paramètres obligatoires avant une mise en production.

## 13. Critères d'acceptation

La première version est acceptable si :

-   le dépôt est clonable et documenté ;
-   le flake est cohérent et épinglé ;
-   l'hôte peut être configuré sans interface graphique ;
-   Incus est initialisé de façon reproductible ;
-   une image NixOS Incus est réellement produite/importée ;
-   les deux instances peuvent être créées et configurées ;
-   Caddy relaie vers Vaultwarden ;
-   Vaultwarden conserve ses données après redémarrage/recréation
    appropriée du conteneur ;
-   le port Vaultwarden n'est pas exposé publiquement ;
-   les secrets ne sont ni dans Git ni dans le store ;
-   une procédure de sauvegarde/restauration est documentée ;
-   les limites et tests non effectués sont explicitement signalés.

**Priorité absolue : obtenir un chemin minimal, reproductible et
vérifiable depuis un NixOS headless fraîchement installé jusqu'aux deux
services opérationnels.** La simplicité et la fiabilité priment sur
l'abstraction.
