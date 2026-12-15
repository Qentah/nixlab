# NixLab — guide agent

## Environnement de développement

- L’environnement de développement courant est Windows 11 avec PowerShell 7. Les commandes de développement locales doivent être compatibles avec PowerShell 7.
- Les commandes Linux, Bash et NixOS ne s’exécutent pas sur le poste Windows. Toute commande qui nécessite Linux, Bash, Nix ou l’accès au lab (validation, construction, configuration ou exploitation) doit être exécutée sur l’hôte NixLab au moyen d’une session SSH interactive, conformément à la procédure ci-dessous.
- Depuis le poste Windows, limite-toi aux opérations locales adaptées, comme
  l’édition des fichiers et l’inspection du diff Git. Ne lance aucune opération
  sur l’hôte ou les instances sans demande explicite de déploiement.

## À faire d’abord

- Il n’est pas autorisé d’utiliser des sous-agents (subagents) pour accomplir
  une tâche. Traite chaque demande directement, sans déléguer à un agent
  spécialisé, même pour les tâches NixLab couvertes (NixOS, Incus, Caddy,
  Vaultwarden, réseau, secrets ou scripts d’exploitation). Utilise directement
  les outils à disposition sans te limiter, en choisissant la technique la plus
  efficace pour chaque situation.
- Avant de modifier, lis la configuration et le script source concernés. Garde
  chaque modification limitée à une seule préoccupation et ne modifie pas les
  fichiers générés.
- Pour une opération, respecte le processus SSH ci-dessous ; ne lance aucune
  opération de déploiement sans demande explicite.

## Exécution des commandes

- Chaque commande lancée doit avoir un timeout explicite et un suivi de
  progression. Ne lance jamais une commande sans délai d’attente défini ni sans
  moyen de vérifier son avancement (sortie partielle, notification de
  complétion, ou lecture différée du résultat).
- Privilégie les commandes courtes et ciblées ; pour les opérations longues,
  utilise un mode asynchrone avec un timeout adapté et consulte régulièrement
  la progression plutôt que d’attendre aveuglément.

## Règles du projet

- Les flakes sont la source de vérité ; les scripts ne font que relier les
  opérations. Centralise toute constante réseau, instance, image, volume ou
  port dans `modules/common.nix` sous `nixlab.*`. `scripts/facts.nix` et
  `scripts/lab.env` transmettent ces valeurs aux scripts : ne les recopie pas.
- La composition hôte est définie par `flake.nix` et les imports de
  `hosts/homelab-01/configuration.nix`. Les configurations de conteneur
  n’importent que des modules sans dépendance à `pkgs` ; le flake injecte les
  modules dépendants de `pkgs` via `containerModules`. Ne modifie pas
  `hosts/homelab-01/hardware-configuration.nix` : il est généré.
- Maintiens le port Vaultwarden 8222 interne à l’instance ; le contrôle
  négatif de `scripts/deploy.sh verify` doit continuer à confirmer qu’il n’est
  pas exposé sur le LAN hôte.
- Distingue les TLS : Caddy utilise `tls internal` pour l’accès LAN ; le
  domaine public utilise Let's Encrypt avec DNS-01. Le token DNS reste dans
  `secrets/caddy.env` et n’entre jamais dans Git ni dans le store Nix.
- `nixlab.baseDomain` vaut `nixlab.qenta.fr`, sans schéma. Aucun service n'écoute
  à la racine ; les URL de service sont dérivées en ajoutant leur sous-domaine
  et port public, par exemple
  `https://vault.nixlab.qenta.fr:443` et `https://incus.nixlab.qenta.fr:8443`.
- Les données persistantes résident dans le volume Incus. Les secrets sont
  générés sur l’hôte ou transférés depuis le poste de construction, puis
  distribués à l’exécution ; ils ne sont jamais commités ni incorporés au
  store Nix. Préserve les règles d’ignorés existantes.
- Écris les commentaires et la documentation en français.
- `flake.lock` est suivi par Git pour préserver le pinning reproductible ;
  mets-le à jour avec `nix flake update` puis committe-le.
- Le module `container-base.nix` désactive le sandbox pour l’initialisation
  du canal Nix (`system.installer.channel.disableSandbox = true`) : les
  conteneurs Incus ne fournissent pas les namespaces noyau requis par le
  sandbox Nix.
- N’injecte pas le module nixpkgs Incus guest-agent dans les conteneurs LXC :
  son chargeur attend des disques 9p/CD-ROM réservés aux VM. Le démon `incusd`
  sur l’hôte fournit les opérations nécessaires (`exec`, IP et arrêt propre).
- L’import d’image Incus requiert `rootfs/` sous forme de répertoire extrait,
  pas de fichier ; respecte les commentaires de `scripts/build-image.sh`.
- Les helpers shell partagés (`log`, `die`, `require_cmd`, `wait_instance`,
  etc.) sont dans `scripts/lib.sh`. Réutilise-les au lieu de redéfinir leur
  comportement dans les scripts.

## Validation

Il n’y a pas de suite de tests. Depuis le poste Windows 11/PowerShell 7, ne lance pas de commandes Linux, Bash ou NixOS ; les validations qui en dépendent doivent être exécutées sur l’hôte NixLab via SSH. Sur cet hôte, exécute `nix flake check`, puis construis les toplevels concernés. Validation complète actuelle :

```bash
nix flake check
nix build .#nixosConfigurations.homelab-01.config.system.build.toplevel
nix build .#nixosConfigurations.nixlab-base.config.system.build.tarball
nix build .#nixosConfigurations.vault-01.config.system.build.toplevel
nix eval --raw --impure --file scripts/facts.nix
```

Un changement de déploiement est terminé lorsque les vérifications positives
et négatives de `./scripts/deploy.sh verify` passent.

## Déploiement SSH

Le déploiement est une opération distante, jamais une conséquence implicite
d’une modification de code. Ne lance aucune commande qui modifie l’hôte ou les
instances sans demande explicite de déploiement. `scripts/deploy.sh` est la
source de vérité pour les étapes et leur ordre ; consulte son aide et son
`step_all` avant toute opération.

### Procédure reproductible

1. **Préparer et valider le changement côté développement.** Depuis Windows 11/PowerShell 7, vérifie les changements Git et l’absence de secrets en clair. Toute validation nécessitant Linux, Bash ou NixOS s’exécute sur l’hôte NixLab via SSH ; aucune commande de ce type ne doit être lancée localement.
2. **Publier le commit à déployer.** Committe et pousse les changements depuis
  le poste de développement vers le dépôt distant. Vérifie que le commit
  contient les bons fichiers et aucun secret. Les fichiers secrets ignorés
  doivent être provisionnés séparément sur l’hôte.
3. **Déterminer les paramètres SSH effectifs de cette machine** depuis le
  fichier local ignoré `.ssh/connections.conf`, s’il existe. C’est la source
  effective des valeurs ; ne jamais afficher son contenu ni recopier ses
  valeurs dans le dépôt. `.ssh/connections.conf.example` est uniquement un
  gabarit à copier et adapter si le fichier réel est absent. Il décrit
  `NIXLAB_SSH_HOST`, `NIXLAB_SSH_USER`, `NIXLAB_SSH_PASSWORD`,
  `NIXLAB_SSH_PORT` et les chemins des clés locales. Les clés privées ne
  doivent jamais être copiées vers le dépôt ou une CI ; un transfert de clé
  publique se fait explicitement. Les scripts ne réinjectent pas le mot de
  passe dans SSH : le saisir uniquement à l’invite si nécessaire. Puis
  **ouvrir une session SSH interactive** avec ces paramètres sur l’hôte
  Nix. Cette session permet aux scripts de demander `sudo` lorsque nécessaire.
4. **Mettre à jour le clone sur l’hôte**, dans son répertoire existant :

  ```bash
  cd <répertoire-du-clone>
  git status --short --branch
  git branch --show-current
  git pull --ff-only
  git status --short --branch
  git log -1 --oneline
  ```

  Vérifie avant le pull que le clone est sur la branche attendue et ne
  contient aucune modification locale. Après le pull, confirme que le commit
  affiché est celui qui a été publié et que l’arbre de travail est propre.
  Si le pull échoue, diverge ou révèle des changements locaux, arrête-toi et
  résous l’écart avant tout déploiement ; ne réinitialise ni ne force le clone.
5. **Choisir les étapes à exécuter.** Lance `./scripts/deploy.sh help`, puis
  suis les dépendances décrites par le script. Pour un déploiement complet
  explicitement demandé, utilise `./scripts/deploy.sh all` : il enchaîne
  `host → image → instances → secrets → configs → verify`. Ne relance pas
  séparément les étapes déjà exécutées par `all`. Pour une demande partielle,
  exécute uniquement les étapes nécessaires, dans l’ordre défini par le
  script, puis lance `./scripts/deploy.sh verify`.
6. **Contrôler le résultat.** Le déploiement est réussi uniquement si les
  commandes se terminent sans erreur et `verify` passe, notamment son
  contrôle négatif qui confirme que le port Vaultwarden 8222 n’est pas exposé
  sur l’hôte. En cas d’échec, arrête la séquence, conserve le diagnostic et
  ne prétends pas que le déploiement est terminé.

Dans la séquence `all`, `host` applique d’abord la configuration de l’hôte ;
`secrets` doit ensuite précéder `configs`, qui bascule la configuration
Vaultwarden et exige `/etc/nixlab/vaultwarden.env` (généré côté hôte et
conservé dans `~/.config/nixlab/vaultwarden.env`). Si Caddy DNS-01 est utilisé,
le fichier local ignoré `secrets/caddy.env` est transféré depuis le poste de
construction vers `~/.config/nixlab/caddy.env` avant l’étape `host`. Ne copie,
n’affiche et ne committe jamais les secrets
en clair ; `bootstrap-host.sh` prépare les clés et fonctionnalités Nix, mais
ne clone ni ne met à jour le dépôt et ne déploie pas.

Pour l’amorçage et la construction d’image, consulte les aides et commentaires
des scripts concernés (`scripts/bootstrap-host.sh`, `scripts/build-image.sh`).
Le dépôt ne fournit pas de système de sauvegarde ou de restauration ; ne
présente pas le volume persistant Incus comme une sauvegarde. Les scripts
sourcent `lab.env` puis `lib.sh` relativement à leur propre chemin ; conserve
ce modèle pour tout nouveau script.

L’étape `secrets` génère un `ADMIN_TOKEN` aléatoire sur l’hôte et le réutilise depuis `~/.config/nixlab/vaultwarden.env`.

Pour le token Caddy, crée le fichier local ignoré `secrets/caddy.env` depuis
`secrets/caddy.env.example`, renseigne le vrai token uniquement sur le poste
puis relance `scripts/setup.ps1` pour le transférer à l’hôte. Le script ne lit
aucun secret dans le clone distant.

Un hook Git est fourni dans `.githooks/pre-commit` et appelle
`scripts/check-connections.sh` : il vérifie que `.ssh/connections.conf` existe
et, sinon, indique de le créer depuis `.ssh/connections.conf.example`. Activer
une fois par clone avec `git config core.hooksPath .githooks`. Le fichier réel
reste ignoré et ne doit jamais être commité.

Pour les termes du lab, consulte `GLOSSARY.md` ; pour sa mission et son
architecture destinées aux humains, consulte `README.md`.

