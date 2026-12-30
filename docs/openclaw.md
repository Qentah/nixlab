# OpenClaw (Nixy)

Retour : [../AGENTS.md](../AGENTS.md) · Index : [README.md](README.md)

## Vue d'ensemble

- Addin : `addins/openclaw.nix`. Paquet : `pkgs.openclaw`, provider natif OpenCode Console (`opencode/...`). Navigateur headless (Chromium) retiré : l'outil `browser` n'est plus activé.
- Agent Telegram nommé Nixy (`agents.entries.main.identity.name = "Nixy"`, thème « assistante technique », emoji ❄️). Le nom de profil du bot reste à définir séparément dans BotFather.
- Modèle : `agents.defaults.model.primary` dans l'addin (actuellement `opencode-go/deepseek-v4.1-flash`). Pour changer de modèle : éditer cette clé puis rebuild.
- Service systemd `openclaw.service`, utilisateur système `openclaw` (groupe `openclaw`).
- `OnFailure = telegram-failure@openclaw.service`.

## Workspace, contexte partagé et ACL

- Workspace personnel : `/var/lib/openclaw/workspace` ; état du service : `StateDirectory = "openclaw"` (0700).
- Identité/contexte : un contexte partagé généré par Nix (`openclawAgentContext`) précise l'environnement NixOS, le workspace, le dépôt de travail (`constants.repoDir`) et lui indique de consulter `AGENTS.md` du dépôt au besoin.
  - Injecté via le hook interne `bootstrap-extra-files` :
    ```nix
    hooks.internal.entries."bootstrap-extra-files" = {
      enabled = true;
      paths = [ "shared/AGENTS.md" ];
    };
    ```
  - Chemin relatif au workspace uniquement (seul format accepté par le hook ; nom de base parmi `AGENTS.md`, `SOUL.md`, `IDENTITY.md`, `USER.md`, `BOOTSTRAP.md`, `MEMORY.md`).
  - Recopié dans `/var/lib/openclaw/workspace/shared/AGENTS.md` par `ExecStartPre` (`+${openclawSharedContext}`, root) à chaque démarrage.
  - Ne pas utiliser `agents.entries.main.sharedAgentsDir` : cette clé n'existe pas dans le schéma et fait échouer le gateway (code 78, config invalide).
- Le dépôt `constants.repoDir` reste accessible en lecture/écriture via ACL (y compris les nouveaux fichiers) et `ReadWritePaths`, sans être le workspace personnel :
  - `ExecStartPre` (`+${openclawRepoAcl}`, root) applique `setfacl` : `u:openclaw:rwx` + ACL par défaut sur les dossiers, `u:openclaw:rwX` sur les fichiers.
- `constants.secretsDir` est exclu de la pose des ACL et masqué au service via `InaccessiblePaths`.
- Groupes de l'agent : `users`, `systemd-journal` (lecture de `journalctl`), `libvirtd` (gestion des VM ; dépend de l'addin `cockpit-machines`), via `extraGroups` + `SupplementaryGroups`.
- `path` du service : inclut `libvirt` et `virt-manager` (fournit `virsh`, `virt-install`, `virt-xml`), `nodejs-slim_24`, `ffmpeg`, outils shell courants, `systemctl`, `openssh`, etc.

## Configuration Telegram, outils et accès

- `EnvironmentFile = constants.telegramEnvFile` (`secrets/telegram/agent.env` : `TELEGRAM_BOT_TOKEN`, `TELEGRAM_ALLOWED_USER_ID`, `OPENCODE_API_KEY`). Aucun `telegram.ini` n'est consommé.
- Config JSON non secrète générée dans le store et lue via `OPENCLAW_CONFIG_PATH` ; `OPENCLAW_NIX_MODE = "1"` (non modifiable à chaud).
- Telegram en DM uniquement :
  ```nix
  channels.telegram = {
    enabled = true;
    dmPolicy = "allowlist";
    allowFrom = [ "\${TELEGRAM_ALLOWED_USER_ID}" ];
    groupPolicy = "disabled";
  };
  ```
  La valeur `${...}` est substituée par OpenClaw depuis l'environnement.
- Outils : `tools.profile = "coding"`, `tools.alsoAllow = [ "message" ]` (outil `message` pour les quick actions Telegram ; outil `browser` retiré avec Chromium), `tools.exec.mode = "full"` (aucune approbation demandée ; commandes exécutées sous l'utilisateur `openclaw`).
- `commands.ownerAllowFrom = [ "telegram:\${TELEGRAM_ALLOWED_USER_ID}" ]`.
- Gateway sur loopback, auth `trusted-proxy` ; `OPENCLAW_GATEWAY_TOKEN` retiré de l'environnement (`UnsetEnvironment`), car incompatible avec `trusted-proxy`.

CDN/Control UI via Caddy :

- Vhost `https://claw.lab.qenta.fr`, limité au tailnet (`@notTailnet` → 403), reverse proxy `127.0.0.1:${openclawPort}`.
- Caddy écrase `X-Forwarded-User: tailnet`.
- OpenClaw reçoit :
  - `gateway.trustedProxies = [ "127.0.0.1" ]`
  - `auth.mode = "trusted-proxy"` avec `trustedProxy` : `userHeader = "x-forwarded-user"`, `requiredHeaders = [ "x-forwarded-proto" "x-forwarded-host" ]`, `allowUsers = [ "tailnet" ]`, `allowLoopback = true`
  - `identityScopes.tailnet = [ "operator.admin" ]`
  - `deviceAutoApprove` (scopes `operator.read`, `operator.write`, `operator.approvals`, `operator.questions`)
- Conséquence : pas de jeton ni d'appairage navigateur, tout appareil du tailnet a les droits admin.

## TTS

- Endpoint Edge du provider `microsoft` en 403 depuis la VM (WebSocket refusé) → repli sur l'endpoint public Google Translate TTS (sans clé).
- Provider `tts-local-cli` avec script embarqué `openclaw-tts-google.cjs` :
  - Google Translate TTS sans clé, `tl=fr`, `client=tw-ob` ;
  - découpage du texte en morceaux ≤ 180 caractères (limite API), retries ;
  - concaténation MP3 et accélération `atempo=1.18` via `ffmpeg` (libmp3lame 64 kbps) ;
  - `command = "${pkgs.nodejs-slim_24}/bin/node ${openclawTtsGoogle}"`, `args = [ "{{OutputPath}}" ]`, `outputFormat = "mp3"`, `timeoutMs = 120000`.
- `tts.auto = "tagged"` : aucun vocal automatique ; synthèse déclenchée uniquement sur demande explicite (directive `[[tts:...]]`).
- `ffmpeg` assure la conversion en note vocale Telegram.

## Plugins

- Configuration :
  ```nix
  plugins.load.paths = [ "${zohoPlugin}/zoho" "${zohoPlugin}/zoho-command" "${../plugins/workshop-notice-mute}" ];
  plugins.entries."zoho-command".enabled = true;
  plugins.entries."workshop-notice-mute".enabled = true;
  ```
  Un plugin chargé depuis `load.paths` n'est actif au runtime qu'une fois autorisé dans `plugins.entries`.

### Zoho Mail (dépôt séparé)

- Épinglé depuis `Qentah/oc_zoho_mail` via `fetchFromGitHub` (révision + hash SRI).
- Charge :
  - le bundle Agent Plugins `zoho/` (skill `zoho-mail` + serveur MCP `zoho` déclaré dans son `mcp.json`) ;
  - le plugin natif `zoho-command/` (commande `/zoho_mail`), activé par `plugins.entries."zoho-command".enabled = true`.
- `nodejs-slim_24` est ajouté au `path` du service pour que le `command: "node"` du bundle se résolve.
- Secret : `ExecStartPre` (`+${openclawZohoSecret}`, root) recopie `constants.zohoEnvFile` vers `/var/lib/openclaw/secrets/zoho.env` (0600, `openclaw`) à chaque démarrage, car `secrets/` est masqué au service (`InaccessiblePaths`). C'est le chemin par défaut lu par le serveur MCP.
  - Variables : `ZOHO_CLIENT_ID`, `ZOHO_CLIENT_SECRET`, `ZOHO_REFRESH_TOKEN`, `ZOHO_DC`, `ZOHO_FROM` (`ZOHO_ACCOUNT_ID` optionnel).

### Workshop notice mute (plugin local)

- Situé dans `plugins/workshop-notice-mute/` (`index.mjs`, `package.json`, `openclaw.plugin.json`), monté via `../plugins/workshop-notice-mute`.
- Hook `message_sending` : annule les notifications Telegram « 💾 Learned: … » (`cancelReason: "workshop-notice-muted"`).
- L'apprentissage autonome (Skill Workshop) reste actif : seul le message Telegram est annulé. Ne pas désactiver les revues de compétences en arrière-plan.

## Build et paquet `insecure`

- OpenClaw est marqué `insecure` (absent de cache.nixos.org) : `nixpkgs.config.permittedInsecurePackages = [ "openclaw-${version}" ]` (suit automatiquement `pkgs.openclaw.version`).
- L'addin surcharge `buildPhase` pour récupérer le `dist` précompilé des tarballs npm officiels `openclaw` et `@openclaw/ai` (version de `pkgs.openclaw`, hash SRI épinglés dans `openclawDist` / `openclawAi`) au lieu de lancer le build TypeScript local (tsdown/tsc, ~5 Go de RSS).
- `pnpmConfigHook` installe les dépendances hors ligne.
- Le `dist` publié fournit `control-ui` et `build-info.json` ensemble, ce qui évite le 503 (buildId divergent) du build nixpkgs.
- À chaque montée de version : mettre à jour les deux hash SRI.
- L'addin désactive `nix.settings.auto-optimise-store = false` (réglage global) : l'optimisation du store par hardlinks est trop coûteuse en RAM pour le nix-daemon bridé à 4 Gio face aux nombreux fichiers de `node_modules`.

## Pièges et validation

- **Schéma strict** : toute clé inconnue dans le JSON généré (mode `OPENCLAW_NIX_MODE=1`) fait échouer le gateway avec le code 78 → 502 Caddy sur `claw.lab.qenta.fr` et bot Telegram muet.
  - Vérifier : `journalctl -u openclaw | grep -i invalid`.
  - Valider une config sans rebuild :
    ```bash
    OPENCLAW_CONFIG_PATH=<store json> OPENCLAW_NIX_MODE=1 <pkgs.openclaw>/bin/openclaw config validate
    ```
  - Schéma complet : `openclaw config schema`.
  - Code compilé : `<store paquet/kraft>/lib/openclaw/dist/*.mjs` (grepper `schema-*.mjs`).
  - Exemple de clé invalide : `agents.entries.main.sharedAgentsDir` (n'existe pas).
- **Tester un hook sans lancer le gateway** : importer `declared-files-*.mjs` (`loadDeclaredExtraBootstrapFiles({config, workspaceDir})`) avec `nodejs-slim_24` sous l'utilisateur `openclaw` (workspace en 0700).
- **Droits** : les `ExecStartPre` du service `openclaw` tournent root (`+script`) pour l'ACL du dépôt, les secrets copiés et le contexte ; les commandes de l'agent tournent sous `openclaw` et ne peuvent pas lire `secrets/`.
- **Outils disponibles** : le PATH système de la VM n'a ni `jq`, ni `node`, ni `python3`, ni `sqlite3`, ni `restic` ; `perl`, `curl` et `rclone` sont présents. Dans un script ou une commande shell, utiliser les chemins Nix (`${pkgs.jq}/bin/jq`, …) plutôt que de supposer un outil dans le PATH.
