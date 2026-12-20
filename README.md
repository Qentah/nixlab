# NixLab

Petit homelab **NixOS + Incus** : un hôte NixOS headless expose Vaultwarden
derrière Caddy et héberge un assistant IA Telegram (DSH + Beam Contributor).
Le dépôt est la source de vérité de la configuration ; les configurations Nix
restent la source de vérité du système.

- Exploitation, diagnostic, rollback, sauvegardes et PRA : [RUNBOOK.md](RUNBOOK.md)
- Architecture, invariants et règles agents : [AGENTS.md](AGENTS.md)
- Intégration continue : [`.github/workflows/ci.yml`](.github/workflows/ci.yml)

## Architecture en bref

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

Les constantes du lab (`nixlab.*`) sont exposées par l'output `flake.nixlab` ;
`scripts/facts.nix` les émet en affectations shell simples, non surchargeables
par l'environnement.

## Prérequis

- Hôte NixOS `x86_64-linux` avec Nix Flakes, accès `admin` (SSH par clés,
  `sudo`) et `nixos-generate-config` ; `hardware-configuration.nix` est généré
  sur l'hôte dans `/etc/nixos/` et n'est jamais commité.
- Réservation DHCP pour l'IP LAN **IPv4** de l'hôte (`NIXLAB_SSH_HOST`,
  obligatoire et validée par assertion à l'évaluation impure) ; Caddy lie cette
  adresse sans condition (`bind`, redirection HTTP→HTTPS et site `tls internal`
  par IP). Ports `22/80/443/8443` joignables, domaine `nixlab.qenta.fr` et DNS
  Infomaniak pilotable (ACME DNS-01).
- Poste de développement Windows + PowerShell 7 + Git + clé SSH. **Nix et les
  commandes de déploiement ne s'exécutent pas sur le poste** ; les validations
  Nix se font sur l'hôte.
- `admin` est le seul compte SSH (clés uniquement, root refusé) ; son mot de
  passe sert à `sudo` et à la console Proxmox/ttyS0.

## Installation

1. Copier `.ssh/connections.conf.example` vers `.ssh/connections.conf` et
   renseigner l'hôte, les chemins et la clé locale (fichier ignoré par Git).
2. Préparer les secrets dans `secrets/` (gabarits `*.example`, jamais commités) :
   `caddy.env`, `opencode-go.key` et `telegram.env` sont requis pour le parcours
   complet ; `backup.conf` et `tailscale.authkey` sont optionnels (voir la
   matrice ci-dessous). La clé **publique** SSH de l'opérateur sert de
   destinataire `age` ; sa clé privée reste sur le poste et dans le
   gestionnaire de mots de passe.
3. Afficher le plan sans modifier l'hôte ni exiger les secrets :

   ```powershell
   .\scripts\setup.ps1 -WhatIf
   ```

4. Lancer le parcours complet : le setup exige et valide `caddy.env`,
   `telegram.env` et `opencode-go.key`, transfère cette dernière vers
   `~/.config/nixlab/opencode-go.key`, normalise les fichiers en LF, puis
   enchaîne `bootstrap-windows.ps1`, `bootstrap-host.sh` et `deploy.sh all`
   (`host` → `image` → `instances` → `secrets` → `configs` → `verify`) :

   ```powershell
   .\scripts\setup.ps1
   ```

   Équivalent manuel : `bootstrap-windows.ps1`, copie du dépôt sur l'hôte,
   `bootstrap-host.sh`, puis `./scripts/deploy.sh all`.

5. Créer les comptes Vaultwarden : les inscriptions sont **fermées par
   défaut** (`SIGNUPS_ALLOWED = false`). Les comptes se créent par invitation
   dans l'interface d'administration ou, pour le bootstrap initial, en
   activant temporairement `SIGNUPS_ALLOWED = true` dans
   `containers/vaultwarden/configuration.nix`, en exécutant
   `./scripts/deploy.sh configs`, en créant les comptes, puis en remettant
   `false` et en redéployant `configs` (détail : [RUNBOOK.md](RUNBOOK.md)).
6. Escrower hors hôte l'`ADMIN_TOKEN` Vaultwarden
   (`~/.config/nixlab/vaultwarden.env` sur l'hôte) et la clé privée SSH de
   l'opérateur (ou la clé `age` dédiée) : sans eux, le PRA est impossible.
7. Tailscale (optionnel) : ajouter `secrets/tailscale.authkey`, puis configurer
   l'ACL du tailnet pour restreindre `ssh` à `users: ["admin"]`. `--ssh` est
   conservé ; sans ACL adaptée, la politique par défaut autorise aussi `root`.

## Secrets

| Source sur le poste | Requis | Usage et destination |
| --- | --- | --- |
| `secrets/caddy.env` | oui | Jeton DNS Infomaniak (ACME DNS-01) → `/etc/nixlab/caddy.env` (0600). |
| `secrets/opencode-go.key` | oui (assistant) | Clé API OpenCode Go ([gabarit](secrets/opencode-go.key.example)) → `~/.config/nixlab/opencode-go.key` → `/etc/nixlab/opencode-go.key` → `assistant.env` dans `assistant-01` (0600). |
| `secrets/telegram.env` | oui (assistant) | `TELEGRAM_BOT_TOKEN` + `TELEGRAM_CHAT_ID` → `/etc/nixlab/telegram.env` → `assistant.env` (0600). |
| `secrets/backup.conf` | optionnel (recommandé) | Cibles rclone INI ([gabarit](secrets/backup.conf.example)) → `/etc/nixlab/backup.conf` (0640, `pass` obscurci par `rclone`). |
| `secrets/tailscale.authkey` | optionnel | Clé `tskey-auth-…` → `/etc/nixlab/tailscale.authkey` (0600) ; active Tailscale et Tailscale SSH. |
| `~/.config/nixlab/vaultwarden.env` (hôte) | généré | `ADMIN_TOKEN` aléatoire remis à `vault-01` (`/etc/nixlab/vaultwarden.env`) ; à escrower hors hôte. |
| `~/.config/nixlab/backup-recipient.pub` (hôte) | oui pour l'export | Clé publique SSH de l'opérateur ou `age1…` → `/etc/nixlab/age-recipient.pub` ; la clé privée n'est jamais stockée sur l'hôte. |

Tous les fichiers `secrets/**` et `.ssh/**` sont ignorés par `.gitignore`, sauf
leurs gabarits d'exemple (`*.example`) ; le hook pre-commit refuse tout secret
indexé. Sans
`backup.conf`, les exports hors site échouent (alerte après la grâce initiale)
et `backup` reste à configurer avant le PRA.

## Commandes du quotidien

```bash
# Sur l'hôte (le dépôt est mis à jour depuis le poste, jamais poussé depuis l'hôte)
GIT_EDITOR=true git pull --no-rebase
. ./scripts/lab.env                  # avant toute commande Nix manuelle (--impure)

./scripts/deploy.sh configs          # changement applicatif (vault-01 + assistant-01)
./scripts/deploy.sh host             # changement de la configuration hôte
./scripts/deploy.sh verify           # validation bloquante de bout en bout
sudo nixlab-health                   # contrôle léger (0 OK, 1 échec, 2 avertissement)
sudo nixlab-health --deep            # + drill SQLite et présence des archives distantes
sudo nixlab-vault-backup list        # snapshots locaux
sudo nixlab-vault-backup drill       # intégrité SQLite du dernier snapshot
./scripts/cleanup.sh -n              # plan de nettoyage ; puis ./scripts/cleanup.sh
```

Le détail des étapes, des diagnostics, du rollback et du PRA se trouve dans
[RUNBOOK.md](RUNBOOK.md). Les 6 suites hermétiques (`backup-kdrive.sh`,
`backup-snapshot.sh`, `cleanup.sh`, `health.sh`, `events-journal.sh`,
`assistant.sh` ; sans Nix ni Incus ; `jq` et `python3` requis) se lancent
localement et en CI avec `bash tests/run.sh`.
