# NixLab — Guidelines

Flake NixOS 26.11 (x86_64-linux) pour la VM `nixlab`, joignable via l'alias SSH `nixlab-lite`.
Plateforme de dev initiale : Windows 11 avec PowerShell 7.

## Structure
- `flake.nix` : entrée + liste `modules` ; `configuration.nix` : base système ; `addins/*.nix` : modules activables.
- `constants.nix` : toutes les valeurs partagées (hostname, domaines, ports, chemins). L'importer via `./constants.nix` (racine) ou `../constants.nix` (addins). Ne jamais dupliquer une valeur.
- `secrets/` : ignoré par Git sauf `*.example`. `ops/2.push.ps1` transfère les fichiers suivis + tout `secrets/` vers `~/nixlab`.
- `hardware-configuration.nix` vit sur la VM (`/etc/nixos`), hors dépôt.

## Conventions
- Nouvel addin : créer `addins/<nom>.nix` (`{ ... }:` ou `{ pkgs, ... }:`), puis l'ajouter à `modules` dans `flake.nix`.
- Secrets : jamais dans Git ni dans le store Nix. Passer le chemin en chaîne (ex. `environmentFile`, `authKeyFile`), lu au runtime ; fournir un gabarit `.example` suivi.
- Nix : 2 espaces, modules concis. Commentaires et commits en français, commits conventionnels `feat(scope): ...`.
- Scripts `ops/*.ps1` : PowerShell 7 (`#Requires -Version 7.0`, `$ErrorActionPreference = 'Stop'`).

## Déploiement
- `ops/2.push.ps1` puis `ops/3.rebuild.ps1` (dans cet ordre, uniquement sur demande explicite). `scripts/rebuild.sh` copie le dépôt sans `secrets/` ni `.git` et lance `nixos-rebuild switch --flake <tmp>#nixlab`.
- Setup SSH initial : `ops/0.ssh.ps1`, puis `ops/1.ssh_test.ps1`.
- Pas de Nix en local : la validation se fait au rebuild (`nix flake check` si Nix est disponible).
