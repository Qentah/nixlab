# Émet les constantes du lab au format shell « NOM="valeur" » (une par
# ligne), dérivées de l'output `nixlab` du flake (namespace nixlab.* de
# modules/common.nix) : évaluer les constantes n'évalue plus la configuration
# hôte ni /etc/nixos/hardware-configuration.nix. Sourcing par scripts/lab.env :
# le flake est la seule source de vérité ; ne jamais recopier ces valeurs.
#
# Affectations simples (et non « : "${VAR:=valeur}" ») : une variable déjà
# présente dans l'environnement est écrasée par la valeur du flake, pour ne
# pas créer de split-brain avec les wrappers/unités Nix qui lisent cfg.* au
# build. Les surcharges locales restent limitées aux variables NIXLAB_*_FILE
# et aux paramètres SSH lus dans .ssh/connections.conf.
#
# Usage : nix eval --raw --impure --file scripts/facts.nix
let
  flake = builtins.getFlake (toString ../.);
  n = flake.nixlab;
  baseDomain = n.baseDomain;

  # toJSON : chaînes entre guillemets JSON (sûres au shell), entiers nus.
  v = builtins.toJSON;

  # Une ligne « NOM="valeur" » : affectation simple, non surchargeable par
  # l'environnement.
  line = name: value: "${name}=${v value}\n";
in
builtins.concatStringsSep "" [
  (line "BRIDGE" n.network.bridge)
  (line "SUBNET" n.network.subnet)
  (line "GATEWAY" n.network.gateway)
  (line "VAULT_IP" n.network.vaultIp)
  (line "HOST_LAN_IP" n.network.hostLanIp)
  (line "VAULT_INSTANCE" n.instances.vault)
  (line "ASSISTANT_INSTANCE" n.instances.assistant)
  (line "VAULTWARDEN_PORT" n.vaultwardenPort)
  (line "INCUS_UI_PORT" n.incusUiPort)
  (line "IMAGE_ALIAS" n.image.alias)
  (line "VOLUME_NAME" n.image.volume)
  (line "POOL" n.image.pool)
  (line "SNAPSHOT_PREFIX" n.backup.snapshotPrefix)
  (line "FULL_PREFIX" n.backup.fullPrefix)
  (line "LOCAL_KEEP" n.backup.localKeep)
  (line "MAX_SNAPSHOT_AGE" n.backup.maxSnapshotAgeSeconds)
  (line "MAX_ARCHIVE_AGE" n.backup.maxArchiveAgeSeconds)
  (line "DISK_WARN_PERCENT" n.health.diskWarnPercent)
  (line "DISK_CRITICAL_PERCENT" n.health.diskCriticalPercent)
  (line "TLS_WARN_DAYS" n.health.tlsWarnDays)
  (line "MAX_LIGHT_AGE" n.health.lightMaxAgeSeconds)
  (line "MAX_DEEP_AGE" n.health.deepMaxAgeSeconds)
  (line "MAX_WATCHDOG_AGE" n.health.watchdogMaxAgeSeconds)
  (line "NOTIFY_COOLDOWN_SECONDS" n.notify.cooldownSeconds)
  (line "EVENTS_DIR" n.events.dir)
  (line "EVENT_ARCHIVE_DAYS" n.events.archiveDays)
  (line "ADMIN_USER" n.adminUser)
  (line "VAULT_PUBLIC_URL" "https://vault.${baseDomain}:${toString n.vaultPublicPort}")
  (line "INCUS_PUBLIC_URL" "https://incus.${baseDomain}:${toString n.incusPublicPort}")
]
