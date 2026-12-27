# NixLab — environnement de développement autonome

Date : 2026-12-27. Statut : approuvé (clé de déploiement dédiée retenue).

## Intention

Développer depuis Windows 11 en envoyant le dépôt sur la VM (`ops/1.push.ps1`)
puis en rebuildant à distance devient limitant : la VM n'est qu'une cible de
déploiement. NixLab doit devenir le poste de développement : on s'y connecte
dans VS Code grâce à un tunnel GitHub, on modifie et on build le système sur
place, et GitHub ne reçoit `main` que lorsque la version est jugée stable.

## Objectifs

- Accéder au dépôt `~/nixlab` de la VM depuis VS Code (client web ou bureau)
  sans ouvrir de port entrant ni de service accessible publiquement.
- Éditer, commiter et rebuilder (`scripts/rebuild.sh`) directement sur la VM.
- Disposer de `git push` vers `Qentah/nixlab` uniquement à la demande.
- La VM reste la seule source de vérité du code ; Windows n'écrase plus son
  arborescence.
- Les secrets restent hors Git et hors du store Nix.

## Non-objectifs

- Pas de GitHub Codespaces, de conteneur de dev ni de CI : le build reste sur
  la VM.
- Pas de déploiement automatique de `main` à chaque commit.
- Pas de refonte des limites de build existantes (`max-jobs = 1`, `cores = 2`,
  garde-fou mémoire du daemon Nix).
- Pas de nouvel accès public : ni port ouvert, ni vhost Caddy supplémentaire.

## Contraintes et constat

- La VM est joignable par SSH (`nixlab-lite`), avec 159 Gio libres, Git 2.56 et
  Nix 2.35.6. Le dépôt y est propre sur `nixlab_lite` (`c076f75`).
- `pkgs.vscode` de nixpkgs ne permet pas `code tunnel` sur NixOS : le serveur
  VS Code téléchargé dynamiquement ne tourne pas avec la glibc NixOS
  (nixpkgs #250794). `pkgs.vscode-fhs` fournit l'environnement FHS nécessaire.
- VS Code Remote Tunnels authentifie l'hébergement et le client sur un même
  compte GitHub. Le trafic sortant suffit, aucun port entrant n'est requis.
- Aucun identifiant GitHub d'écriture n'existe aujourd'hui sur la VM.

## Approches écartées

- **SSH + extension Remote-SSH** : déjà possible mais ne répond pas à la
  demande de tunnel GitHub et ne marche pas depuis `vscode.dev`.
- **code-server/openvscode-server derrière Caddy + Tailscale** : expose un
  nouveau service web et ne s'appuie pas sur le tunnel GitHub demandé.
- **GitHub Codespaces** : le build aurait lieu ailleurs que sur la VM.

## Solution retenue

### Accès VS Code

Nouvel addin `addins/vscode-tunnel.nix`, importé par `flake.nix` :

- autorise les paquets non libres uniquement pour `vscode` et `code` via
  `nixpkgs.config.allowUnfreePredicate` ;
- installe `pkgs.vscode-fhs` (CLI `code` disponible pour `admin`) ;
- déclare le service systemd système `vscode-tunnel`, exécuté sous `admin`,
  lancé au démarrage et relancé automatiquement :
  `code tunnel --accept-server-license-terms --name nixlab --no-sleep` ;
- l'authentification GitHub se fait une fois, en interactif, avec
  `code tunnel user login --provider github` (code d'appareil). Les
  identifiants restent dans le home de `admin`, hors dépôt et hors store.

### Accès en écriture à GitHub

- Clé SSH ed25519 dédiée à ce dépôt, générée sur la VM dans
  `/home/admin/.ssh/github_nixlab`. Sa clé publique est ajoutée comme *deploy
  key* avec droit d'écriture sur `Qentah/nixlab` uniquement.
- Le remote `origin` passe de HTTPS à
  `git@github.com:Qentah/nixlab.git`, identité SSH configurée pour cette clé
  (bloc `github.com` dans `/home/admin/.ssh/config`).
- Identité Git locale du dépôt : `Qentah <qh.soft@mailo.fr>`.
- Le `fetch` récupère au minimum `main` et la branche de travail courante.
  La clé privée et la configuration SSH ne sont jamais versionnées.

### Flux de travail

- `~/nixlab` sur la VM est la source de vérité. Les modifications sont
  commitées localement sur la branche de travail (`nixlab_lite` à ce jour),
  puis rebuildées via `bash scripts/rebuild.sh` dans le terminal VS Code.
- Publication d'une version stable, à la main uniquement : fast-forward de
  `main` sur la branche de travail, `git push origin main` (et éventuellement
  la branche de travail). GitHub n'est pas mis à jour par le build.
- `ops/1.push.ps1` et `ops/2.rebuild.ps1` sont supprimés : le premier écraserait
  le travail réalisé sur la VM. `ops/0.init_ssh.ps1` reste l'amorçage SSH.
- `AGENTS.md` décrit le nouveau flux ; le README public n'est pas modifié
  sauf mention utile du tunnel.

## Mise en service et vérifications

1. Déployer le flake (push initial + `scripts/rebuild.sh`), vérifier que
   `nixos-rebuild switch` réussit et que le service `vscode-tunnel` est actif
   et activé au boot. `code tunnel` n'a d'effet qu'après authentification.
2. Se connecter en SSH en tant que `admin` pour `code tunnel user login
   --provider github`, puis vérifier `code tunnel status` et les journaux du
   service. L'URL `https://vscode.dev/tunnel/nixlab` doit ouvrir le dépôt.
3. Générer la clé de déploiement, ajouter la clé publique sur GitHub, passer
   le remote en SSH, vérifier `ssh -T git@github.com` et un `git push
   --dry-run` avant tout envoi réel.
4. Depuis le terminal du tunnel : modifier un fichier sans conséquence,
   `git commit` local, `bash scripts/rebuild.sh`, puis vérifier que le service
   et le tunnel reviennent. Commiter les changements de mise en place sur la
   VM (la copie Windows devient un simple miroir en lecture).
5. Ne rien pousser sur `main` sans décision explicite de l'utilisateur.

## Reste à faire au build

- Vérifier que le prédicat `allowUnfreePredicate` couvre bien `vscode-fhs`
  (nom évalué sur le nixpkgs épinglé : `code` pour le wrapper, `vscode` pour
  le paquet sous-jacent).
- Confirmer le comportement de `code tunnel` sous systemd (pas de TTY,
  identifiants persistants) et ajuster l'unité si nécessaire.
- Mettre à jour `AGENTS.md` (module, service, scripts supprimés, déploiement).
