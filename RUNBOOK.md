# RUNBOOK d'exploitation NixLab

Ce guide couvre le parcours opérateur, le diagnostic, la santé, le rollback,
les sauvegardes et le PRA. L'architecture et les invariants sont dans
[AGENTS.md](AGENTS.md) ; l'installation initiale est résumée dans
[README.md](README.md).

Sauf mention contraire, les commandes s'exécutent **sur l'hôte** `homelab-01`
(`ssh nixlab` ou `ssh -i <clé> admin@<HOST>`). Si la session n'a pas encore le
groupe `incus-admin`, préfixer les commandes `incus` par `sudo`. Avant toute
commande Nix manuelle : `. ./scripts/lab.env` (évaluation `--impure`).

Les constantes viennent de l'output `flake.nixlab` (`scripts/facts.nix`,
affectations shell simples non surchargeables par l'environnement).
`NIXLAB_SSH_HOST` doit être une **IPv4 valide** (`nixlab.network.hostLanIp`,
assertion à l'évaluation) ; Caddy lie cette adresse sans condition (`bind`,
redirection HTTP→HTTPS et site IP `tls internal`).

## 1. Repères

| Élément | Emplacement |
| --- | --- |
| Secrets et configuration hôte | `/etc/nixlab/` (`caddy.env`, `backup.conf`, `age-recipient.pub`, `tailscale.authkey`, `telegram.env`, `opencode-go.key`), sources dans `~/.config/nixlab/` |
| `ADMIN_TOKEN` Vaultwarden | généré sur l'hôte dans `~/.config/nixlab/vaultwarden.env` (0600) puis copié dans `vault-01:/etc/nixlab/vaultwarden.env` |
| Volume Vaultwarden | `nixlab-vaultwarden` (pool `nixlab-btrfs`), monté sur `/var/lib/vaultwarden` dans `vault-01` |
| États non secrets | `/var/lib/nixlab/backup-state.env`, `/var/lib/nixlab/health-state.env`, verrou `/var/lib/nixlab/health.lock` |
| Journal d'événements | `/var/lib/nixlab-events/{inbox,archive,dead-letter}` (dossiers 2775, faits 0644, monté ro dans `assistant-01`) |
| Assistant IA | `assistant-01` : `nixlab-assistant.service`, état `/var/lib/nixlab-assistant/{state,workspace,dsh,dsh-home}`, archive lue en ro |
| Unités de santé | `nixlab-health.service` + `.timer`, `nixlab-health-deep.service` + `.timer`, `nixlab-schedule-watchdog.service` + `.timer` |
| Unités de sauvegarde | `nixlab-vault-snapshot.service` + `.timer`, `nixlab-vault-export.service` + `.timer` |
| Journal d'événements | `nixlab-event-relay.service`, `nixlab-event-trap@.service` ; commandes `nixlab-event`, `nixlab-vault-backup`, `nixlab-health`, `nixlab-schedule-watchdog` |

## 2. Parcours opérateur

### 2.1 Installation et reprise

1. Renseigner `.ssh/connections.conf` (modèle `connections.conf.example`) et
   les secrets requis sur le poste : `secrets/caddy.env`,
   `secrets/opencode-go.key` et `secrets/telegram.env`. `backup.conf` et
   `tailscale.authkey` sont optionnels ; pour le PRA, prévoir aussi
   `secrets/backup.conf` ou savoir restaurer un fichier d'archive + son
   `.sha256`.
2. Vérifier le plan sans effet de bord ni lecture des secrets :
   `.\scripts\setup.ps1 -WhatIf` (PowerShell 7, poste Windows).
3. Exécuter `.\scripts\setup.ps1` : il exige et valide `secrets/caddy.env`,
   `secrets/telegram.env` et `secrets/opencode-go.key` **avant** toute mutation
   distante, transfère `opencode-go.key` vers `~/.config/nixlab/` avec les
   autres fichiers (optionnels : `backup.conf`, `tailscale.authkey`), normalise
   tout en LF, initialise SSH, puis lance `bootstrap-host.sh` et
   `deploy.sh all`.
4. `deploy.sh all` enchaîne `host` → `image` → `instances` → `secrets` →
   `configs` → `verify` ; le préflight des secrets requis par l'assistant a
   lieu avant toute mutation. `verify` prend le verrou `health.lock` (30 s max),
   attend que `nixlab-assistant.service` soit prêt dans `assistant-01` (actif
   et marqueur `/var/lib/nixlab-assistant/state/ready` au PID courant, écrit
   après l'installation DSH ; jusqu'à 420 s au premier `npm install`), contrôle l'archive `${EVENTS_DIR}/archive`
   lisible et le device `events` en `readonly=true`, puis exécute les sondes
   partagées (`EVENTS_DIR` = `nixlab.events.dir`, défaut
   `/var/lib/nixlab-events`). Une étape inconnue échoue avec un code non nul ;
   `deploy.sh help` renvoie 0.
5. **Inscriptions Vaultwarden** : `SIGNUPS_ALLOWED = false` par défaut. Créer
   les comptes par invitation dans l'interface d'administration ou, pour le
   bootstrap initial :
   - passer temporairement `SIGNUPS_ALLOWED = true` dans
     `containers/vaultwarden/configuration.nix` (commit dédié ou modification
     locale sur l'hôte), puis `./scripts/deploy.sh configs` ;
   - créer les comptes sur `https://vault.nixlab.qenta.fr` ;
   - remettre `SIGNUPS_ALLOWED = false`, redéployer `./scripts/deploy.sh configs`
     et vérifier que l'inscription est refusée.
6. Escrower hors hôte la clé privée SSH de l'opérateur (ou la clé `age` dédiée)
   et l'`ADMIN_TOKEN` Vaultwarden. La clé privée n'est jamais stockée en
   permanence sur l'hôte.

### 2.2 Cycle courant et ciblage des changements

Le dépôt se met à jour depuis le poste de dev (jamais de push depuis l'hôte) :
`GIT_EDITOR=true git pull --no-rebase`. Toujours cibler l'étape la plus étroite :

| Changement | Étape(s) |
| --- | --- |
| Configuration applicative `vault-01` ou `assistant-01` (`containers/*`, `scripts/assistant.sh`) | `./scripts/deploy.sh configs` (chaque déploiement crée une génération de secours ; l'assistant est redémarré pour relire ses modèles) |
| Hôte (`hosts/homelab-01/*`, paquets `nixlab-health`, `nixlab-vault-backup`, `nixlab-event*`, `nixlab-schedule-watchdog`) | `./scripts/deploy.sh host` |
| `modules/container-base.nix` (image `nixlab-base` **et** `vault-01`) | `./scripts/deploy.sh image` (ou `all`) puis `./scripts/deploy.sh configs` |
| `modules/common.nix` | `host` puis `configs` (et `image` si `container-base.nix` change) |
| `scripts/deploy.sh`, `scripts/cleanup.sh` | relancer directement le script depuis le dépôt (pas de rebuild) |
| Secrets (`~/.config/nixlab/*` sur l'hôte) | `deploy.sh host` pour les installer sur l'hôte, puis `deploy.sh secrets` pour les distribuer aux conteneurs |

Ne pas utiliser `deploy.sh all` pour un changement courant. Chaque `configs`
enregistre une génération `vault-01` et `assistant-01` ; `cleanup.sh` garde
toujours la génération courante et la précédente.

### 2.3 Tailscale (optionnel)

- Ajouter la clé `tskey-auth-…` dans `~/.config/nixlab/tailscale.authkey`
  (0600) puis `./scripts/deploy.sh tailscale` (ou `deploy.sh host` au setup).
  `deploy.sh tailscale` installe `/etc/nixlab/tailscale.authkey` (0600), démarre
  `tailscaled`, `tailscaled-autoconnect.service` et `tailscaled-set.service`,
  attend `BackendState=Running` et applique `--hostname=nixlab --ssh`.
- **Prérequis de sécurité** : `--ssh` est conservé. La politique ACL du tailnet
  doit restreindre le flux `ssh` à `users: ["admin"]`, par exemple :

  ```json
  "ssh": [
    {
      "action": "check",
      "src": ["<ton-compte-tailnet>"],
      "dst": ["autogroup:self"],
      "users": ["admin"]
    }
  ]
  ```

  Sans règle adaptée, Tailscale SSH est refusé ; la politique par défaut
  autorise en check mode `root` et non-root pour ses propres appareils. Ne
  jamais retirer `--ssh` pour contourner un refus ACL.
- L'IPv4 souhaitée `100.64.2.254` n'est pas imposable par l'hôte : la modifier
  dans la console Tailscale (IP pool, beta). `deploy.sh` et `verify` avertissent
  seulement si elle diffère.
- Rotation/perte d'état : `sudo tailscale logout`, remplacer la clé puis
  `./scripts/deploy.sh tailscale`. Pour désactiver Tailscale : `sudo tailscale
  logout`, supprimer `/etc/nixlab/tailscale.authkey` et
  `~/.config/nixlab/tailscale.authkey` ; le démon reste installé, non connecté.

### 2.4 Permissions de l'archive d'événements (mise à niveau)

Le relais tourne avec `UMask=0002` ; il crée les nouveaux dossiers
`archive/AAAA/MM` en `2775` (setgid `nixlab-events`, chmod explicite) et les
faits publiés en `0644` pour rester lisibles par l'UID décalé de
`assistant-01`. Les anciens dossiers `2770` d'une installation antérieure
doivent être migrés : réparer l'existant avec `./scripts/deploy.sh instances`
(idempotent), ou directement :

```bash
sudo find /var/lib/nixlab-events -type d -exec chmod 2775 {} +
sudo find /var/lib/nixlab-events -type f -exec chmod 0644 {} +
incus exec assistant-01 -- test -r /var/lib/nixlab-events/archive
```

Le dernier contrôle doit réussir ; `deploy.sh verify` vérifie que
`${EVENTS_DIR}/archive` est lisible et que le montage `events` est en
`readonly=true` (remplacer le chemin par défaut ci-dessus si `nixlab.events.dir`
est personnalisé).

## 3. Diagnostic : symptôme → commande → attendu

| Symptôme | Commandes | Attendu |
| --- | --- | --- |
| `verify` ou `nixlab-health` échoue | `sudo nixlab-health` ; `journalctl -u nixlab-health -u nixlab-health-deep -u nixlab-schedule-watchdog -n 120 --no-pager` ; `./scripts/deploy.sh verify` | La sortie nomme la sonde en cause ; code 1 = bloquant, code 2 = avertissement. Corriger la cause puis relancer. |
| Vaultwarden renvoie `502`/timeout | `systemctl status caddy` ; `incus exec vault-01 -- systemctl status vaultwarden` ; `incus exec vault-01 -- journalctl -u vaultwarden -n 80 --no-pager` ; `curl -fsS http://10.20.10.20:8222/alive` ; `curl -fsS https://vault.nixlab.qenta.fr/alive` | `vaultwarden` et `caddy` actifs, `/alive` répond `200` en local et via Caddy. Un `502` sur Incus après régénération de `server.crt` se corrige par `sudo systemctl reload caddy`. |
| UI Incus `403` ou `502` | `sudo ss -ltnp \| grep ':8443'` ; `curl -fsS https://incus.nixlab.qenta.fr:8443/` (sans `-k`) ; depuis `vault-01` : `incus exec vault-01 -- curl -ksS --resolve incus.nixlab.qenta.fr:8443:<HOST_LAN_IP> -o /dev/null -w '%{http_code}\n' https://incus.nixlab.qenta.fr:8443/` | `incusd` n'écoute que sur `127.0.0.1:8443` ; Caddy écoute `HOST_LAN_IP:8443`. UI `200` depuis LAN/Tailscale ; `403` depuis le bridge (`@bridge` avant `@admin`). |
| TLS public invalide ou proche expiration | `curl -fsS --max-time 10 https://vault.nixlab.qenta.fr/alive` ; `curl -fsS --max-time 10 https://incus.nixlab.qenta.fr:8443/` (sans `-k`) ; `journalctl -u caddy -n 80 --no-pager` ; `sudo nixlab-health` | Chaîne et date valides sans `-k` ; expiration < `tlsWarnDays` (14 j) donne un avertissement (code 2). Vérifier le jeton Infomaniak dans `/etc/nixlab/caddy.env` et les logs ACME DNS-01. |
| Refus SSH depuis le tailnet | `sudo tailscale status` ; `sudo tailscale status --json --peers=false \| jq -r .BackendState` ; `systemctl cat tailscaled-set.service \| grep -- --ssh` ; `ssh admin@nixlab` | `BackendState=Running` ; `--ssh` présent. Vérifier l'ACL `ssh` (`users: ["admin"]`) et les grants du port 22 dans la console Tailscale. |
| Alertes Telegram absentes ou retardées | `systemctl status nixlab-event-relay` ; `incus exec assistant-01 -- systemctl status nixlab-assistant` ; `incus exec assistant-01 -- journalctl -u nixlab-assistant -n 120 --no-pager` ; `sudo ls -la /var/lib/nixlab-events/{inbox,archive,dead-letter}` | Relais et assistant actifs ; faits bruts dans `inbox/`, validés dans `archive/AAAA/MM/`. Seuls les kinds d'avertissement/erreur (`*.failed`, `*.warning`, `*.warn`, `*.error`, `*.critical`, `*.alerte`) sont notifiés ; les `*.ok` restent silencieux ; backoff 1/5/15 min puis 1 h, sans abandon (§4.2). |
| `verify` échoue sur l'assistant ou son archive | `incus exec assistant-01 -- systemctl status nixlab-assistant` ; `incus exec assistant-01 -- cat /var/lib/nixlab-assistant/state/ready` ; `incus exec assistant-01 -- journalctl -u nixlab-assistant -n 120 --no-pager` ; `incus config device get assistant-01 events readonly` | `verify` attend que `nixlab-assistant.service` soit actif et que `state/ready` porte le PID courant (jusqu'à 420 s au premier `npm install`) avant les sondes ; il exige aussi `${EVENTS_DIR}/archive` lisible et `readonly=true`. Relancer après démarrage ou correction des permissions (§2.4). |
| Sauvegarde en échec/fraîcheur dépassée | `systemctl status nixlab-vault-snapshot nixlab-vault-export` ; `journalctl -u nixlab-vault-snapshot -u nixlab-vault-export -n 120 --no-pager` ; `sudo nixlab-vault-backup list` ; `sudo nixlab-vault-backup check-remote` ; `cat /var/lib/nixlab/backup-state.env` | Minuteries actives ; snapshot ≤ 2 h ; archive ≤ 26 h par cible. Un snapshot trop vieux fait refuser l'export (garde de fraîcheur) ; voir §6. |
| Disque proche de la saturation | `df -h / /var/lib/incus/storage-pools/nixlab-btrfs` ; `./scripts/cleanup.sh -n` ; puis `./scripts/cleanup.sh` | Occupation sous `diskWarnPercent` (80 %) ; ≥ 90 % = bloquant. Le nettoyage garde courant + précédent et libère générations/caches/images temporaires. |
| Archive illisible dans l'assistant | `incus exec assistant-01 -- test -r /var/lib/nixlab-events/archive` ; `sudo find /var/lib/nixlab-events -type d -exec chmod 2775 {} +` ; `sudo find /var/lib/nixlab-events -type f -exec chmod 0644 {} +` | Commande `test` sans sortie et code 0 ; `verify` confirme le montage `events` en lecture seule. Voir §2.4. |
| Faits invalides ou relais bloqué | `sudo ls -la /var/lib/nixlab-events/dead-letter/` ; `sudo jq . /var/lib/nixlab-events/dead-letter/<fichier>` ; `journalctl -u nixlab-event-relay -n 100 --no-pager` | JSON invalide isolé dans `dead-letter/` sans bloquer la file ; faits valides archivés. Corriger le producteur ou retirer le fait invalide après analyse. |
| Contrôle de santé ignoré | `journalctl -u nixlab-health -n 40 --no-pager` ; `sudo nixlab-health` | Si un autre contrôle détient `/var/lib/nixlab/health.lock`, le léger est ignoré avec code 0 ; le `--deep` attend 60 s (`NIXLAB_HEALTH_DEEP_LOCK_WAIT`) puis échoue s'il reste tenu ; `verify` attend 30 s (`NIXLAB_HEALTH_VERIFY_LOCK_WAIT`) puis échoue. Relancer après la fin du contrôle en cours. |

## 4. Santé et alertes

### 4.1 Contrôles et codes de retour

| Unité / minuterie | Rôle et cadence par défaut |
| --- | --- |
| `nixlab-health.timer` → `nixlab-health.service` | Léger toutes les 15 min (`*:3/15` : :03/:18/:33/:48, hors fenêtre froide du snapshot de :00, sans rattrapage) ; services (dont `assistant-01`/`nixlab-assistant.service` et le relais), exposition Incus (loopback + `403` bridge), Vaultwarden local/public et `/alive`, UI Incus via Caddy, TLS public + expiration, `301` + destination, négatif `8222`, capacité `/` et pool, tâches planifiées, watchdog, sauvegardes. |
| `nixlab-health-deep.timer` → `nixlab-health-deep.service` | Approfondi hebdomadaire (`Sun *-*-* 03:37:00`, `Persistent=true`) : léger + `drill` SQLite du dernier snapshot + `check-remote` (présence/format de l'archive et du `.sha256`). |
| `nixlab-schedule-watchdog.timer` → `nixlab-schedule-watchdog.service` | Toutes les 5 min (`*:2/5`) : vérifie que `nixlab-health`, `nixlab-health-deep`, `nixlab-vault-snapshot` et `nixlab-vault-export` sont actives et assez récentes. Échec → `unit.failed` ; succès → `watchdog.ok`. |

- **Codes de `nixlab-health`** : `0` OK ; `1` échec bloquant (`die`) ; `2`
  avertissement (seuil disque d'avertissement, certificat proche expiration).
  Systemd marque le service en échec pour 1 comme pour 2 ; le journal donne la
  sonde. `deploy.sh verify` est bloquant sur les échecs mais pas sur les
  avertissements.
- **Pas de cascade** : les échecs des sauvegardes et du `--deep` ne sont plus
  testés par `is-failed` dans le contrôle léger. Ils restent couverts par
  `OnFailure=`, la fraîcheur des sauvegardes, `LAST_DEEP_OK_EPOCH` (enregistré
  après un `--deep` terminé en code 0 **ou** 2) et le watchdog. Un deep en
  `exit-code 2` n'est donc pas un échec bloquant pour le léger. Après correction
  d'un avertissement, `sudo systemctl reset-failed nixlab-health-deep.service`
  efface l'état `failed` résiduel.
- **Verrou** : `/var/lib/nixlab/health.lock` sérialise léger, approfondi,
  manuel et `verify`. Le léger est ignoré avec code 0 si le verrou est tenu ;
  le `--deep` attend `NIXLAB_HEALTH_DEEP_LOCK_WAIT` (60 s par défaut) puis
  échoue s'il reste tenu ;
  `verify` attend `NIXLAB_HEALTH_VERIFY_LOCK_WAIT`
  (30 s par défaut) puis échoue avec un message explicite.
- **Assistant dans `verify`** : après le verrou et avant les sondes partagées,
  `verify` attend que `nixlab-assistant.service` soit prêt dans `assistant-01`
  (actif + `state/ready` au PID courant ; jusqu'à 420 s, le temps du premier `npm install`), puis contrôle que
  `${EVENTS_DIR}/archive` est lisible dans le conteneur et que le device
  `events` est en `readonly=true`.
- **Grâce des sauvegardes** : une absence jamais observée
  (`MISSING_SNAPSHOT_SINCE`, `MISSING_EXPORT_<CIBLE>_SINCE`,
  `MISSING_TARGETS_SINCE`) est mémorisée dans
  `/var/lib/nixlab/health-state.env`. Elle reste informative pendant
  `maxSnapshotAgeSeconds` (7200 s) ou `maxArchiveAgeSeconds` (93600 s), puis
  devient bloquante. Le même mécanisme vaut pour `MISSING_DEEP_OK_SINCE`. Un
  succès efface le marqueur correspondant ; ne supprimer un marqueur que pour
  réarmer volontairement la grâce.
- **Limite connue** : si l'hôte ou les deux boucles santé/watchdog sont arrêtés
  simultanément, aucune alerte locale n'est possible ; aucune sonde externe
  n'est déployée. Le site IP par CA interne Caddy n'est pas contrôlé par
  `verify`.

### 4.2 Chaîne d'événements et notifications

1. Les hooks `OnFailure=` de `hosts/homelab-01/events.nix` couvrent les
   services `nixlab-health`, `nixlab-health-deep`, `nixlab-vault-snapshot`,
   `nixlab-vault-export` et `nixlab-schedule-watchdog`, ainsi que leurs cinq
   minuteries : chacun déclenche `nixlab-event-trap@%n.service`, qui publie un
   fait `unit.failed` immuable dans `inbox/`. Les succès de santé/watchdog
   publient `health.ok`, `deep.ok` ou `watchdog.ok` ; `nixlab-event publish
   <kind> <source> [cause]` publie un fait explicite.
2. `nixlab-event-relay.service` est un **archiveur** sans réseau ni secret : il
   scanne `inbox/` toutes les 2 s, valide les faits et les range dans
   `archive/AAAA/MM/` (rétention 30 j, dossiers `2775` sous `UMask=0002` et
   chmod explicite) ou `dead-letter/` si invalides. Il ne notifie jamais.
3. `assistant-01` (`nixlab-assistant.service`) lit l'archive en lecture seule
   et est **l'unique notificateur Telegram**. Par défaut, seuls les
   avertissements/erreurs (`*.failed`, `*.warning`, `*.warn`, `*.error`,
   `*.critical`, `*.alerte`) déclenchent un prompt DSH et un message ; les
   `*.ok` restent silencieux et servent de contexte. Chaque message
   utilisateur Telegram est traité en priorité avant les événements.
4. **Cooldown et reprise** : le cooldown (6 h par défaut,
   `nixlab.notify.cooldownSeconds`) est indexé par source **et** gravité/statut
   pour qu'un code 2 ne masque pas un code 1 de la même source. En cas d'échec
   d'envoi (réseau, 5xx, 429), l'événement n'est jamais abandonné : backoff
   simple (1 min, 5 min, 15 min puis 1 h), curseur conservé sur le premier fait
   en échec et aucun nouvel essai avant l'échéance. Le cooldown n'est enregistré
   qu'après un envoi réussi.
5. **Secrets** : le service capture les valeurs dans des variables non
   exportées et retire les variables d'environnement sensibles avant `npm` et
   les appels DSH ; seule `OPENCODE_GO_API_KEY` est transmise au processus DSH
   enfant, jamais le jeton Telegram. La configuration `curl` passe par un
   descripteur/process substitution, sans fichier temporaire lisible pendant
   que DSH tourne. Beam Contributor étant un modèle externe, ne jamais
   transmettre de secret dans un message ou un événement.

Commandes utiles :

```bash
sudo nixlab-health
sudo nixlab-health --deep
systemctl list-timers 'nixlab-*' --all
journalctl -u nixlab-health -u nixlab-health-deep -u nixlab-schedule-watchdog -n 120 --no-pager
journalctl -u nixlab-event-relay -u 'nixlab-event-trap@*' -n 120 --no-pager
sudo ls -la /var/lib/nixlab-events/{inbox,archive,dead-letter}
sudo nixlab-event publish test.ok nixlab-event.service
```

## 5. Rollback

**Aucun rollback automatique** : `deploy.sh` n'annule rien et une restauration
est une action opérateur explicite. `cleanup.sh` conserve toujours la génération
courante et la précédente pour l'hôte, `vault-01` et `assistant-01` ; ne pas
lancer `cleanup.sh` avant un rollback si la génération de secours compte.

### 5.1 Hôte

```bash
sudo nixos-rebuild switch --rollback     # génération précédente (entrée GRUB conservée)
./scripts/deploy.sh verify
```

En cas d'échec de boot, choisir la génération précédente dans GRUB (ou
reconstruire depuis le dépôt). Le rollback n'efface ni le volume, ni les
sauvegardes, ni les secrets.

### 5.2 Conteneurs `vault-01` et `assistant-01`

Chaque `deploy.sh configs` crée une génération dans le profil
`/nix/var/nix/profiles/system` du conteneur. Pour revenir à la précédente :

```bash
sudo incus exec vault-01 -- bash -lc \
  'nix-env --profile /nix/var/nix/profiles/system --rollback && /nix/var/nix/profiles/system/bin/switch-to-configuration switch'
# idem pour assistant-01, puis vérifier le service :
incus exec assistant-01 -- systemctl status nixlab-assistant
./scripts/deploy.sh verify
```

Un rollback de configuration ne restaure pas les données Vaultwarden : pour
cela, utiliser une restauration de snapshot ou d'archive (§6). En cas d'état
incohérent, supprimer l'élément concerné sur l'hôte (volume, instance, image ou
fichier d'état) puis reconstruire avec l'étape `deploy.sh` adaptée.

## 6. Sauvegardes et PRA

### 6.1 Snapshot froid local

- `nixlab-vault-snapshot.timer` horaire (TimeoutStartSec 5 min) exécute
  `nixlab-vault-backup snapshot` : arrêt de `vaultwarden` dans `vault-01`,
  `sync`, snapshot Btrfs COW `nixlab-hourly-<AAAAMMJJTHHMMSSZ>` du volume,
  redémarrage systématique du service par trap (y compris sur SIGTERM/timeout),
  vérification d'activité. Fenêtre froide attendue : quelques secondes.
- Rétention : `localKeep` = 168 snapshots / 7 jours maximum. Seuls les snapshots
  préfixés et horodatés (`nixlab-hourly-AAAAMMJJTHHMMSSZ`) sont candidats à la
  purge et à la sélection du dernier snapshot ; un snapshot manuel sans ce
  format n'occupe pas de slot et n'est pas choisi par l'export.

```bash
sudo nixlab-vault-backup list
sudo nixlab-vault-backup snapshot
sudo nixlab-vault-backup drill [snapshot]     # non destructif, PRAGMA integrity_check
sudo nixlab-vault-backup restore <snapshot>   # DESTRUCTIF : arrête vault-01, restaure, redémarre, vérifie HTTP
```

`restore` arrête `vault-01` (volume non utilisé), restaure le snapshot,
redémarre l'instance et vérifie `vaultwarden`/HTTP ; en cas d'échec, l'instance
reste arrêtée pour diagnostic, sans redémarrage automatique.

### 6.2 Export full quotidien hors site

- `nixlab-vault-export.timer` quotidien à 02:15 (heure locale, configurable
  `nixlab.backup.dailySchedule` ; `after`/`wants` sur
  `nixlab-vault-snapshot.service` pour passer après le snapshot au boot,
  TimeoutStartSec 45 min). Le script refuse un snapshot plus vieux que
  `maxSnapshotAgeSeconds` (2 h), exporte le volume, compresse avec `zstd`,
  chiffre avec `age` vers `/etc/nixlab/age-recipient.pub` (clé publique SSH de
  l'opérateur ou `age1…`) et envoie vers chaque cible active de
  `/etc/nixlab/backup.conf` (INI : blocs `[nom]` non commentés = rclone +
  `path` + `day` facultatif, 1 par défaut).
- Cibles classiques : archive datée
  `nixlab-vaultwarden-full-<AAAAMMJJ>.tar.zst.age` + `.sha256`, envoi `.part`
  puis renommage, purge des archives datées au-delà de `day`.
- Cibles kDrive Infomaniak (`type = kdrive` ou URL WebDAV
  `*.connect.kdrive.infomaniak.com`) : fichier stable
  `nixlab-vaultwarden-full-latest.tar.zst.age` réécrit par `copyto` direct,
  versionné par le serveur, jamais purgé par le script, `day` ignoré. Le
  `.sha256` stable est retiré avant l'envoi de la nouvelle archive puis renvoyé
  après : si ce nouvel envoi échoue, `check-remote` et `restore-archive`
  échouent au lieu de valider la nouvelle archive avec l'ancienne somme.
- Derniers succès non secrets : `/var/lib/nixlab/backup-state.env`.
  `check-remote` vérifie la présence et le format de la dernière archive
  enregistrée et de son `.sha256` sur chaque cible, **sans télécharger**
  l'archive : il ne prouve ni le contenu distant ni la restaurabilité.

```bash
sudo nixlab-vault-backup export-daily
sudo nixlab-vault-backup check-remote
systemctl list-timers 'nixlab-vault-*'
journalctl -u nixlab-vault-snapshot -u nixlab-vault-export -n 120 --no-pager
```

### 6.3 Restauration hors site

`restore-archive` télécharge (ou lit un fichier local accompagné de son
`.sha256`), vérifie SHA-256, déchiffre `age`, décompresse `zstd`, extrait et
contrôle l'intégrité SQLite. La clé privée est fournie en argument ou via
`NIXLAB_AGE_IDENTITY_FILE` ; elle n'est jamais stockée en permanence sur
l'hôte.

```bash
# Drill/restauration : cible de backup.conf ou fichier .tar.zst.age
sudo nixlab-vault-backup restore-archive <cible|fichier.tar.zst.age> <clé-privée-SSH|age> /var/tmp/nixlab-restore
# produit /var/tmp/nixlab-restore/volume.tar (0600) prêt pour la séquence §6.4
```

Pour restaurer une **version antérieure kDrive** : dans la console kDrive,
remettre en version courante l'archive et son `.sha256` **issus du même
export** (sans les dissocier), puis `restore-archive <cible> <clé> <dossier>`.
Un `drill` hors site avec la clé privée est le seul contrôle complet ;
`check-remote` et le `--deep` hebdomadaire ne remplacent pas ce drill.

### 6.4 PRA — perte de l'hôte

**Prérequis d'escrow** : repo et secrets sources (Caddy, OpenCode Go, Telegram,
`backup.conf`), clé privée SSH de l'opérateur (ou clé `age` dédiée), et
`ADMIN_TOKEN` Vaultwarden dans le gestionnaire de mots de passe. Une seule clé
privée contrôle l'accès SSH et le déchiffrement des archives ; sans ces
éléments, le PRA est impossible. RPO indicatif ≤ 1 h (snapshot horaire), RTO
local quelques minutes, RTO perte d'hôte à mesurer (~1–2 h cible) lors d'un
drill.

1. **Reconstruire l'hôte** : installer NixOS, cloner le dépôt, renseigner
   `.ssh/connections.conf` et les secrets, puis `.\scripts\setup.ps1` (ou
   `bootstrap-host.sh` + `./scripts/deploy.sh all`). `deploy.sh all` crée un
   volume `nixlab-vaultwarden` **vide** et une instance `vault-01` avec sa
   configuration ; `verify` attend l'assistant prêt (marqueur `state/ready`, jusqu'à 420 s au premier
   démarrage) puis peut passer dans la grâce initiale des sauvegardes.
2. **Récupérer l'archive hors site** :

   ```bash
   sudo nixlab-vault-backup restore-archive <cible|fichier.tar.zst.age> <clé-privée-SSH|age> /var/tmp/nixlab-restore
   ```

   Attendu : `SHA-256` valide, déchiffrement/décompression OK, SQLite intègre,
   `volume.tar` écrit en 0600 dans `/var/tmp/nixlab-restore`.
3. **Réinjecter le volume** (séquence exacte ; adapter `POOL`/`VOLUME_NAME` si
   les constantes du flake ont changé ; depuis le dossier contenant
   `volume.tar`) :

   ```bash
   POOL="nixlab-btrfs"
   VOLUME_NAME="nixlab-vaultwarden"
   cd /var/tmp/nixlab-restore
   incus stop vault-01
   incus config device remove vault-01 data
   incus storage volume delete "$POOL" "$VOLUME_NAME"
   incus storage volume import "$POOL" volume.tar "$VOLUME_NAME"
   incus config device add vault-01 data disk pool="$POOL" source="$VOLUME_NAME" path="/var/lib/vaultwarden"
   incus start vault-01
   ```

   Attendu : conteneur `Stopped`, device `data` retiré, volume vide supprimé,
   import du volume, device `data` rattaché sur `/var/lib/vaultwarden`,
   conteneur `Running`. Ne pas sauter l'étape « retirer le device » avant de
   supprimer le volume.
4. **Vérifier les données** :

   ```bash
   incus exec vault-01 -- systemctl is-active vaultwarden
   curl -fsS --max-time 10 http://10.20.10.20:8222/alive
   ```

   Attendu : `active` et HTTP 200 ; l'interface publique
   `https://vault.nixlab.qenta.fr` répond sans `-k`.
5. **Remettre l'`ADMIN_TOKEN` escrowé** : placer sa valeur dans
   `~/.config/nixlab/vaultwarden.env` sur l'hôte (0600), puis :

   ```bash
   ./scripts/deploy.sh secrets     # pousse le secret dans vault-01 et redémarre
   ./scripts/deploy.sh verify
   ```

   Attendu : `verify` OK (les sauvegardes encore jamais observées restent dans
   leur grâce initiale) et l'administration Vaultwarden fonctionne avec le
   jeton escrowé.
6. **Réarmer les sauvegardes** : `sudo nixlab-vault-backup snapshot` puis
   `sudo nixlab-vault-backup drill` ; vérifier les minuteries
   (`systemctl list-timers 'nixlab-vault-*'`) et lancer
   `sudo nixlab-vault-backup export-daily` (ou attendre 02:15) puis
   `sudo nixlab-vault-backup check-remote`. `nixlab-health --deep` ne peut
   conclure qu'après le premier snapshot et le premier export enregistrés.
7. **Nettoyer** : supprimer `/var/tmp/nixlab-restore/volume.tar`, tout fichier
   de clé privée temporaire et le dossier de staging après validation.

En cas d'échec de l'import ou du démarrage : laisser `vault-01` arrêtée ou
contenue, conserver `volume.tar` et les journaux (`journalctl -u incusd`,
`incus exec vault-01 -- journalctl -u vaultwarden`), puis reprendre à l'étape
2 ; aucune restauration automatique n'est tentée.
