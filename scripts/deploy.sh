#!/usr/bin/env bash
# Déploiement du lab NixLab, étape par étape.
#
# Usage : scripts/deploy.sh <étape>
#   host        : nixos-rebuild switch de la configuration hôte (homelab-01)
#   image       : voir scripts/build-image.sh
#   instances   : crée le volume/instance vault-01 et l instance assistant-01
#   secrets     : génère/distribue les secrets Vaultwarden et assistant
#   configs     : déploie les toplevels vault-01 et assistant-01
#   tailscale   : installe la clé Tailscale optionnelle et connecte l'hôte (sans rebuild)
#   verify      : vérifie le bout en bout (positif + négatif)
#   all         : host + image + instances + secrets + configs + verify
#
# Pour les déploiements applicatifs courants, utiliser « configs » directement.
# « all » est réservé à une installation ou un déploiement complet explicite.
# Chaque étape est idempotente et peut être rejouée indépendamment.
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

STEP="${1:-help}"
LOG_PREFIX="deploy:${STEP}"
# Helpers partagés (log, die, require_cmd, instance_ready, wait_instance,
# incus_instance_ip…) : scripts/lib.sh.
. "${_SCRIPTS_DIR}/lib.sh"
# Sondes partagées (services, exposition Incus, endpoints/TLS, capacité,
# sauvegardes) : scripts/health.sh. Le même code sert à `verify` et au paquet
# `nixlab-health` (minuterie périodique).
. "${_SCRIPTS_DIR}/health.sh"

# ============================================================================
# Tailscale optionnel (client simple). La clé d'authentification est un secret
# hors dépôt, jamais dans le store Nix : seule sa présence est contrôlée ici.
TAILSCALE_AUTHKEY_FILE="/etc/nixlab/tailscale.authkey"
# Adresse IPv4 souhaitée. Elle n'est PAS imposable depuis l'hôte : Tailscale
# attribue l'adresse à l'enregistrement et seul un administrateur du tailnet
# peut la modifier dans la console (IP pool, beta). On avertit si elle diffère.
TAILSCALE_DESIRED_IPV4="100.64.2.254"

# --- Validation structurelle des secrets de l'assistant --------------------
# Retourne 0 si le fichier est valide, 1 sinon. Ne journalise jamais son
# contenu. Telegram : commentaires (#) et lignes vides ignorés, jeton BotFather
# et chat_id numérique présents exactement une fois. OpenCode Go : une seule
# ligne de clé, sans placeholder.
telegram_env_valid() { # telegram_env_valid <fichier>
  local src="$1" line count=0 token=0 chat=0
  [ -s "$src" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in
      ''|'#'*) continue ;;
    esac
    count=$((count + 1))
    if [[ "$line" =~ ^TELEGRAM_BOT_TOKEN=[0-9]+:[A-Za-z0-9_-]+$ ]]; then
      token=$((token + 1))
    elif [[ "$line" =~ ^TELEGRAM_CHAT_ID=-?[0-9]+$ ]]; then
      chat=$((chat + 1))
    else
      return 1
    fi
  done < "$src"
  [ "$count" -eq 2 ] && [ "$token" -eq 1 ] && [ "$chat" -eq 1 ]
}

opencode_key_valid() { # opencode_key_valid <fichier>
  local src="$1" line count=0
  [ -s "$src" ] || return 1
  if grep -Fqi 'remplacer-par' "$src"; then
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    [ -n "$line" ] || continue
    count=$((count + 1))
    [[ "$line" =~ ^[A-Za-z0-9._-]{16,}$ ]] || return 1
  done < "$src"
  [ "$count" -eq 1 ]
}

# Temporaires sensibles (secrets de l'assistant) : nettoyés à la sortie du
# script, y compris en cas d'échec (die / set -e).
_SECRETS_TMPDIR=""
_SECRETS_VAULT_TMP=""
_cleanup_secrets_temps() {
  if [ -n "${_SECRETS_TMPDIR:-}" ]; then
    rm -rf -- "$_SECRETS_TMPDIR"
  fi
  if [ -n "${_SECRETS_VAULT_TMP:-}" ]; then
    rm -f -- "$_SECRETS_VAULT_TMP"
  fi
}
trap _cleanup_secrets_temps EXIT

# Préflight bloquant des secrets requis par l'assistant (Telegram + OpenCode
# Go) : à appeler avant toute mutation. En mode « installed » (step_secrets),
# seuls les fichiers installés dans /etc/nixlab/ par deploy.sh host font foi ;
# sinon (step_all), les sources ~/.config/nixlab/ sont acceptées en priorité,
# puis /etc/nixlab/ si déjà installées. Écrit des copies normalisées LF dans
# $_SECRETS_TMPDIR (réutilisées pour construire assistant.env). Aucun secret
# n'est affiché ; échec bloquant via die.
preflight_assistant_secrets() { # [installed]
  local installed="${1:-}" tg_src oc_src tg_tmp oc_tmp
  _cleanup_secrets_temps
  _SECRETS_TMPDIR="$(mktemp -d)" || die "préflight secrets : impossible de créer un répertoire temporaire"
  chmod 700 "$_SECRETS_TMPDIR" || die "préflight secrets : impossible de protéger le répertoire temporaire"
  tg_tmp="$_SECRETS_TMPDIR/telegram.env"
  oc_tmp="$_SECRETS_TMPDIR/opencode-go.key"

  if [ "$installed" = "installed" ]; then
    tg_src="/etc/nixlab/telegram.env"
    oc_src="/etc/nixlab/opencode-go.key"
  else
    tg_src="$HOME/.config/nixlab/telegram.env"
    oc_src="$HOME/.config/nixlab/opencode-go.key"
    # Repli sur les fichiers déjà installés par un deploy.sh host précédent.
    if [ ! -s "$tg_src" ] && sudo test -s /etc/nixlab/telegram.env; then
      tg_src="/etc/nixlab/telegram.env"
    fi
    if [ ! -s "$oc_src" ] && sudo test -s /etc/nixlab/opencode-go.key; then
      oc_src="/etc/nixlab/opencode-go.key"
    fi
  fi

  if [ -s "$tg_src" ] && [ -r "$tg_src" ]; then
    sed 's/\r$//' "$tg_src" > "$tg_tmp" || die "préflight secrets : impossible de lire $tg_src"
  elif sudo test -s "$tg_src"; then
    sudo cat "$tg_src" | sed 's/\r$//' > "$tg_tmp" || die "préflight secrets : impossible de lire $tg_src"
  else
    die "préflight secrets : Telegram requis mais absent ($tg_src) — déposer secrets/telegram.env sur le poste puis relancer setup.ps1 (ou ~/.config/nixlab/telegram.env sur l'hôte puis deploy.sh host)"
  fi
  telegram_env_valid "$tg_tmp" \
    || die "préflight secrets : $tg_src invalide (TELEGRAM_BOT_TOKEN et TELEGRAM_CHAT_ID attendus exactement une fois, sans placeholder) — aucun secret affiché"

  if [ -s "$oc_src" ] && [ -r "$oc_src" ]; then
    sed 's/\r$//' "$oc_src" > "$oc_tmp" || die "préflight secrets : impossible de lire $oc_src"
  elif sudo test -s "$oc_src"; then
    sudo cat "$oc_src" | sed 's/\r$//' > "$oc_tmp" || die "préflight secrets : impossible de lire $oc_src"
  else
    die "préflight secrets : clé OpenCode Go requise mais absente ($oc_src) — déposer secrets/opencode-go.key sur le poste puis relancer setup.ps1 (ou ~/.config/nixlab/opencode-go.key sur l'hôte puis deploy.sh host)"
  fi
  opencode_key_valid "$oc_tmp" \
    || die "préflight secrets : $oc_src invalide (une seule ligne de clé attendue, sans placeholder) — aucun secret affiché"
}

install_tailscale_authkey() {
  local src="$HOME/.config/nixlab/tailscale.authkey" tmp
  if [ -s "$src" ]; then
    tmp="$(mktemp)"
    if ! sed 's/\r$//' "$src" \
      | awk '
          NF {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "")
            if (substr($0, 1, 1) == "#") next
            print
            n++
          }
          END { exit (n == 1 ? 0 : 1) }
        ' > "$tmp"; then
      rm -f "$tmp"
      die "clé Tailscale invalide dans $src : une seule ligne de clé brute (hors lignes de commentaire #) est attendue"
    fi
    if ! grep -Eq '^tskey-auth-[A-Za-z0-9_-]+$' "$tmp" || grep -Fqi 'remplacer-par' "$tmp"; then
      rm -f "$tmp"
      die "clé Tailscale invalide dans $src (format attendu : tskey-auth-…, sans placeholder)"
    fi
    sudo install -d -m 0755 /etc/nixlab
    sudo install -m 0600 "$tmp" "$TAILSCALE_AUTHKEY_FILE.tmp"
    sudo mv -f "$TAILSCALE_AUTHKEY_FILE.tmp" "$TAILSCALE_AUTHKEY_FILE"
    rm -f "$tmp"
    log "clé d'authentification Tailscale installée ($TAILSCALE_AUTHKEY_FILE, 0600)"
  elif sudo test -s "$TAILSCALE_AUTHKEY_FILE"; then
    log "clé d'authentification Tailscale déjà présente ($TAILSCALE_AUTHKEY_FILE)"
  else
    log "clé Tailscale absente : Tailscale non configuré (optionnel)"
  fi
}

warn_if_tailscale_ipv4_differs() {
  local ipv4=""
  ipv4="$(sudo tailscale ip --4 2>/dev/null | head -n1 || true)"
  if [ -z "$ipv4" ]; then
    log_warn "adresse IPv4 Tailscale introuvable (tailscale ip --4)"
  elif [ "$ipv4" = "$TAILSCALE_DESIRED_IPV4" ]; then
    log "adresse IPv4 Tailscale : $ipv4"
  else
    log_warn "adresse IPv4 Tailscale actuelle : $ipv4 (souhaitée : $TAILSCALE_DESIRED_IPV4) — l'hôte ne peut pas l'imposer ; la modifier dans la console d'administration Tailscale (modifier l'IPv4 / IP pool, beta)"
  fi
}

# Attend BackendState=Running (même sonde que tailscaled-autoconnect.service).
wait_tailscale_running() {
  local timeout="${1:-120}" waited=0 json state=""
  while [ "$waited" -lt "$timeout" ]; do
    json="$(sudo tailscale status --json --peers=false 2>/dev/null || true)"
    state="$(printf '%s\n' "$json" | jq -r '.BackendState // empty' 2>/dev/null || true)"
    if [ "$state" = "Running" ]; then
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  return 1
}

# Sans clé : succès immédiat, aucun échec (le service amont est sauté par sa
# condition). Avec clé : démarre tailscaled + tailscaled-autoconnect et attend
# Running. Retourne 1 si la connexion demandée n'aboutit pas.
connect_tailscale() {
  local timeout="${1:-120}"
  if ! sudo test -s "$TAILSCALE_AUTHKEY_FILE"; then
    log "clé Tailscale absente : pas de connexion (optionnel)"
    return 0
  fi
  require_cmd jq
  systemctl cat tailscaled-autoconnect.service >/dev/null 2>&1 \
    || { log_warn "unité tailscaled-autoconnect absente : déployer d'abord la configuration hôte (./scripts/deploy.sh host)"; return 1; }
  systemctl cat tailscaled-set.service >/dev/null 2>&1 \
    || { log_warn "unité tailscaled-set absente : déployer d'abord la configuration hôte (./scripts/deploy.sh host)"; return 1; }
  sudo systemctl start tailscaled.service \
    || { log_warn "échec du démarrage de tailscaled.service"; return 1; }
  # --no-block : la boucle notify de tailscaled-autoconnect peut durer ; c'est
  # wait_tailscale_running qui borne l'attente.
  sudo systemctl start --no-block tailscaled-autoconnect.service \
    || { log_warn "échec du démarrage de tailscaled-autoconnect.service"; return 1; }
  if wait_tailscale_running "$timeout"; then
    log "Tailscale connecté (BackendState=Running)"
    # Le nom « nixlab » est appliqué par tailscaled-set.service (extraSetFlags
    # de tailscale.nix). Le démarrer explicitement garantit qu'un appareil déjà
    # enregistré (BackendState=Running) est renommé sans attendre un reboot.
    sudo systemctl start tailscaled-set.service \
      || { log_warn "échec de tailscaled-set.service (nom Tailscale « nixlab »)"; return 1; }
    warn_if_tailscale_ipv4_differs
    return 0
  fi
  log_warn "Tailscale non connecté après ${timeout}s — voir « journalctl -u tailscaled-autoconnect -u tailscaled » et « sudo tailscale status »"
  return 1
}

# ============================================================================
step_host() {
  require_cmd nixos-rebuild
  cd "$REPO_DIR"

  # S'assurer que hardware-configuration.nix existe sur l'hôte : ce fichier est
  # géré dans /etc/nixos/hardware-configuration.nix et importé par chemin absolu
  # depuis hosts/homelab-01/configuration.nix. Il n'est JAMAIS copié dans le
  # dépôt (UUID disque réel, jamais commité) : sans lui, le nixos-rebuild
  # utiliserait un UUID stale → initrd timeout au boot.
  if [ ! -s /etc/nixos/hardware-configuration.nix ]; then
    log "génération de hardware-configuration.nix (nixos-generate-config)…"
    require_cmd nixos-generate-config
    sudo nixos-generate-config
  fi
  [ -s /etc/nixos/hardware-configuration.nix ] \
    || die "hardware-configuration.nix absent de /etc/nixos : exécuter nixos-generate-config sur l'hôte"
  log "hardware-configuration.nix présent (/etc/nixos/, importé par chemin absolu)"

  # S assurer que /etc/nix/nix.conf a les fonctionnalités expérimentales
  # (le fichier système peut avoir été régénéré sans experimental-features).
  if ! grep -q 'experimental-features' /etc/nix/nix.conf 2>/dev/null; then
    log "ajoute experimental-features à /etc/nix/nix.conf…"
    echo 'experimental-features = nix-command flakes' | sudo tee -a /etc/nix/nix.conf >/dev/null
  fi

  [[ "$NIXLAB_SSH_HOST" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
    || die "NIXLAB_SSH_HOST doit contenir l'adresse IPv4 réservée par DHCP dans .ssh/connections.conf"

  # Installer le secret avant le switch : le redémarrage de Caddy pendant
  # l activation NixOS doit déjà pouvoir lire son EnvironmentFile.
  if [ -s "$HOME/.config/nixlab/caddy.env" ]; then
    sudo install -d -m 0755 /etc/nixlab
    sudo install -m 0600 "$HOME/.config/nixlab/caddy.env" /etc/nixlab/caddy.env
    log "secret DNS Caddy installé (/etc/nixlab/caddy.env)"
  elif sudo test -s /etc/nixlab/caddy.env; then
    log "secret DNS Caddy déjà présent (/etc/nixlab/caddy.env)"
  else
    die "secret DNS Caddy absent : renseigner secrets/caddy.env sur le poste de construction et relancer setup.ps1"
  fi

  # Configuration de sauvegarde hors site (optionnelle tant que non fournie) :
  # fichier source ~/.config/nixlab/backup.conf (blocs [nom] : rclone + path +
  # day facultatif (1 par défaut), pass en clair) → /etc/nixlab/backup.conf avec les valeurs `pass`
  # obscurcies par rclone (0640 root:wheel, lisible par admin/wheel pour verify).
  # Les unités nixlab-vault-export échouent tant que ce fichier manque.
  if [ -s "$HOME/.config/nixlab/backup.conf" ]; then
    local conf_tmp line prefix value obscured
    local -a rclone_cmd
    if command -v rclone >/dev/null 2>&1; then
      rclone_cmd=(rclone)
    else
      rclone_cmd=(nix --extra-experimental-features 'nix-command flakes' shell nixpkgs#rclone -c rclone)
    fi
    conf_tmp="$(mktemp)"
    chmod 600 "$conf_tmp"
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      if [[ "$line" =~ ^([[:space:]]*pass[[:space:]]*=[[:space:]]*)(.*)$ ]] && [ -n "${BASH_REMATCH[2]}" ]; then
        prefix="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        obscured="$(printf '%s' "$value" | "${rclone_cmd[@]}" obscure -)" \
          || { rm -f "$conf_tmp"; die "échec de rclone obscure pour une ligne pass de backup.conf"; }
        printf '%s%s\n' "$prefix" "$obscured" >> "$conf_tmp"
      else
        printf '%s\n' "$line" >> "$conf_tmp"
      fi
    done < "$HOME/.config/nixlab/backup.conf"
    sudo install -d -m 0755 /etc/nixlab
    sudo install -g wheel -m 0640 "$conf_tmp" /etc/nixlab/backup.conf
    rm -f "$conf_tmp"
    log "configuration de sauvegarde installée (/etc/nixlab/backup.conf, pass obscurcis)"
  elif sudo test -s /etc/nixlab/backup.conf; then
    log "configuration de sauvegarde déjà présente (/etc/nixlab/backup.conf)"
  else
    log_warn "backup.conf absent : les exports hors site échoueront tant que ~/.config/nixlab/backup.conf n'est pas fourni"
  fi

  # Destinataire de chiffrement age : clé PUBLIQUE SSH de l'opérateur (jamais
  # dans Git). Priorité à ~/.config/nixlab/backup-recipient.pub (copiée par
  # setup.ps1), sinon NIXLAB_OPERATOR_PUBLIC_KEY_FILE (déposée dans le clone
  # par setup.ps1). Normalisation CR + validation de format.
  local recipient_src="" recipient_tmp=""
  if [ -s "$HOME/.config/nixlab/backup-recipient.pub" ]; then
    recipient_src="$HOME/.config/nixlab/backup-recipient.pub"
  elif [ -n "${NIXLAB_OPERATOR_PUBLIC_KEY_FILE:-}" ] && [ -s "$NIXLAB_OPERATOR_PUBLIC_KEY_FILE" ]; then
    recipient_src="$NIXLAB_OPERATOR_PUBLIC_KEY_FILE"
  fi
  if [ -n "$recipient_src" ]; then
    recipient_tmp="$(mktemp)"
    sed 's/\r$//' "$recipient_src" > "$recipient_tmp"
    if grep -Eq '^(ssh-ed25519|ssh-rsa) |^age1[0-9a-z]+' "$recipient_tmp"; then
      sudo install -d -m 0755 /etc/nixlab
      sudo install -m 0644 "$recipient_tmp" /etc/nixlab/age-recipient.pub
      log "destinataire age installé (/etc/nixlab/age-recipient.pub : SSH ou age1…)"
    else
      log_warn "destinataire age ignoré (clé ssh-ed25519/ssh-rsa ou age1… attendue) : $recipient_src"
    fi
    rm -f "$recipient_tmp"
  elif sudo test -s /etc/nixlab/age-recipient.pub; then
    log "destinataire age déjà présent (/etc/nixlab/age-recipient.pub)"
  else
    log_warn "clé publique SSH opérateur absente : les exports hors site échoueront tant que /etc/nixlab/age-recipient.pub n'est pas provisionné"
  fi

  # Telegram (requis pour l'assistant) : source ~/.config/nixlab/telegram.env
  # (0600, deux lignes TELEGRAM_BOT_TOKEN et TELEGRAM_CHAT_ID) → fichier
  # 0600 root:root installé atomiquement. Sans ce fichier, l'assistant ne
  # démarrera pas ; deploy.sh secrets/all le refuse en préflight.
  if [ -s "$HOME/.config/nixlab/telegram.env" ]; then
    local telegram_src="$HOME/.config/nixlab/telegram.env" telegram_tmp
    telegram_tmp="$(mktemp)" || die "impossible de créer un fichier temporaire pour telegram.env"
    chmod 600 "$telegram_tmp" || { rm -f "$telegram_tmp"; die "impossible de protéger le temporaire telegram.env"; }
    sed 's/\r$//' "$telegram_src" > "$telegram_tmp" \
      || { rm -f "$telegram_tmp"; die "impossible de lire ~/.config/nixlab/telegram.env"; }
    telegram_env_valid "$telegram_tmp" \
      || { rm -f "$telegram_tmp"; die "~/.config/nixlab/telegram.env invalide (format ou placeholder incorrect) — aucun secret affiché"; }
    sudo install -d -m 0755 /etc/nixlab
    sudo install -m 0600 -o root -g root "$telegram_tmp" /etc/nixlab/telegram.env.tmp \
      || { rm -f "$telegram_tmp"; die "impossible d'installer le fichier temporaire telegram.env"; }
    sudo mv -f /etc/nixlab/telegram.env.tmp /etc/nixlab/telegram.env \
      || { rm -f "$telegram_tmp"; die "impossible d'activer /etc/nixlab/telegram.env"; }
    rm -f "$telegram_tmp"
    log "configuration Telegram installée (/etc/nixlab/telegram.env, 0600)"
  elif sudo test -s /etc/nixlab/telegram.env; then
    log "configuration Telegram déjà présente (/etc/nixlab/telegram.env)"
  else
    log_warn "configuration Telegram absente : requise pour l'assistant — déposer secrets/telegram.env sur le poste puis relancer setup.ps1 (ou ~/.config/nixlab/telegram.env sur l'hôte)"
  fi

  # Clé OpenCode Go (assistant IA, modèle Beam Contributor) : source
  # ~/.config/nixlab/opencode-go.key, une seule ligne, installée 0600 root.
  # Requise pour l'assistant : deploy.sh secrets/all le refuse en préflight.
  if [ -s "$HOME/.config/nixlab/opencode-go.key" ]; then
    local oc_src="$HOME/.config/nixlab/opencode-go.key" oc_tmp
    oc_tmp="$(mktemp)" || die "impossible de créer un fichier temporaire pour la clé OpenCode Go"
    chmod 600 "$oc_tmp" || { rm -f "$oc_tmp"; die "impossible de protéger le temporaire OpenCode Go"; }
    sed 's/\r$//' "$oc_src" > "$oc_tmp" \
      || { rm -f "$oc_tmp"; die "impossible de lire ~/.config/nixlab/opencode-go.key"; }
    opencode_key_valid "$oc_tmp" \
      || { rm -f "$oc_tmp"; die "~/.config/nixlab/opencode-go.key invalide (une seule ligne de clé attendue, sans placeholder) — aucun secret affiché"; }
    sudo install -d -m 0755 /etc/nixlab
    sudo install -m 0600 -o root -g root "$oc_tmp" /etc/nixlab/opencode-go.key.tmp \
      || { rm -f "$oc_tmp"; die "impossible d'installer le temporaire de la clé OpenCode Go"; }
    sudo mv -f /etc/nixlab/opencode-go.key.tmp /etc/nixlab/opencode-go.key \
      || { rm -f "$oc_tmp"; die "impossible d'activer /etc/nixlab/opencode-go.key"; }
    rm -f "$oc_tmp"
    log "clé OpenCode Go installée (/etc/nixlab/opencode-go.key, 0600)"
  elif sudo test -s /etc/nixlab/opencode-go.key; then
    log "clé OpenCode Go déjà présente (/etc/nixlab/opencode-go.key)"
  else
    log_warn "clé OpenCode Go absente : requise pour l'assistant — déposer secrets/opencode-go.key sur le poste puis relancer setup.ps1 (ou ~/.config/nixlab/opencode-go.key sur l'hôte)"
  fi

  # Tailscale optionnel : la clé doit être installée avant le switch pour que
  # l'activation puisse démarrer tailscaled-autoconnect. Sans clé, on ne touche
  # à rien (le service amont est neutralisé par ConditionPathExists).
  install_tailscale_authkey

  log "nixos-rebuild switch --flake .#homelab-01 (réseau par DHCP)…"
  sudo env NIXLAB_SSH_HOST="$NIXLAB_SSH_HOST" nixos-rebuild switch --impure --flake "$REPO_DIR#homelab-01"

  if ! ip -4 -o addr show scope global | awk '{split($4, a, "/"); print a[1]}' | grep -Fxq "$NIXLAB_SSH_HOST"; then
    die "l'adresse $NIXLAB_SSH_HOST n'est pas présente localement après le switch DHCP ; vérifier la réservation DHCP"
  fi

  # Le switch ne redémarre pas forcément tailscaled (unité inchangée) : on
  # déclenche explicitement l'autoconnexion si une clé est installée. Un échec
  # ici est bloquant : la clé a été fournie, Tailscale doit être opérationnel.
  connect_tailscale 120 \
    || die "Tailscale est configuré (clé présente) mais n'est pas connecté — voir « journalctl -u tailscaled-autoconnect -u tailscaled » puis relancer « ./scripts/deploy.sh tailscale »"

  log "hôte déployé."
}

# ============================================================================
# Active ou renouvelle Tailscale sans reconstruire la configuration NixOS :
# la configuration hôte (module tailscale.nix) doit déjà avoir été déployée.
step_tailscale() {
  install_tailscale_authkey
  sudo test -s "$TAILSCALE_AUTHKEY_FILE" \
    || die "aucune clé Tailscale : déposer ~/.config/nixlab/tailscale.authkey (0600, une ligne tskey-auth-…) sur l'hôte puis relancer deploy.sh tailscale"
  connect_tailscale 120 \
    || die "Tailscale n'est pas connecté — voir « journalctl -u tailscaled-autoconnect -u tailscaled » ; si l'unité est absente, déployer d'abord la configuration hôte (deploy.sh host)"
  log "Tailscale connecté."
}

# ============================================================================
step_image() {
  "$REPO_DIR/scripts/build-image.sh"
}

# ============================================================================
step_instances() {
  require_cmd incus
  require_cmd jq

  # --- Volume persistant shared pour Vaultwarden ---
  log "volume $VOLUME_NAME…"
  if ! incus storage volume show "$POOL" "$VOLUME_NAME" >/dev/null 2>&1; then
    incus storage volume create "$POOL" "$VOLUME_NAME"
  else
    log "volume $VOLUME_NAME déjà présent"
  fi

  ensure_instance_running() { # ensure_instance_running <nom>
    local name="$1" status
    status="$(incus list "$name" --format json | jq -r '.[0].status // empty')"
    if [ "$status" = "Running" ]; then
      log "instance $name déjà démarrée"
      return 0
    fi
    if incus info "$name" >/dev/null 2>&1; then
      log "démarrage de l instance existante $name…"
      incus start "$name"
      return 0
    fi
    log "création de $name depuis $IMAGE_ALIAS…"
    # L image embarque déjà « /nix-path-registration » à la racine du
    # conteneur :register-nix-paths.service (activé par le module
    # container-base) exécute « nix-store --load-db » au premier boot, ce qui
    # valide la clôture complète. Aucun transfert de NAR n est donc nécessaire.
    incus launch "$IMAGE_ALIAS" "$name"
  }

  # Vaultwarden : données sur volume partagé.
  ensure_instance_running "$VAULT_INSTANCE"
  wait_instance "$VAULT_INSTANCE"

  # --- Volume Vaultwarden monté dans vault-01 ---
  log "montage du volume $VOLUME_NAME dans $VAULT_INSTANCE…"
  if ! incus config device show "$VAULT_INSTANCE" 2>/dev/null | grep -q '^data:'; then
    incus stop "$VAULT_INSTANCE"
    sleep 2
    incus config device add "$VAULT_INSTANCE" data disk \
      "pool=$POOL" source="$VOLUME_NAME" path="/var/lib/vaultwarden"
    incus start "$VAULT_INSTANCE"
    wait_instance "$VAULT_INSTANCE"
  else
    log "device data déjà monté ; aucun redémarrage nécessaire"
  fi

  log "instance créée. IP :"
  log "  $VAULT_INSTANCE = $(require_instance_ip "$VAULT_INSTANCE")"

  # --- Instance de l'assistant IA : DSH + Telegram ---
  ensure_instance_running "$ASSISTANT_INSTANCE"
  wait_instance "$ASSISTANT_INSTANCE"
  # Le conteneur assistant lit l'archive sous un UID décalé : dossiers 2775
  # et faits 0644 (données non secrètes). Corrige aussi les faits existants.
  if [ -d "$EVENTS_DIR" ]; then
    sudo find "$EVENTS_DIR" -type d -exec chmod 2775 {} +
    sudo find "$EVENTS_DIR" -type f -exec chmod 0644 {} +
    log "journal d'événements lisible par l'assistant (dossiers 2775, fichiers 0644)"
  fi
  # Le journal d'événements est monté en lecture seule dans l'assistant ;
  # les fichiers sont 0644 et les dossiers 2775 pour rester lisibles malgré
  # le décalage d'UID du conteneur non privilégié.
  if ! incus config device show "$ASSISTANT_INSTANCE" 2>/dev/null | grep -q '^events:'; then
    incus stop "$ASSISTANT_INSTANCE"
    sleep 2
    incus config device add "$ASSISTANT_INSTANCE" events disk \
      source="$EVENTS_DIR" path="$EVENTS_DIR" readonly=true
    incus start "$ASSISTANT_INSTANCE"
    wait_instance "$ASSISTANT_INSTANCE"
  else
    log "montage lecture seule du journal d'événements déjà en place sur $ASSISTANT_INSTANCE"
  fi
  # Limites modestes : Node/DSH et l'installation npm initiale.
  incus config set "$ASSISTANT_INSTANCE" limits.memory 1GiB >/dev/null 2>&1 || true
  incus config set "$ASSISTANT_INSTANCE" limits.cpu 1 >/dev/null 2>&1 || true
  log "assistant créé. IP :"
  log "  $ASSISTANT_INSTANCE = $(require_instance_ip "$ASSISTANT_INSTANCE")"
}

# ============================================================================
step_configs() {
  require_cmd jq
  cd "$REPO_DIR"

  [ -r "$NIXLAB_AUTHORIZED_KEYS_FILE" ] || die "fichier de clés publiques absent sur l'hôte : exécuter scripts/bootstrap-host.sh"
  [ -r "$NIXLAB_CONTAINER_SSH_KEY_FILE" ] || die "clé privée SSH absente sur l'hôte : exécuter scripts/bootstrap-host.sh"
  chmod 600 "$NIXLAB_CONTAINER_SSH_KEY_FILE"
  # NIX_SSHOPTS configure ssh sans ajouter d'option non reconnue à l'URI Nix.
  export NIX_SSHOPTS="-i $NIXLAB_CONTAINER_SSH_KEY_FILE -p $NIXLAB_CONTAINER_SSH_PORT"

  deploy_one() { # deploy_one <flakename> <instance> <ip>
    local flake="$1" inst="$2" ip="$3"
    [ -n "$ip" ] || die "pas d IP pour $inst — instance démarrée ?"
    log "build du toplevel $flake…"
    NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE="$NIXLAB_AUTHORIZED_KEYS_FILE" \
      nix build --impure --print-build-logs ".#nixosConfigurations.$flake.config.system.build.toplevel"
    local toplevel
    toplevel="$(readlink -f result)"
    log "copie de la clôture vers $inst ($ip)…"
    # Known_hosts : ajouter l hôte s il est inconnu (première fois).
    if ! ssh-keygen -F "[$ip]:$NIXLAB_CONTAINER_SSH_PORT" >/dev/null 2>&1; then
      ssh-keyscan -p "$NIXLAB_CONTAINER_SSH_PORT" -H "$ip" >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
    fi
    # Copie via l'utilisateur admin (ADMIN_USER, dérivé de nixlab.adminUser) :
    # l'accès SSH root est retiré des conteneurs, admin garde ses clés et
    # figure dans trusted-users. NIX_SSHOPTS fournit la clé et le port.
    nix copy --to "ssh://${ADMIN_USER}@$ip" "$toplevel"

    # Enregistre le toplevel comme nouvelle génération NixOS du profil du
    # conteneur (nixos-rebuild n'est pas utilisé ici) : cleanup.sh conserve
    # toujours la génération courante et la précédente pour le rollback.
    incus exec "$inst" -- env \
      PATH="$(dirname "$(command -v nix)"):$PATH" \
      nix-env --profile /nix/var/nix/profiles/system --set "$toplevel"

    log "bascule de $inst vers la nouvelle configuration…"
    # NIXOS_NO_CHECK évite les contrôles de version inutiles en conteneur.
    incus exec "$inst" -- env \
      PATH="$(dirname "$(command -v nix)"):$PATH" \
      NIXOS_NO_CHECK=1 \
      "$toplevel/bin/switch-to-configuration" switch
  }

  local vault_ip
  vault_ip="$(require_instance_ip "$VAULT_INSTANCE")"

  deploy_one vault-01  "$VAULT_INSTANCE" "$vault_ip"

  if incus info "$ASSISTANT_INSTANCE" >/dev/null 2>&1; then
    local assistant_ip
    assistant_ip="$(require_instance_ip "$ASSISTANT_INSTANCE")"
    deploy_one assistant-01 "$ASSISTANT_INSTANCE" "$assistant_ip"
    # Redémarre explicitement le service : les modèles DSH et les instructions
    # (/etc/nixlab/assistant/) sont relus au démarrage, même si l'unité
    # systemd elle-même n'a pas changé.
    incus exec "$ASSISTANT_INSTANCE" -- systemctl restart nixlab-assistant.service \
      || die "redémarrage de nixlab-assistant.service échoué après déploiement"
    log "assistant redémarré (modèles et instructions DSH rechargés)"
  else
    log_warn "instance $ASSISTANT_INSTANCE absente : assistant non déployé (exécuter deploy.sh instances)"
  fi

  log "configs déployées."
}

# ============================================================================
step_secrets() {
  require_cmd incus

  # Préflight bloquant des secrets requis par l'assistant AVANT toute mutation
  # (génération/push du secret Vaultwarden, redémarrage de conteneur) :
  # Telegram et OpenCode Go doivent être installés dans /etc/nixlab/ (par
  # deploy.sh host) et valides. Les copies normalisées LF servent ensuite à
  # construire assistant.env ; aucun secret n'est affiché.
  preflight_assistant_secrets installed
  local tg_tmp="$_SECRETS_TMPDIR/telegram.env"
  local oc_tmp="$_SECRETS_TMPDIR/opencode-go.key"

  local secret_dir="${XDG_CONFIG_HOME:-$HOME/.config}/nixlab"
  local secret_file="$secret_dir/vaultwarden.env"
  mkdir -p "$secret_dir"
  chmod 700 "$secret_dir"

  if [ ! -e "$secret_file" ]; then
    log "génère un ADMIN_TOKEN aléatoire sur l hôte…"
    local token
    _SECRETS_VAULT_TMP="$(mktemp "$secret_dir/.vaultwarden.env.XXXXXX")"
    token="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
    printf 'ADMIN_TOKEN=%s\n' "$token" > "$_SECRETS_VAULT_TMP"
    chmod 600 "$_SECRETS_VAULT_TMP"
    mv "$_SECRETS_VAULT_TMP" "$secret_file"
    _SECRETS_VAULT_TMP=""
  fi
  [ -f "$secret_file" ] && [ -s "$secret_file" ] \
    || die "fichier secret absent ou vide : $secret_file"
  grep -Eq '^ADMIN_TOKEN=[^[:space:]]+$' "$secret_file" \
    || die "fichier secret invalide : $secret_file (ADMIN_TOKEN attendu)"
  chmod 600 "$secret_file"

  log "distribue le secret depuis le fichier privé de l hôte vers $VAULT_INSTANCE…"
  incus file push "$secret_file" "$VAULT_INSTANCE/etc/nixlab/vaultwarden.env" \
    --create-dirs --mode 0600 --uid 0 --gid 0

  log "redémarre $VAULT_INSTANCE pour prendre le secret…"
  incus restart "$VAULT_INSTANCE"
  wait_instance "$VAULT_INSTANCE"
  log "secret distribué."

  # --- Assistant : réunit le bot Telegram et la clé OpenCode Go (validés
  # ci-dessus) dans /etc/nixlab/assistant.env (0600 root) dans l'instance.
  if incus info "$ASSISTANT_INSTANCE" >/dev/null 2>&1; then
    local assistant_tmp="$_SECRETS_TMPDIR/assistant.env"
    local assistant_token assistant_chat assistant_oc
    assistant_token="$(sed -n 's/^TELEGRAM_BOT_TOKEN=//p' "$tg_tmp" | head -n 1)"
    assistant_chat="$(sed -n 's/^TELEGRAM_CHAT_ID=//p' "$tg_tmp" | head -n 1)"
    assistant_oc="$(tr -d '\r\n' < "$oc_tmp")"
    [[ "$assistant_token" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] \
      || die "TELEGRAM_BOT_TOKEN invalide dans /etc/nixlab/telegram.env — aucun secret affiché"
    [[ "$assistant_chat" =~ ^-?[0-9]+$ ]] \
      || die "TELEGRAM_CHAT_ID invalide dans /etc/nixlab/telegram.env — aucun secret affiché"
    [[ "$assistant_oc" =~ ^[A-Za-z0-9._-]{16,}$ ]] \
      || die "clé OpenCode Go invalide dans /etc/nixlab/opencode-go.key — aucun secret affiché"
    {
      printf 'TELEGRAM_BOT_TOKEN=%s\n' "$assistant_token"
      printf 'TELEGRAM_CHAT_ID=%s\n' "$assistant_chat"
      printf 'OPENCODE_GO_API_KEY=%s\n' "$assistant_oc"
    } > "$assistant_tmp" || die "impossible d'écrire assistant.env"
    incus file push "$assistant_tmp" "$ASSISTANT_INSTANCE/etc/nixlab/assistant.env" \
      --create-dirs --mode 0600 --uid 0 --gid 0 \
      || die "impossible de pousser /etc/nixlab/assistant.env dans $ASSISTANT_INSTANCE"
    # Redémarre le service s'il est déjà déployé (rotation de secret) ; sans
    # unité, le premier `configs` le démarrera.
    incus exec "$ASSISTANT_INSTANCE" -- systemctl restart nixlab-assistant.service >/dev/null 2>&1 || true
    log "secrets de l'assistant distribués ($ASSISTANT_INSTANCE/etc/nixlab/assistant.env, 0600)"
  else
    log_warn "instance $ASSISTANT_INSTANCE absente : secrets assistant non distribués (exécuter deploy.sh instances)"
  fi
}

# ============================================================================
step_verify() {
  health_require_tools
  # Sérialise les sondes avec nixlab-health (léger/approfondi) et protège
  # health-state.env de toute écriture concurrente. verify attend jusqu'à
  # NIXLAB_HEALTH_VERIFY_LOCK_WAIT (30 s par défaut) puis échoue clairement.
  if ! health_lock_acquire "$NIXLAB_HEALTH_VERIFY_LOCK_WAIT"; then
    die "un autre contrôle de santé est en cours (verrou $NIXLAB_HEALTH_LOCK_FILE occupé après ${NIXLAB_HEALTH_VERIFY_LOCK_WAIT}s) — réessayer à sa fin (journalctl -u nixlab-health -u nixlab-health-deep)"
  fi
  log "état des instances :"
  incus list

  # Assistant IA d'abord : l'installation DSH au premier démarrage (npm) peut
  # prendre quelques minutes. Type=simple étant « active » dès le spawn, on
  # exige aussi le marqueur state/ready (PID du service, écrit après DSH et
  # l'initialisation de l'état) avant health_check_services, qui contrôle aussi
  # ce service. Le journal monté en lecture seule est vérifié au passage.
  log "vérifie l'assistant $ASSISTANT_INSTANCE…"
  incus info "$ASSISTANT_INSTANCE" >/dev/null 2>&1 \
    || die "instance $ASSISTANT_INSTANCE absente (exécuter deploy.sh instances puis configs)"
  local assistant_waited=0 assistant_active=0 assistant_pid ready_pid
  while [ "$assistant_waited" -lt 420 ]; do
    if incus exec "$ASSISTANT_INSTANCE" -- systemctl is-active --quiet nixlab-assistant.service 2>/dev/null; then
      assistant_pid="$(incus exec "$ASSISTANT_INSTANCE" -- systemctl show -p MainPID --value nixlab-assistant.service 2>/dev/null | tr -d '[:space:]' || true)"
      ready_pid="$(incus exec "$ASSISTANT_INSTANCE" -- cat /var/lib/nixlab-assistant/state/ready 2>/dev/null | tr -d '[:space:]' || true)"
      if [ -n "$assistant_pid" ] && [ "$assistant_pid" != "0" ] \
        && [ "$ready_pid" = "$assistant_pid" ]; then
        assistant_active=1
        break
      fi
    fi
    sleep 3
    assistant_waited=$((assistant_waited + 3))
  done
  [ "$assistant_active" -eq 1 ] \
    || die "nixlab-assistant.service n'est pas prêt dans $ASSISTANT_INSTANCE après ${assistant_waited}s (service actif et marqueur /var/lib/nixlab-assistant/state/ready au PID courant attendus) — voir « incus exec $ASSISTANT_INSTANCE -- journalctl -u nixlab-assistant -n 80 »"
  local events_archive="${EVENTS_DIR}/archive"
  incus exec "$ASSISTANT_INSTANCE" -- bash -c 'test -r "$1"' _ "$events_archive" >/dev/null 2>&1 \
    || die "l'archive $events_archive n'est pas lisible dans $ASSISTANT_INSTANCE (montage ou permissions)"
  local assistant_ro
  assistant_ro="$(incus config device get "$ASSISTANT_INSTANCE" events readonly 2>/dev/null || true)"
  [ "$assistant_ro" = "true" ] \
    || die "le montage events de $ASSISTANT_INSTANCE n'est pas en lecture seule (readonly=$assistant_ro)"
  log "assistant prêt (DSH installé, état initialisé), journal d'événements lisible et monté en lecture seule"

  # Services (instance, Vaultwarden, Caddy, Tailscale si configuré, et
  # nixlab-assistant.service après fusion du lot 2).
  health_check_services
  # Tailscale optionnel : l'adresse IPv4 souhaitée n'est pas imposable depuis
  # l'hôte ; on avertit si elle diffère (le contrôle de connexion est bloquant
  # dans health_check_services dès qu'une clé est installée).
  if sudo test -s "$TAILSCALE_AUTHKEY_FILE"; then
    warn_if_tailscale_ipv4_differs
  fi

  # Exposition Incus : incusd limité au loopback + refus 403 depuis le bridge.
  health_check_incus_exposure
  # Endpoints locaux/publics (TLS validé), sonde /alive, redirection 301 et
  # destination, test négatif :8222, expiration des certificats publics.
  health_check_endpoints
  # Capacité du système de fichiers hôte et du pool Incus (seuils nixlab.health).
  health_check_capacity
  # Tâches planifiées : minuteries actives, déclenchements récents et watchdog.
  health_check_scheduled_tasks 0
  # Fraîcheur et absence prolongée des sauvegardes (grâce persistée).
  health_check_backup_freshness
  health_lock_release

  log "snapshots locaux (informations) :"
  incus storage volume snapshot list "$POOL" "$VOLUME_NAME" 2>/dev/null || true

  log "vérification terminée."
}

# ============================================================================
# Ordre documenté (en-tête de ce fichier, AGENTS.md) : les secrets sont
# poussés AVANT le premier switch — le service Vaultwarden exige
# /etc/nixlab/vaultwarden.env (EnvironmentFile sans « - » : absence = échec
# au démarrage). Le secret est généré et conservé dans ~/.config/nixlab/ sur l hôte.
step_all() {
  [ -n "$NIXLAB_SSH_HOST" ] || die "NIXLAB_SSH_HOST est absent de .ssh/connections.conf"
  # Préflight bloquant des secrets requis par l'assistant AVANT toute mutation
  # (step_host inclus) : évite de découvrir leur absence après image/instances.
  preflight_assistant_secrets
  step_host
  step_image
  step_instances
  step_secrets
  step_configs
  step_verify
}

usage() {
  cat <<'USAGE'
Usage : scripts/deploy.sh <étape>

  host        nixos-rebuild switch de homelab-01
  image       construit et importe l image nixlab-nixos
  instances   crée vault-01 + volume Vaultwarden
  secrets     génère/distribue les secrets chiffrés
  configs     déploie les toplevels dans les instances
  tailscale   installe la clé Tailscale si fournie et connecte l'hôte (sans rebuild)
  verify      vérifie le bout en bout (positif + négatif)
  all         enchaîne toutes les étapes (installation / déploiement complet)

Pour un changement applicatif courant, lancer plutôt :
  scripts/deploy.sh configs
USAGE
}

# --- Dispatch ---
case "$STEP" in
  host)      step_host ;;
  image)     step_image ;;
  instances) step_instances ;;
  configs)   step_configs ;;
  secrets)   step_secrets ;;
  tailscale) step_tailscale ;;
  verify)    step_verify ;;
  all)       step_all ;;
  help|-h|--help) usage ;;
  *)
    usage >&2
    printf 'deploy: étape inconnue : %s (voir --help)\n' "$STEP" >&2
    exit 2
    ;;
esac
