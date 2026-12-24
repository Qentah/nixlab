{ pkgs, ... }:

let
  constants = import ../constants.nix;

  # Heap Node du build limité à 4 Gio (nixpkgs met 8 Gio) pour éviter l'OOM.
  openclaw = pkgs.openclaw.overrideAttrs (old: {
    env = (old.env or { }) // {
      OPENCLAW_TSDOWN_MAX_OLD_SPACE_MB = "4096";
      # nixpkgs lance `pnpm ui:build` une 2e fois après `pnpm build` : sans date
      # figée, la 2e UI prend un autre buildId que dist/build-info.json (503).
      OPENCLAW_BUILD_TIMESTAMP = "2026-10-05T00:00:00.000Z";
    };
  });

  # L'agent tourne dans son propre espace : ni secrets/, ni sudo.
  stateDir = "/var/lib/openclaw";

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
      ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${stateDir}/workspace";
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
