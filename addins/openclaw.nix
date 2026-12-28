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

  # TTS : l'endpoint Edge du provider `microsoft` répond 403 depuis la VM
  # (WebSocket refusé). Repli sur l'endpoint public Google Translate TTS
  # (sans clé) via le plugin bundled `tts-local-cli` : ce script découpe le
  # texte en morceaux de 180 caractères max (limite de l'API) puis concatène
  # les MP3. Le texte arrive sur stdin, le chemin de sortie en argument.
  openclawTtsGoogle = pkgs.writeText "openclaw-tts-google.cjs" ''
    "use strict";
    const fs = require("node:fs");
    const out = process.argv[2];
    let text = fs.readFileSync(0, "utf8").replace(/\s+/g, " ").trim();
    if (!text) { console.error("TTS: no text"); process.exit(1); }
    const MAX = 180;
    const parts = [];
    let buf = "";
    for (const s of text.split(/(?<=[.!?;:])\s+/)) {
      if ((buf + " " + s).trim().length <= MAX) { buf = (buf + " " + s).trim(); continue; }
      if (buf) { parts.push(buf); buf = ""; }
      let cur = s;
      while (cur.length > MAX) {
        let cut = cur.lastIndexOf(" ", MAX);
        if (cut < 60) cut = MAX;
        parts.push(cur.slice(0, cut).trim());
        cur = cur.slice(cut).trim();
      }
      if (cur) buf = cur;
    }
    if (buf) parts.push(buf);
    (async () => {
      const bufs = [];
      for (const part of parts) {
        let ok = false;
        for (let attempt = 1; attempt <= 3 && !ok; attempt++) {
          try {
            const url = "https://translate.google.com/translate_tts?" + new URLSearchParams({ ie: "UTF-8", q: part, tl: "fr", client: "tw-ob" });
            const r = await fetch(url, { headers: { "User-Agent": "Mozilla/5.0", "Accept": "audio/mpeg" } });
            if (!r.ok) throw new Error("HTTP " + r.status);
            const ab = await r.arrayBuffer();
            if (ab.byteLength < 1000) throw new Error("short audio " + ab.byteLength);
            bufs.push(Buffer.from(ab));
            ok = true;
          } catch (e) {
            if (attempt === 3) throw e;
            await new Promise((r) => setTimeout(r, 500 * attempt));
          }
        }
      }
      const raw = out + ".raw";
      fs.writeFileSync(raw, Buffer.concat(bufs));
      require("node:child_process").execFileSync("${pkgs.ffmpeg}/bin/ffmpeg", [
        "-y", "-loglevel", "error", "-i", raw,
        "-filter:a", "atempo=1.18", "-c:a", "libmp3lame", "-b:a", "64k", out
      ]);
      fs.unlinkSync(raw);
      console.error("TTS: " + parts.length + " chunk(s), " + text.length + " chars, atempo=1.18");
    })().catch((e) => { console.error("TTS error: " + e.message); process.exit(1); });
  '';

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
      emoji = "❄️";
    };

    # Pas de champ `sharedAgentsDir` dans le schéma : le contexte partagé est
    # injecté via le hook bundled `bootstrap-extra-files`, qui lit un fichier
    # AGENTS.md supplémentaire à l'intérieur du workspace (copié au démarrage).
    hooks.internal.entries."bootstrap-extra-files" = {
      enabled = true;
      paths = [ "shared/AGENTS.md" ];
    };

    # "full" : aucune approbation demandée ; les commandes tournent sous openclaw.
    # `message` : envoi de messages avec boutons inline (quick actions Telegram).
    tools = {
      profile = "coding";
      alsoAllow = [ "browser" "message" ];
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
      load.paths = [ "${zohoPlugin}/zoho" "${zohoPlugin}/zoho-command" "${../plugins/workshop-notice-mute}" ];
      # Un plugin chargé depuis load.paths n'est actif au runtime qu'une fois
      # autorisé ici ; sans cela sa commande n'atteint pas le gateway.
      entries."zoho-command" = {
        enabled = true;
      };
      # Masque les notifications « 💾 Learned: … » sur le canal sans
      # désactiver l'apprentissage autonome (hook message_sending).
      entries."workshop-notice-mute" = {
        enabled = true;
      };
    };

    # TTS : l'endpoint Edge (`microsoft`) renvoie 403 depuis la VM ; on utilise
    # le plugin bundled `tts-local-cli` avec l'endpoint public Google Translate
    # TTS (sans clé), découpé en morceaux par le script ci-dessus. Le provider
    # `tts-local-cli` convertit ensuite en Opus pour les notes vocales Telegram.
    # `auto = "tagged"` : aucun vocal automatique, la synthèse n'est déclenchée
    # que sur demande explicite (directive `[[tts:...]]`).
    tts = {
      auto = "tagged";
      provider = "tts-local-cli";
      providers."tts-local-cli" = {
        command = "${pkgs.nodejs-slim_24}/bin/node ${openclawTtsGoogle}";
        args = [ "{{OutputPath}}" ];
        outputFormat = "mp3";
        timeoutMs = 120000;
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

    unitConfig.OnFailure = [ "telegram-failure@openclaw.service" ];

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
