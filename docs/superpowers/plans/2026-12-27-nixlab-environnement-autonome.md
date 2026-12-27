# NixLab — environnement de développement autonome : plan d'implémentation

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Rendre la VM NixLab utilisable comme poste de développement et de build via un tunnel VS Code authentifié GitHub, avec publication manuelle sur GitHub.

**Architecture:** Un addin NixOS installe `pkgs.vscode-fhs` et un service systemd `vscode-tunnel` lançant `code tunnel` sous `admin`. L'accès en écriture GitHub passe par une clé de déploiement SSH dédiée au dépôt. La VM devient la source de vérité ; les scripts Windows de push/rebuild sont retirés.

**Tech Stack:** NixOS 26.11, flakes, VS Code Remote Tunnels (`pkgs.vscode-fhs`), systemd, Git, SSH ed25519.

**Spec:** [2026-12-27-nixlab-environnement-autonome-design.md](../specs/2026-12-27-nixlab-environnement-autonome-design.md)

## Global Constraints

- Pas de port entrant, pas de vhost Caddy, pas de secret dans Git ou le store Nix.
- `main` n'est pushé que sur décision explicite de l'utilisateur ; ne jamais publier automatiquement.
- Nom du tunnel : `nixlab` (= `constants.hostname`). Utilisateur du service : `admin`.
- Identité Git locale du dépôt VM : `Qentah <qh.soft@mailo.fr>`.
- Les scripts `ops/1.push.ps1` et `ops/2.rebuild.ps1` ne doivent plus pouvoir écraser la VM.
- Pas de Nix sur Windows : la validation passe par un rebuild sur la VM.

## Review Focus

- Le prédicat `allowUnfreePredicate` doit couvrir le wrapper FHS (`code`) et `vscode` ; sinon `nixos-rebuild` échoue.
- Le service doit rester actif après un redémarrage et après un rebuild qui ne change pas son unité.
- `code tunnel` sans TTY doit lire des identifiants persistants dans `/home/admin`.
- Le remote SSH doit fonctionner avec la seule clé de déploiement, sans casser `ssh nixlab-lite` de Windows.
- Les secrets locaux de `~/nixlab/secrets` doivent survivre au redéploiement et rester `git status` propre.

---

### Task 1 : Addin tunnel VS Code et flake

**Files:**
- Create: `addins/vscode-tunnel.nix`
- Modify: `flake.nix`

- [ ] **Step 1 : Créer l'addin**

```nix
{ pkgs, lib, ... }:

let
  constants = import ../constants.nix;
in
{
  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "vscode" "code" ];

  environment.systemPackages = [ pkgs.vscode-fhs ];

  systemd.services.vscode-tunnel = {
    description = "Tunnel VS Code Remote Tunnels (GitHub)";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      User = "admin";
      Group = "users";
      WorkingDirectory = "/home/admin";
      Environment = [ "HOME=/home/admin" ];
      ExecStart = "${pkgs.vscode-fhs}/bin/code tunnel --accept-server-license-terms --name ${constants.hostname} --no-sleep";
      Restart = "always";
      RestartSec = 5;
    };
  };
}
```

- [ ] **Step 2 : Ajouter `./addins/vscode-tunnel.nix` aux modules de `flake.nix`.**

- [ ] **Step 3 : Vérifier l'évaluation Nix sur la VM via un bundle Git**
  - Transférer le commit et faire `git bundle` → `git fetch` sur la VM, sans publier sur GitHub.
  - `git -C ~/nixlab status --short` propre après l'import (hors éventuels fichiers locaux).
  - `NIXPKGS_ALLOW_UNFREE=1 nix eval --impure ~/nixlab#nixosConfigurations.nixlab.config.systemd.services.vscode-tunnel.serviceConfig.ExecStart` affiche la commande `code tunnel ...`.

- [ ] **Step 4 : Commit**

```bash
git add addins/vscode-tunnel.nix flake.nix
git commit -m "feat(dev): exposer NixLab via un tunnel VS Code"
```

### Task 2 : Retirer les scripts Windows et mettre à jour la documentation

**Files:**
- Delete: `ops/1.push.ps1`, `ops/2.rebuild.ps1`
- Modify: `AGENTS.md`

- [ ] **Step 1 : Supprimer les deux scripts devenus dangereux (ils écrasent la VM).**
- [ ] **Step 2 : Mettre `AGENTS.md` à jour** : nouvel addin, service `vscode-tunnel`, suppression des scripts, flux VM source de vérité, build local, publication manuelle de `main`, configuration de la clé de déploiement.
- [ ] **Step 3 : Vérifier `git status` et `git diff --stat` ; commit.**

```bash
git rm ops/1.push.ps1 ops/2.rebuild.ps1
git add AGENTS.md
git commit -m "docs(dev): faire de la VM la source de vérité"
```

### Task 3 : Déployer et vérifier le système

- [ ] **Step 1 : Importer les commits sur la VM** via bundle (préserve `secrets/`), puis lancer `bash scripts/rebuild.sh` (sudo NOPASSWD déjà en place).
- [ ] **Step 2 : Vérifier** `systemctl is-enabled vscode-tunnel`, `systemctl is-active vscode-tunnel`, `nixos-rebuild` exit 0, `command -v code`. Le premier démarrage peut échouer avant authentification — normal à ce stade ; noter le message.
- [ ] **Step 3 : Vérifier que `~/nixlab/secrets` est toujours là et ignoré par Git.**

### Task 4 : Authentifier le tunnel et l'accès GitHub

- [ ] **Step 1 :** Sous `admin`, lancer `code tunnel user login --provider github`, communiquer le code d'appareil à l'utilisateur et attendre l'autorisation.
- [ ] **Step 2 :** Démarrer/relancer `vscode-tunnel` (ou `nixos-rebuild switch`) ; vérifier `code tunnel status` et `journalctl -u vscode-tunnel` (tunnel connecté, URL `vscode.dev/tunnel/nixlab`).
- [ ] **Step 3 :** Générer `/home/admin/.ssh/github_nixlab` (ed25519, sans passphrase), ajouter la clé publique comme deploy key avec écriture sur `Qentah/nixlab` (si `gh` authentifié est disponible ; sinon fournir la clé publique à l'utilisateur).
- [ ] **Step 4 :** Déclarer `github.com` dans `~/.ssh/config` (IdentityFile dédié, IdentitiesOnly), ajouter les clés d'hôte GitHub à `~/.ssh/known_hosts`, passer `origin` en `git@github.com:Qentah/nixlab.git`, régler l'identité locale du dépôt.
- [ ] **Step 5 :** Vérifier `ssh -T git@github.com` et `git push --dry-run origin nixlab_lite:main`. Ne pas pousser pour de vrai sans décision explicite.

### Task 5 : Clôturer la mise en service

- [ ] **Step 1 :** Vérifier que le dépôt VM est propre et que les commits de mise en place y sont bien présents.
- [ ] **Step 2 :** Mettre à jour les todos et livrer le bilan (URL du tunnel, commandes de publication, points restant à la main de l'utilisateur).
