# Sauvegardes, miroir kDrive et alertes

Retour : [../AGENTS.md](../AGENTS.md) · Index : [README.md](README.md)

## Vue d'ensemble

| Addin | Rôle | Dépend de |
| --- | --- | --- |
| `restic.nix` | Sauvegardes chiffrées de Vaultwarden vers `lan` et `kdrive` | — |
| `kdrive-sync.nix` | Miroir rclone de kDrive vers le stockage SMB du LAN | `restic` |
| `notify.nix` | Alertes Telegram (repli mail Zoho) sur échec systemd + rappel mensuel | — |

## `addins/restic.nix`

Sauvegarde `constants.vaultwardenBackupDir` vers deux cibles :

| Cible | Planning | Rétention | Dépôt |
| --- | --- | --- | --- |
| `lan` | Horaire (`hourly`) | `--keep-within 7d` | `rclone:lan:vaultwarden` |
| `kdrive` | Quotidien (`daily`) | `--keep-last 5` | `rclone:kdrive:vaultwarden` |

Configuration `services.restic.backups.vaultwarden-<cible>` :

- `rcloneConfigFile = constants.resticRcloneConfigFile`
- `passwordFile = constants.resticPasswordFile`
- `paths = [ constants.vaultwardenBackupDir ]`
- `initialize = true`, `timerConfig = null`

Orchestration :

- Les timers amont (`backup-vaultwarden`) sont neutralisés (`wantedBy = lib.mkForce [ ]` sur le service et le timer) pour ne pas réécrire la copie locale pendant les lectures Restic.
- Ce sont les unités `vaultwarden-backups-<cible>.service` / `.timer` qui pilotent tout :
  1. verrou `flock` sur `/run/vaultwarden-backups.lock` ;
  2. `systemctl start backup-vaultwarden.service` ;
  3. `systemctl start restic-backups-vaultwarden-<cible>.service`.
- `OnFailure=` sur `telegram-failure@vaultwarden-backups-<cible>.service`.
- Sudo `NOPASSWD` : `systemctl start vaultwarden-backups-<cible>.service` (sauvegarde manuelle sans mot de passe).

Unités utiles : `restic-backups-vaultwarden-<cible>.service`, `vaultwarden-backups-<cible>.timer`.

Sauvegarde manuelle :

```bash
sudo systemctl start vaultwarden-backups-lan.service
sudo systemctl start vaultwarden-backups-kdrive.service
```

## `addins/kdrive-sync.nix`

- Miroir rclone `kdrive-native:` → `lan-storage:Files/Sync/kdrive/`.
- Timer toutes les 15 minutes : `OnCalendar = "*:00,15,30,45:00"`, `AccuracySec = "1s"`, `DeferReactivation = true` (ne pas rejouer immédiatement un créneau manqué).
- Garde-fou : `--max-delete 100` (plafond de suppressions par passage), `--create-empty-src-dirs`.
- `rclone` est ajouté à `environment.systemPackages`.
- `OnFailure=` sur `telegram-failure@kdrive-sync.service`.
- Fichier d'état : `/var/lib/kdrive-sync/rclone.conf` (`StateDirectory = "kdrive-sync"`, `0700`).
  - Généré au premier passage par `preStart` : copie de `constants.resticRcloneConfigFile` + ajout du remote :
    ```ini
    [kdrive-native]
    type = kdrive
    drive_id = <constants.kdriveDriveId>
    root_folder_id = private
    token = <contenu JSON de constants.kdriveSyncTokenFile>
    ```
  - Le `preStart` sort immédiatement si le fichier existe déjà (rclone doit pouvoir réécrire son refresh token dans ce fichier hors dépôt).
  - Pour changer de remote : supprimer ou éditer `/var/lib/kdrive-sync/rclone.conf` sur la VM, puis relancer le service.
- Dépend de l'addin `restic` et du secret kDrive (`secrets/kdrive-sync/token.json`, `kdriveDriveId`).

## `addins/notify.nix`

Scripts générés :

- `nixlab-telegram-send` : envoie un message Telegram ; lit `TELEGRAM_BOT_TOKEN` et `TELEGRAM_ALLOWED_USER_ID` via `EnvironmentFile = constants.telegramEnvFile`.
- `nixlab-mail-send` : envoi de mail via l'API Zoho Mail (OAuth refresh token) ; variables `ZOHO_CLIENT_ID`, `ZOHO_CLIENT_SECRET`, `ZOHO_REFRESH_TOKEN`, `ZOHO_DC`, `ZOHO_FROM` via `constants.zohoEnvFile`.
- `nixlab-alert-send` : tente `nixlab-telegram-send`, puis bascule sur `nixlab-mail-send` si Telegram échoue.

Unités :

- `telegram-failure@.service` (template) : cible des directives `OnFailure=` des unités critiques :
  - `openclaw.service`
  - `vaultwarden-backups-lan.service` et `vaultwarden-backups-kdrive.service`
  - `kdrive-sync.service`
- `nixlab-update-reminder.service` / `.timer` : rappel mensuel (`Persistent = true`) invitant à lancer `nix flake update` puis `bash scripts/rebuild.sh`.
- Les deux unités utilisent `EnvironmentFile = [ constants.telegramEnvFile constants.zohoEnvFile ]` et `ExecStart = ${alertSend} "..."`.

## Conventions sauvegardes

- Suivre la structure d'`addins/restic.nix` pour de nouvelles cibles : cibles `lan`/`kdrive`, orchestrateurs verrouillés (`flock`), unités amont neutralisées (`mkForce [ ]`).
- Sudo : uniquement des commandes précises (`security.sudo.extraRules`), comme dans `restic.nix` et `configuration.nix`.
