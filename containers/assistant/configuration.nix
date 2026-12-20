# Assistant NixLab : instance Incus minimale exécutant DeepSeek Harness
# (dsh, profil headless) avec le modèle Beam Contributor d'OpenCode Go.
#
# - `nixlab-assistant.service` (scripts/assistant.sh) est l'unique processus
#   de conversation : il interroge Telegram en long polling, reprend une
#   session DSH persistante par message, et notifie les événements
#   d'avertissement/erreur lus dans l'archive montée en lecture seule par
#   l'hôte (/var/lib/nixlab-events).
# - Le jeton Telegram, le chat_id et la clé OpenCode Go sont fournis par
#   /etc/nixlab/assistant.env, fichier 0600 root poussé par deploy.sh avant le
#   switch. Le script capture ces valeurs dans des variables shell non
#   exportées puis les retire de l'environnement avant npm et les appels DSH ;
#   OPENCODE_GO_API_KEY n'est transmise qu'au seul processus DSH. Le jeton
#   Telegram n'est jamais passé en argument ni écrit dans un fichier temporaire
#   lisible par DSH (configuration curl fournie via un descripteur).
# - DSH est installé dans /var/lib/nixlab-assistant/dsh par npm, version
#   épinglée (0.3.0-rc.4) : raccourci assumé pour éviter un build npmPackage
#   lourd ; l'installation se fait au premier démarrage, puis est persistée.
# - Aucun port publié, aucune route Caddy, aucun accès à l'hôte ni aux autres
#   volumes. Le conteneur peut lire tout son système de fichiers (demande de
#   l'opérateur : « accès à tout ce qui est disponible sur son instance »).
{ config, lib, pkgs, ... }:

let
  cfg = config.nixlab;
  dshVersion = "0.3.0-rc.4";
  # Binaire Node officiel : voir node-official.nix (addon natif DSH).
  officialNode = import ./node-official.nix { inherit pkgs; };

  assistantDeps = with pkgs; [
    bash
    coreutils
    curl
    findutils
    gawk
    gnugrep
    gnused
    jq
    python3
    util-linux
    procps
    # npm pour l'installation DSH (le moteur d'exécution de DSH est le Node
    # officiel placé en tête du PATH du service).
    nodejs_24
    gcc
    gnumake
    pkg-config
  ];

  # PinchTab (binaire Go et Chromium) vit dans le workspace persistant, hors
  # Nix. Le wrapper fixe sa configuration et le PATH vers le Chromium du profil
  # Nix local, pour que la CLI et le service utilisent la même installation.
  pinchtabConfig = "/var/lib/nixlab-assistant/workspace/pinchtab-config.json";
  pinchtabCli = pkgs.writeScriptBin "pinchtab" ''
    #!${pkgs.bash}/bin/bash
    export PINCHTAB_CONFIG=${lib.escapeShellArg pinchtabConfig}
    export PATH=/var/lib/nixlab-assistant/workspace/nix-profile/bin:$PATH
    exec /var/lib/nixlab-assistant/workspace/pinchtab/pinchtab-bin "$@"
  '';

  assistantCli = pkgs.writeScriptBin "nixlab-assistant" ''
    #!${pkgs.bash}/bin/bash
    set -euo pipefail
    export PATH=${lib.makeBinPath ([ officialNode ] ++ assistantDeps)}:/run/current-system/sw/bin:$PATH
    export NIXLAB_ASSISTANT_PACKAGED=1
    export NIXLAB_EVENT_ARCHIVE=${lib.escapeShellArg "${cfg.events.dir}/archive"}
    export NOTIFY_COOLDOWN_SECONDS=${toString cfg.notify.cooldownSeconds}
    export NIXLAB_ASSISTANT_DSH_VERSION=${lib.escapeShellArg dshVersion}
    export NIXLAB_ASSISTANT_TEMPLATE_DIR=/etc/nixlab/assistant
    LOG_PREFIX=assistant
    source ${../../scripts/lib.sh}
    source ${../../scripts/assistant.sh}
    nixlab_assistant_main "$@"
  '';
in
{
  networking.hostName = cfg.instances.assistant;
  networking.useDHCP = true;

  users.groups.assistant = { };
  users.users.assistant = {
    isSystemUser = true;
    group = "assistant";
    home = "/var/lib/nixlab-assistant";
    createHome = true;
    shell = pkgs.bash;
  };

  environment.systemPackages = assistantDeps ++ [ assistantCli pinchtabCli ];

  # Documentation et configuration DSH (non secrètes) livrées par le store.
  environment.etc = {
    "nixlab/assistant/cordis.patch.yml".source = ./dsh/cordis.patch.yml;
    "nixlab/assistant/AGENTS.md".source = ./dsh/AGENTS.md;
    "nixlab/NixLab-AGENTS.md".source = ../../AGENTS.md;
  };

  # Répertoires privés de l'assistant ; /etc/nixlab reçoit par `incus file
  # push` (deploy.sh secrets) le fichier assistant.env, 0600 root:root.
  systemd.tmpfiles.rules = [
    "d /etc/nixlab 0755 root root -"
    "d /var/lib/nixlab-assistant 0750 assistant assistant -"
    "d /var/lib/nixlab-assistant/workspace 0750 assistant assistant -"
    "d /var/lib/nixlab-assistant/state 0750 assistant assistant -"
    "d /var/lib/nixlab-assistant/state/cooldowns 0750 assistant assistant -"
    "d /var/lib/nixlab-assistant/state/event-attempts 0750 assistant assistant -"
    "d /var/lib/nixlab-assistant/dsh-home 0750 assistant assistant -"
    "d /var/lib/nixlab-assistant/dsh 0750 assistant assistant -"
    "d /var/lib/nixlab-events 0755 root root -"
  ];

  systemd.services.nixlab-assistant = {
    description = "Assistant NixLab : DSH (Beam Contributor) via Telegram";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" "pinchtab.service" ];
    wants = [ "network-online.target" "pinchtab.service" ];
    path = [ officialNode ] ++ assistantDeps;
    environment = {
      HOME = "/var/lib/nixlab-assistant";
      DSH_HOME = "/var/lib/nixlab-assistant/dsh-home";
      NIXLAB_ASSISTANT_HOME = "/var/lib/nixlab-assistant";
      NIXLAB_ASSISTANT_WORKSPACE = "/var/lib/nixlab-assistant/workspace";
      NIXLAB_ASSISTANT_STATE_DIR = "/var/lib/nixlab-assistant/state";
      NIXLAB_ASSISTANT_DSH_DIR = "/var/lib/nixlab-assistant/dsh";
      NIXLAB_ASSISTANT_TEMPLATE_DIR = "/etc/nixlab/assistant";
      NIXLAB_EVENT_ARCHIVE = "${cfg.events.dir}/archive";
      NOTIFY_COOLDOWN_SECONDS = toString cfg.notify.cooldownSeconds;
      NIXLAB_ASSISTANT_DSH_VERSION = dshVersion;
      PINCHTAB_CONFIG = pinchtabConfig;
    };
    serviceConfig = {
      Type = "simple";
      ExecStart = "${assistantCli}/bin/nixlab-assistant";
      # Secrets lus par systemd puis retirés de l'environnement par
      # scripts/assistant.sh avant npm et DSH (voir en-tête du script).
      EnvironmentFile = "/etc/nixlab/assistant.env";
      User = "assistant";
      Group = "assistant";
      WorkingDirectory = "/var/lib/nixlab-assistant";
      Restart = "always";
      RestartSec = 5;
      TimeoutStartSec = "600";
      TimeoutStopSec = "20s";
      UMask = "0027";
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ReadWritePaths = [ "/var/lib/nixlab-assistant" ];
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      # AF_NETLINK pour la résolution DNS de Node, AF_INET/AF_INET6 pour
      # Telegram et OpenCode Go, AF_UNIX pour les sockets locaux de Node.
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" ];
    };
  };

  systemd.services.pinchtab = {
    description = "PinchTab : serveur de contrôle de Chromium pour l'assistant";
    wantedBy = [ "multi-user.target" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    path = assistantDeps ++ [ pinchtabCli ];
    environment = {
      HOME = "/var/lib/nixlab-assistant";
      PINCHTAB_CONFIG = pinchtabConfig;
    };
    serviceConfig = {
      Type = "simple";
      ExecStart = "${pinchtabCli}/bin/pinchtab server";
      User = "assistant";
      Group = "assistant";
      WorkingDirectory = "/var/lib/nixlab-assistant/workspace";
      Restart = "on-failure";
      RestartSec = 3;
      UMask = "0027";
    };
  };

  system.stateVersion = "26.11";
}
