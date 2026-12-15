# NixLab

NixOS homelab: headless host running Incus system containers; Caddy on the
host reverse-proxies to Vaultwarden in `vault-01`. Flakes are source of truth;
scripts only wire steps.

## Validate

No test suite. Validation = `nix flake check` + building each toplevel. Nix
is unavailable on this Windows dev machine, so run on the host or in CI.

```bash
nix flake check
nix build .#nixosConfigurations.homelab-01.config.system.build.toplevel
nix build .#nixosConfigurations.nixlab-base.config.system.build.tarball
nix build .#nixosConfigurations.vault-01.config.system.build.toplevel
nix eval --raw --impure --file scripts/facts.nix  # dérive shell des constantes
bash -n scripts/*.sh                              # syntaxe des scripts (développeur)
```

Done when: `nix flake check` passes and the relevant toplevel builds.

Local-only check available on Windows: `bash -n scripts/*.sh` (syntax). Do not
attempt to run `nix` locally — it is not installed; run Nix commands on the
host or in CI.

## Deploy (respect this process)

Deployment is SSH-based and stepwise. Scripts run on the host after `git pull`;
each step is idempotent. Always follow this order; do not skip steps or run
them out of sequence.

```bash
./scripts/bootstrap-host.sh   # one-time: nix features, SSH/age keys
./scripts/build-image.sh      # build + import nixlab-nixos image
./scripts/deploy.sh host      # nixos-rebuild switch homelab-01
./scripts/deploy.sh instances # create vault-01 + persistent volume
./scripts/deploy.sh configs   # push vault-01 toplevel into instance
./scripts/deploy.sh secrets   # generate/distribute vaultwarden.env
./scripts/deploy.sh verify     # end-to-end checks (positive + negative)
./scripts/deploy.sh all       # host + image + instances + secrets + configs + verify
```

Rules:
- `deploy.sh` takes **one step** at a time (or `all`). Never invent new steps.
- Connect to the host as `admin` (default `admin`/`admin`, port 22), then
  `git pull` before running scripts.
- Scripts source `lab.env` then `lib.sh` via `BASH_SOURCE`-relative paths, so
  they run from any cwd. Keep new scripts consistent with this.
- `lab.env` derives shared vars (network, instance names, ports, public URL)
  from the flake via `scripts/facts.nix` (single `nix eval`). Override via env
  if needed; do not hardcode constants in scripts.
- Shared helpers (log/die/require_cmd/wait_instance/age_pub) live
  in `scripts/lib.sh`.
- `deploy.sh verify` runs positive + negative end-to-end checks; treat a
  failing verify as a blocker, not a warning.

## Architecture

- `flake.nix`: three configs — `homelab-01` (host: Caddy, Incus, firewall,
  SSH), `nixlab-base` (container template image), `vault-01` (Vaultwarden,
  applied via `nix copy` + `switch-to-configuration`).
- `modules/common.nix`: `nixlab.*` option namespace centralizing names, IPs,
  ports, base domain (`baseDomain`), service ports and Incus UI port
  (`incusUiPort`), image/volume names. Both host and container configs read
  from it; never duplicate these values (see `GLOSSARY.md`, « Constantes du lab »).
- `modules/container-base.nix`: shared container socle (admin user + SSH key,
  passwordless sudo, Nix flakes, base packages). Flake-injected
  into every container config (not imported by container files — `pkgs` is
  out of scope there).
- Flake also injects `lxc-container.nix` (containers) and
  `vaultwardenModule` (vault-01). No Incus guest-agent module in containers:
  the nixpkgs agent loader expects 9p/cdrom drives (VM only) → structural
  failure in LXC containers (`degraded`); incusd covers `exec`, IPs and
  clean shutdown from the host.
- Networking: LAN via NetworkManager (`ens18`, DHCP); Incus bridge
  `incusbr0` = `10.20.10.1/24` with NAT, preseeded in
  `hosts/homelab-01/incus.nix`. `vault-01` static IP `10.20.10.20` in
  `containers/vaultwarden/configuration.nix`.
- Caddy on host serves Vaultwarden at `https://vault.lab.qenta.fr:443` and
  Incus at `https://incus.lab.qenta.fr:8443`; these names are derived from
  `nixlab.baseDomain` (`lab.qenta.fr`), without a scheme. The root domain has
  no service listener. Vaultwarden's port 8222
  stays internal to the instance.
- Persistent data: Incus volume `nixlab-vaultwarden` mounted at
  `/var/lib/vaultwarden` in `vault-01`.
- Secrets: SOPS + age; public key in `.sops.yaml`. `deploy.sh secrets`
  writes `/etc/nixlab/vaultwarden.env` (mode 0600) inside the instance.
  `secrets/*.age` is gitignored.

## Secrets layout

- Root `.sops.yaml` = SOPS configuration (age public key). Not a secret.
- `secrets/` = encrypted `.age` artifacts + the non-tracked `caddy.env`
  (Infomaniak token for Let's Encrypt DNS-01). `secrets/*.age` and
  `secrets/caddy.env` are gitignored; never commit them.
- `secrets/caddy.env.example` is the tracked template.
- Secrets are never in Git or the Nix store; they are distributed at runtime
  by `deploy.sh secrets` into `/etc/nixlab/vaultwarden.env` (mode 0600).

## TLS modes

Two distinct certificate modes — do not confuse them:
- LAN / internal: self-signed via Caddy `tls internal` (default for the LAN IP).
- Public service subdomains derived from the base domain (`nixlab.baseDomain`,
  default `lab.qenta.fr`): Let's Encrypt via DNS-01 challenge (Infomaniak).
  The root domain itself has no service listener. Token supplied through
  `services.caddy.environmentFile` pointing at the non-tracked
  `secrets/caddy.env`. Never put the token in the Nix store.

## Conventions

- nixpkgs pinned to `nixos-26.11` in `flake.nix`; `system.stateVersion`
  `26.11` everywhere.
- Container configs import only pkgs-free modules; pkgs-dependent ones are
  flake-injected. Add new container modules to `containerModules` in
  `flake.nix`.
- Containers: `system.installer.channel.disableSandbox = true` (in
  `container-base.nix`) — LXC/Incus provides no kernel namespaces for the
  Nix sandbox; this only affects the bundled-channel init
  (`nix-channel-init`).
- Every network/instance/image value goes through `nixlab.*` in
  `modules/common.nix`, not individual configs or scripts. Shell scripts get
  the values from `scripts/facts.nix` (evaluated by `lab.env`, single
  `nix eval`); host Nix files read them via `cfg.*`.
- Host composition mirrors containers: the flake passes only `common.nix` +
  `hosts/homelab-01/configuration.nix`; that file imports
  `hardware-configuration.nix`, `networking.nix` and `incus.nix` (one module
  list).
- Scripts source `lab.env` via `BASH_SOURCE`-relative path so they run from
  any cwd; keep new scripts consistent.
- gitignored: `.ssh/*` (except README and example), `secrets/*.age`,
  `.cache/`, `result/`.
- `flake.lock` is committed (reproducible pinning); update via
  `nix flake update` then commit the lock.
- Deploy over SSH: connect, `git pull`, run scripts. Default `admin`/`admin`,
  port 22 (bootstrap values; key auth recommended).
- Comments and docs in French; keep for new files.
- `hardware-configuration.nix` is generated; edit the source config, not
  this file.
- Incus image import needs `rootfs/` as an extracted directory, not a file;
  see `build-image.sh` comments.

## Agents

- `nixlab-operator` : agent spécialisé pour toute opération couverte par ce
  repo (flakes NixOS, Incus, Caddy, Vaultwarden, scripts de déploiement,
  réseau/firewall, secrets, dépannage du lab). **À utiliser en priorité**
  pour toute tâche touchant ces sujets, via `runSubagent` avec
  `agentName: "nixlab-operator"`, plutôt que de traiter manuellement.
  Les autres agents (Explore, ai-team-*) ne sont à utiliser que pour des
  sujets hors périmètre NixLab.

## Pointers

- SSH connection params: `.ssh/connections.conf.example` (copy to
  `.ssh/connections.conf`, gitignored).
- Image import details: comments in `scripts/build-image.sh`.
- Lab vocabulary (constantes du lab, point d'entrée public) : `GLOSSARY.md`.
- Human-facing mission/architecture: `README.md`.
- Full agent instructions: `AGENTS.md`.