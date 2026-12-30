# Services et accès réseau

Retour : [../AGENTS.md](../AGENTS.md) · Index : [README.md](README.md)

## Vue d'ensemble des accès

| Service | URL | Restriction |
| --- | --- | --- |
| Vaultwarden | `https://vault.lab.qenta.fr` | Lan ou tailnet (Caddy) |
| Cockpit | `https://cockpit.lab.qenta.fr` | Tailnet uniquement (Caddy : 403 hors tailnet), ou tunnel SSH local vers `127.0.0.1:9090` |
| OpenClaw (Control UI) | `https://claw.lab.qenta.fr` | Tailnet uniquement (Caddy : 403 hors tailnet) |

Les vhosts Caddy sont ajoutés par les addins consommateurs (`vaultwarden.nix`, `cockpit-machines.nix`, `openclaw.nix`), pas par `caddy.nix`.

## `addins/tailscale.nix`

- `services.tailscale.enable = true`, `openFirewall = true`, `useRoutingFeatures = "none"`.
- `authKeyFile` passé en chaîne (chemin hors store, lu au runtime par `tailscaled-autoconnect`).
- Flags (`extraSetFlags`) : `--hostname=<hostname>`, `--ssh`, `--accept-dns=true`.
- Accès SSH sur `tailscale0` autorisé par les règles firewall de `configuration.nix`.

## `addins/caddy.nix`

- `services.caddy.enable = true`, `openFirewall = true`.
- Paquet Caddy + plugin DNS Infomaniak :
  - `plugins = [ "github.com/caddy-dns/infomaniak@v1.0.2" ]`, hash SRI épinglé dans `pkgs.caddy.withPlugins`.
- `environmentFile = constants.caddyEnvFile`.
- `globalConfig` :
  ```caddy
  acme_dns infomaniak {env.INFOMANIAK_API_TOKEN}
  ```
- Ne déclare aucun vhost : les addins ajoutent `services.caddy.virtualHosts.<domaine>.extraConfig`.
- Les vhosts Cockpit et OpenClaw filtrent le tailnet :
  ```caddy
  @notTailnet not remote_ip 100.64.0.0/10 fd7a:115c:a1e0::/48
  respond @notTailnet 403
  ```

## `addins/vaultwarden.nix`

- `domain = constants.vaultDomain`.
- `backupDir = constants.vaultwardenBackupDir` (lu par `restic.nix`).
- Écoute sur `127.0.0.1:<vaultwardenPort>` (`ROCKET_ADDRESS`, `ROCKET_PORT`).
- Configuration Rocket :
  - `SIGNUPS_ALLOWED = true`
  - `IP_HEADER = "X-Forwarded-For"`
  - `TRUSTED_PROXIES = "127.0.0.1"`
- Ajoute le vhost Caddy `constants.vaultDomain` en reverse proxy vers `127.0.0.1:<vaultwardenPort>`.
- Dépend de l'addin `caddy`.

## `addins/win11-rdp.nix`

- Unité `win11-rdp-serve` (oneshot) : `tailscale serve --yes --bg --tcp 3389 tcp://<win11RdpHost>:3389`, forward TCP du nœud vers la VM Windows 11.
- Vérification : `tailscale serve status`. Détails : [cockpit-machines.md](cockpit-machines.md#windows-11).

## `addins/qemu-guest.nix`

- `services.qemuGuest.enable = true`.

## Conventions réseau

- Aucun port applicatif n'est exposé publiquement : Caddy fait reverse proxy sur `127.0.0.1:<port>`.
- Cockpit (9090) n'est pas ouvert sur le firewall (`openFirewall = false`) et n'écoute que sur `127.0.0.1:9090` (`systemd.sockets.cockpit.listenStreams` forcé, plus de bind `*:9090`).
- SSH (22) est limité aux interfaces `ens18` et `tailscale0`.
