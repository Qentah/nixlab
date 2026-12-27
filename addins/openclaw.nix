{ pkgs, ... }:

let
  constants = import ../constants.nix;
  version = pkgs.openclaw.version;

  # OpenClaw est marqué « insecure » : Hydra ne le construit pas, donc aucun
  # substitut n'existe. On récupère le dist déjà compilé du paquet npm officiel
  # (même version) et on ne lance plus le build TypeScript local (~5 Go de RAM).
  # À chaque montée de version, mettre à jour les deux hash.
  openclawDist = pkgs.fetchurl {
    url = "https://registry.npmjs.org/openclaw/-/openclaw-${version}.tgz";
    hash = "sha256-27G9zyNGKS4l9nKCK2qZKMI0kJq+b+4N9fxFVudp1A4=";
  };

  # Le dist npm importe @openclaw/ai, un workspace du dépôt source : on prend
  # aussi son dist publié (même version).
  openclawAi = pkgs.fetchurl {
    url = "https://registry.npmjs.org/@openclaw/ai/-/ai-${version}.tgz";
    hash = "sha256-lQG8SRYvqSX2BC48lgz+05TThdXyPMyyA6JVH74pKWo=";
  };

  openclaw = pkgs.openclaw.overrideAttrs (old: {
    # pnpmConfigHook installe déjà les dépendances dans configurePhase ;
    # seul le build TypeScript est remplacé par le dist précompilé.
    buildPhase = ''
      runHook preBuild
      tar -xzf ${openclawDist} --strip-components=1 -C . package/dist
      tar -xzf ${openclawAi} --strip-components=1 -C packages/ai package/dist
      runHook postBuild
    '';
  });

  # Plugin Zoho Mail (dépôt séparé Qentah/oc_zoho_mail) : bundle Agent Plugins
  # (skill zoho-mail + serveur MCP `zoho`) et plugin natif `/zoho_mail`.
  # Épinglé par révision et hash, comme les dists npm d'OpenClaw.
  zohoPlugin = pkgs.fetchFromGitHub {
    owner = "Qentah";
    repo = "oc_zoho_mail";
    rev = "dc38b2869cc96deb147a6c5f6b8363c75d7dc168";
    hash = "sha256-bX4TGtUDy9k5ZY0HOJK/nnJqXqA4S/yqZiAkzlgFyDI=";
  };

  # L'agent tourne dans son propre espace : ni secrets/, ni sudo.
  stateDir = "/var/lib/openclaw";

  # Le serveur MCP Zoho lit sa config dans l'état du service (défaut du plugin,
  # /var/lib/openclaw/secrets/zoho.env) : on y copie le secret canonique à
  # chaque démarrage, car le service n'a pas accès à secrets/.
  openclawZohoSecret = pkgs.writeShellScript "openclaw-zoho-secret" ''
    install -d -m 700 -o openclaw -g openclaw "${stateDir}/secrets"
    install -m 600 -o openclaw -g openclaw \
      "${constants.zohoEnvFile}" "${stateDir}/secrets/zoho.env"
  '';

  # Config non secrète dans le store ; jetons et ID autorisé viennent de l'EnvironmentFile.
  configFile = pkgs.writeText "openclaw.json" (builtins.toJSON {
    gateway = {
      mode = "local";
      bind = "loopback";
      port = constants.openclawPort;
      publicOrigin = "https://${constants.clawDomain}";
      trustedProxies = [ "127.0.0.1" ];
      auth = {
        mode = "trusted-proxy";
        identityScopes = {
          tailnet = [ "operator.admin" ];
        };
        trustedProxy = {
          userHeader = "x-forwarded-user";
          requiredHeaders = [
            "x-forwarded-proto"
            "x-forwarded-host"
          ];
          allowUsers = [ "tailnet" ];
          allowLoopback = true;
          deviceAutoApprove = {
            enabled = true;
            scopes = [
              "operator.read"
              "operator.write"
              "operator.approvals"
              "operator.questions"
            ];
          };
        };
      };
    };

    agents.defaults = {
      workspace = "${stateDir}/workspace";
      model.primary = "opencode-go/deepseek-v4.1-flash";
    };

    # "full" : aucune approbation demandée ; les commandes tournent sous openclaw.
    tools = {
      profile = "coding";
      alsoAllow = [ "browser" ];
      exec.mode = "full";
    };

    browser = {
      enabled = true;
      headless = true;
      executablePath = "${pkgs.chromium}/bin/chromium";
    };

    # Plugin Zoho (dépôt Qentah/oc_zoho_mail, épinglé plus haut) : bundle
    # Agent Plugins (skill zoho-mail + serveur MCP `zoho` déclaré dans son
    # mcp.json) et plugin natif qui enregistre la commande `/zoho_mail`.
    plugins = {
      load.paths = [ "${zohoPlugin}/zoho" "${zohoPlugin}/zoho-command" ];
      # Un plugin chargé depuis load.paths n'est actif au runtime qu'une fois
      # autorisé ici ; sans cela sa commande n'atteint pas le gateway.
      entries."zoho-command" = {
        enabled = true;
      };
    };

    commands.ownerAllowFrom = [ "telegram:\${TELEGRAM_ALLOWED_USER_ID}" ];

    channels.telegram = {
      enabled = true;
      dmPolicy = "allowlist";
      allowFrom = [ "\${TELEGRAM_ALLOWED_USER_ID}" ];
      groupPolicy = "disabled";
    };
  });
in
{
  # nixpkgs marque OpenClaw "insecure" (prompt injection, accès système par défaut).
  # Autorisation explicite pour cette version seulement ; le service tourne sans sudo.
  nixpkgs.config.permittedInsecurePackages = [ "openclaw-2026.10.5" ];

  # OpenClaw (et ses dépendances Node) produit énormément de fichiers : l'optimisation
  # du store par hardlinks coûte cher en RAM au nix-daemon (bridé à 4 Gio) et fragilise
  # les liens durs de node_modules. On la désactive. Réglage global, porté par l'addin.
  nix.settings.auto-optimise-store = false;

  users.groups.openclaw = { };
  users.users.openclaw = {
    isSystemUser = true;
    group = "openclaw";
    extraGroups = [
      "users"
      "systemd-journal"
      "libvirtd"
    ];
    home = stateDir;
    shell = pkgs.bash;
    description = "Assistant IA Telegram OpenClaw";
  };

  systemd.services.openclaw = {
    description = "OpenClaw — assistant IA personnel via Telegram";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];

    environment = {
      HOME = stateDir;
      OPENCLAW_STATE_DIR = stateDir;
      OPENCLAW_CONFIG_PATH = configFile;
      OPENCLAW_NIX_MODE = "1";
    };

    # Outils visibles par l'agent via l'outil exec.
    path = with pkgs; [
      bash
      coreutils
      curl
      diffutils
      fd
      file
      findutils
      gawk
      gitMinimal
      gnugrep
      gnused
      jq
      less
      libvirt
      nodejs-slim_24
      openssh
      procps
      ripgrep
      systemd
      util-linux
      virt-manager
      which
    ];

    serviceConfig = {
      Type = "simple";
      User = "openclaw";
      Group = "openclaw";
      SupplementaryGroups = [
        "users"
        "systemd-journal"
        "libvirtd"
      ];
      StateDirectory = "openclaw";
      StateDirectoryMode = "0700";
      WorkingDirectory = stateDir;
      EnvironmentFile = constants.telegramEnvFile;
      UnsetEnvironment = [ "OPENCLAW_GATEWAY_TOKEN" ];
      ExecStartPre = [
        "${pkgs.coreutils}/bin/mkdir -p ${stateDir}/workspace"
        "+${openclawZohoSecret}"
      ];
      ExecStart = "${openclaw}/bin/openclaw gateway run";
      Restart = "on-failure";
      RestartSec = 10;

      # L'agent exécute déjà des commandes : on limite les dégâts.
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = "read-only";
    };
  };

  # Control UI accessible depuis le tailnet uniquement ; Caddy fournit le certificat.
  services.caddy.virtualHosts.${constants.clawDomain}.extraConfig = ''
    @notTailnet not remote_ip 100.64.0.0/10 fd7a:115c:a1e0::/48
    respond @notTailnet 403
    reverse_proxy 127.0.0.1:${toString constants.openclawPort} {
      header_up X-Forwarded-User tailnet
    }
  '';
}
