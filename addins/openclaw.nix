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

  stateDir = "/var/lib/openclaw";

  openclawAgentContext = pkgs.runCommand "openclaw-agent-context" { } ''
    mkdir -p "$out"
    cat > "$out/AGENTS.md" <<'EOF'
    # Contexte OpenClaw

    Tu es Nixy, l'assistante qui s'exécute sur la VM NixOS 26.11 (`nixlab`).
    Ton workspace personnel est `${stateDir}/workspace` : utilise-le pour tes
    fichiers personnels, ta mémoire et ton `SOUL.md`.
    Le dépôt de travail est `${constants.repoDir}`, distinct de ce workspace et
    accessible en lecture et écriture. Quand tu travailles sur ce dépôt ou as
    besoin de ses consignes d'administration, consulte
    `${constants.repoDir}/AGENTS.md` au besoin.
    N'accède jamais à `${constants.secretsDir}` : ce répertoire contient des
    secrets et est masqué au service.
    EOF
  '';

  # Le hook `bootstrap-extra-files` n'accepte que des chemins internes au
  # workspace : on y recopie le contexte partagé à chaque démarrage.
  openclawSharedContext = pkgs.writeShellScript "openclaw-shared-context" ''
    install -d -m 700 -o openclaw -g openclaw "${stateDir}/workspace/shared"
    install -m 600 -o openclaw -g openclaw \
      "${openclawAgentContext}/AGENTS.md" "${stateDir}/workspace/shared/AGENTS.md"
  '';

  openclawRepoAcl = pkgs.writeShellScript "openclaw-repo-acl" ''
    ${pkgs.findutils}/bin/find "${constants.repoDir}" \
      -path "${constants.secretsDir}" -prune -o \
      -type d -exec ${pkgs.acl}/bin/setfacl -m \
      u:openclaw:rwx,d:u:openclaw:rwx,d:u:admin:rwx -- {} +
    ${pkgs.findutils}/bin/find "${constants.repoDir}" \
      -path "${constants.secretsDir}" -prune -o \
      -type f -exec ${pkgs.acl}/bin/setfacl -m u:openclaw:rwX -- {} +
  '';

  # Le serveur MCP Zoho lit sa config dans l'état du service (défaut du plugin,
  # /var/lib/openclaw/secrets/zoho.env) : on y copie le secret canonique à
  # chaque démarrage, car secrets/ est masqué au service (InaccessiblePaths).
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
      repoRoot = constants.repoDir;
      contextInjection = "always";
      model.primary = "opencode-go/deepseek-v4.1-flash";
    };
    agents.entries.main.identity = {
      name = "Nixy";
      theme = "assistante technique";
      emoji = "🦊";
    };

    # Pas de champ `sharedAgentsDir` dans le schéma : le contexte partagé est
    # injecté via le hook bundled `bootstrap-extra-files`, qui lit un fichier
    # AGENTS.md supplémentaire à l'intérieur du workspace (copié au démarrage).
    hooks.internal.entries."bootstrap-extra-files" = {
      enabled = true;
      paths = [ "shared/AGENTS.md" ];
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

    tts = {
      auto = "always";
      provider = "microsoft";
      providers.microsoft = {
        enabled = true;
        # `voice` est legacy (avertissement de schéma) : la clé canonique est
        # `speakerVoice`.
        speakerVoice = "fr-FR-DeniseNeural";
        lang = "fr-FR";
        outputFormat = "audio-24khz-48kbitrate-mono-mp3";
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
    description = "Nixy, assistant IA Telegram";
  };

  systemd.services.openclaw = {
    description = "Nixy (OpenClaw) — assistant IA personnel via Telegram";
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
      ffmpeg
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
        "+${openclawRepoAcl}"
        "+${openclawZohoSecret}"
        "+${openclawSharedContext}"
      ];
      ExecStart = "${openclaw}/bin/openclaw gateway run";
      Restart = "on-failure";
      RestartSec = 10;

      # L'agent exécute déjà des commandes : on limite les dégâts.
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = "read-only";
      ReadWritePaths = [ constants.repoDir ];
      InaccessiblePaths = [ constants.secretsDir ];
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
