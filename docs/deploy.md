# Déploiement

Retour : [../README.md](../README.md) · Index : [README.md](README.md)

Guide pas-à-pas pour installer NixLab sur votre VM/serveur NixOS. Tout le déploiement se fait **sur la VM** : Windows 11 (ou tout autre poste) n'est qu'un client SSH / VS Code, il n'y a pas de Nix côté client.

## Prérequis

- Un serveur ou une VM sous **NixOS 26.11** (`x86_64-linux`), avec `hardware-configuration.nix` présent dans `/etc/nixos/` (le flake le lit via `file:///etc/nixos/hardware-configuration.nix`).
- Un accès **SSH** à cette VM (utilisateur `admin`, dépôt dans `~/nixlab`).
- Un **nom de domaine** dont le DNS est géré chez **Infomaniak** (certificats Caddy en DNS-01) et un jeton API Infomaniak.
- Un compte **Tailscale** et une clé d'auth (`tskey-auth-...`).
- Un compte **kDrive** (identifiant de drive + jeton OAuth) et un **stockage SMB** sur votre réseau local.
- Un **bot Telegram** et, pour les alertes de repli, une application OAuth **Zoho Mail**.
- Un dépôt Git accessible depuis la VM pour récupérer le code ; les secrets restent sur la VM.

## 1. Récupérer le dépôt

Branche de travail : `nixlab_lite`.

```bash
git clone --branch nixlab_lite https://github.com/Qentah/nixlab.git ~/nixlab
```

Si vous utilisez un autre chemin que `~/nixlab` (`/home/admin/nixlab` par défaut), adaptez `repoDir` à l'étape suivante : tous les chemins de secrets en découlent.

## 2. Adapter `constants.nix`

`constants.nix` est la source de vérité unique ; les addins l'importent, ne dupliquez jamais une valeur ailleurs.

| Clé | Valeur par défaut | À faire |
| --- | --- | --- |
| `baseDomain` | `lab.qenta.fr` | Remplacer par votre domaine ; `vaultDomain`, `cockpitDomain`, `clawDomain` suivent automatiquement |
| `kdriveDriveId` | `2743823` | Remplacer par l'identifiant de votre compte kDrive |
| `hostname` | `nixlab` | À conserver sauf besoin : voir les alignements ci-dessous |
| `repoDir` | `/home/admin/nixlab` | À aligner si le dépôt n'est pas dans `~/nixlab` |

Si vous changez `hostname` ou `repoDir`, alignez aussi :

- `scripts/rebuild.sh` : le `#nixlab` codé en dur dans `sudo nixos-rebuild switch --flake "$build#nixlab"` ;
- le nom du tunnel VS Code (`constants.hostname`) et donc l'URL `vscode.dev/tunnel/<hostname>` (voir [vscode-tunnel.md](vscode-tunnel.md)) ;
- votre alias SSH local.

## 3. Préparer les secrets

Chaque gabarit `*.example` se copie vers son fichier réel, à côté, avec des permissions restrictives. Ces fichiers ne sont **jamais** dans Git ni dans le store Nix (`scripts/rebuild.sh` exclut `secrets/`).

| Gabarit | Fichier réel | Contenu |
| --- | --- | --- |
| `secrets/caddy/caddy.env.example` | `secrets/caddy/caddy.env` | `INFOMANIAK_API_TOKEN` |
| `secrets/kdrive-sync/token.json.example` | `secrets/kdrive-sync/token.json` | Jeton OAuth kDrive (JSON) |
| `secrets/restic/password.example` | `secrets/restic/password` | Phrase de passe du dépôt Restic |
| `secrets/restic/rclone.conf.example` | `secrets/restic/rclone.conf` | Remotes LAN `lan-storage` et alias `lan` (mots de passe via `rclone obscure -`) ; le remote kDrive `[kdrive-native]` est généré au runtime dans `/var/lib/kdrive-sync/rclone.conf` depuis `token.json` |
| `secrets/tailscale/tailscale.authkey.example` | `secrets/tailscale/tailscale.authkey` | Clé d'auth Tailscale (`tskey-auth-...`) |
| `secrets/telegram/agent.env.example` | `secrets/telegram/agent.env` | `TELEGRAM_BOT_TOKEN`, `TELEGRAM_ALLOWED_USER_ID`, `OPENCODE_API_KEY` |
| `secrets/zoho/zoho.env.example` | `secrets/zoho/zoho.env` | `ZOHO_CLIENT_ID`, `ZOHO_CLIENT_SECRET`, `ZOHO_REFRESH_TOKEN`, `ZOHO_DC`, `ZOHO_FROM` (`ZOHO_ACCOUNT_ID` optionnel) |

Exemple pour un gabarit (à répéter pour chacun) :

```bash
cd ~/nixlab
cp secrets/caddy/caddy.env.example secrets/caddy/caddy.env
chmod 600 secrets/caddy/caddy.env
chmod 700 secrets/restic secrets/tailscale secrets/telegram secrets/zoho secrets/kdrive-sync
```

Renseignez ensuite chaque fichier avec vos propres valeurs. Détail des variables et des remotes rclone : [architecture.md](architecture.md#secrets).

## 4. Premier déploiement

Sur la VM, une fois `constants.nix` et les secrets en place :

```bash
# Optionnel : valider le flake sans compiler (~7 s)
nix eval --raw .#nixosConfigurations.nixlab.config.system.build.toplevel.drvPath

# Déployer
bash ~/nixlab/scripts/rebuild.sh
```

`scripts/rebuild.sh` copie le dépôt dans un dossier temporaire (sans `secrets/` ni `.git`, pour que Nix ne les copie pas dans le store) puis lance `sudo nixos-rebuild switch --flake "$build#nixlab"`.

> **Piège OpenClaw** : le schéma de configuration est strict — une clé inconnue fait échouer le gateway (bot muet, 502 sur le vhost). Voir [openclaw.md](openclaw.md#pièges-et-validation) avant de modifier les addins.

## 5. Mise en service (une fois)

Ces étapes demandent une action manuelle après le premier rebuild :

- **Tunnel VS Code + accès GitHub** : authentification GitHub (`code tunnel user login --provider github`), redémarrage du service, clé de déploiement `/home/admin/.ssh/github_nixlab`. Procédure complète : [vscode-tunnel.md](vscode-tunnel.md).
- **Sauvegardes manuelles** : vérifiez le premier cycle et lancez une sauvegarde à la demande (`sudo systemctl start vaultwarden-backups-lan.service`, puis `-kdrive`). Voir [backups.md](backups.md).
- **Miroir kDrive** : le fichier d'état partagé `/var/lib/kdrive-sync/rclone.conf` (généré au premier passage par le script partagé `lib/kdrive-state.nix`, appelé par les `preStart` de `kdrive-sync` et de `restic`, verrouillé et atomique) porte le remote `[kdrive-native]` ; relancez le service concerné après avoir modifié le remote.
- **Vaultwarden** : créez votre compte, puis restreignez les inscriptions (`SIGNUPS_ALLOWED`) si le service est joignable depuis un réseau partagé.

## 6. Vérifications post-déploiement

```bash
systemctl status openclaw.service vscode-tunnel.service
systemctl list-timers 'vaultwarden-backups-*' 'kdrive-sync.timer'
journalctl -u openclaw | grep -i invalid
code tunnel status
```

- Les vhosts répondent en HTTPS : `https://vault.<baseDomain>` (LAN ou tailnet) ; `https://cockpit.<baseDomain>` et `https://claw.<baseDomain>` sont réservés au tailnet (403 sinon).
- Caddy a obtenu ses certificats (jeton Infomaniak valide, DNS propagé) : `journalctl -u caddy`.
- Tailscale est connecté (`tailscale status`) et SSH répond sur `tailscale0`.
- Une sauvegarde `lan` a produit un snapshot, sans alerte `telegram-failure@`.

## Aller plus loin

| Sujet | Document |
| --- | --- |
| Structure du flake, `constants.nix`, secrets, scripts, plugins | [architecture.md](architecture.md) |
| Tailscale, Caddy, Vaultwarden, QEMU, accès réseau | [services.md](services.md) |
| Restic, miroir kDrive, notifications et alertes | [backups.md](backups.md) |
| KVM/Cockpit et VM Windows 11 | [cockpit-machines.md](cockpit-machines.md) |
| Agent Nixy, schéma strict, plugins, Control UI | [openclaw.md](openclaw.md) |
| Tunnel VS Code, `nix-ld`, accès GitHub | [vscode-tunnel.md](vscode-tunnel.md) |
| Conventions et pièges pour l'agent | [../AGENTS.md](../AGENTS.md) |
