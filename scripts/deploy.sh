#!/usr/bin/env bash
# Déploiement du lab NixLab, étape par étape.
#
# Usage : scripts/deploy.sh <étape>
#   host        : nixos-rebuild switch de la configuration hôte (homelab-01)
#   image       : voir scripts/build-image.sh
#   instances   : crée les volumes/instances caddy-01 & vault-01 depuis l image
#   secrets     : génère/distribue les secrets chiffrés (vaultwarden.env)
#   configs     : déploie les toplevels caddy-01/vault-01 dans les instances
#   check       : redémarre les instances et vérifie le bout en bout
#   all         : host + image + instances + secrets + configs + verify
#
# Chaque étape est idempotente et peut être rejouée indépendamment.
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

log() { printf '[deploy:%s] %s\n' "${STEP:-?}" "$*"; }
die() { printf '[deploy] ERREUR : %s\n' "$*" >&2; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "commande « $1 » introuvable (installer via nix/environment)"
}

incus_instance_ip() { # incus_instance_ip <nom>  -> première IP, sinon vide
  # Recherche récursive des adresses IPv4 globales dans le JSON d'incus,
  # peu importe la version (state.network variable selon les versions).
  incus list "$1" --format json 2>/dev/null \
    | jq -r '
        [ .. | objects | .addresses? // empty | .[]?
          | select(.family? == "inet" and (.scope? // "global") == "global")
          | .address ]
        | .[0] // empty' 2>/dev/null || true
}

wait_instance() { # wait_instance <nom> [timeout_s]
  local name="$1" timeout="${2:-120}" waited=0
  log "attente que $name réponde (max ${timeout}s)…"
  while [ "$waited" -lt "$timeout" ]; do
    if incus exec "$name" -- /bin/true >/dev/null 2>&1; then
      log "$name répond"
      return 0
    fi
    sleep 3
    waited=$((waited + 3))
  done
  die "$name ne répond pas après ${timeout}s — voir « incus info $name » et « incus console $name »"
}

# ============================================================================
step_host() {
  require_cmd nixos-rebuild
  cd "$REPO_DIR"

  # S assurer que /etc/nix/nix.conf a les fonctionnalités expérimentales
  # (le fichier système peut avoir été régénéré sans experimental-features).
  if ! grep -q 'experimental-features' /etc/nix/nix.conf 2>/dev/null; then
    log "ajoute experimental-features à /etc/nix/nix.conf…"
    echo 'experimental-features = nix-command flakes' | sudo tee -a /etc/nix/nix.conf >/dev/null
  fi

  log "nixos-rebuild switch --flake .#homelab-01…"
  sudo -E nixos-rebuild switch --flake "$REPO_DIR#homelab-01"

  log "idempotence : second switch (doit être sans changement)…"
  sudo -E nixos-rebuild switch --flake "$REPO_DIR#homelab-01"
  log "hôte déployé."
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

  create_instance() { # create_instance <nom> <profil>
    local name="$1"
    if incus info "$name" >/dev/null 2>&1; then
      log "instance $name déjà existante"
      return 0
    fi
    log "création de $name depuis $IMAGE_ALIAS…"
    incus launch "$IMAGE_ALIAS" "$name"
    # Premier démarrage : pousser le NAR de référence AVANT le start
    # (register-nix-paths lit /nix-path-registration au boot).
    local reg="$REPO_DIR/.store-reg.nar"
    if [ -f "$reg" ]; then
      log "pousse /nix-path-registration dans $name avant démarrage…"
      incus file push "$reg" "$name/nix-path-registration" --create-dirs --mode 0644
    else
      log "⚠ $reg absent : l enregistrement du store échouera au premier boot"
    fi
    incus start "$name"
  }

  # Caddy : proxy ; Vaultwarden : données sur volume partagé.
  create_instance "$CADDY_INSTANCE"
  create_instance "$VAULT_INSTANCE"

  wait_instance "$CADDY_INSTANCE"
  wait_instance "$VAULT_INSTANCE"

  # --- Devices proxy de Caddy (幂等 : on vérifie d abord) ---
  log "devices proxy de $CADDY_INSTANCE…"
  if ! incus config device show "$CADDY_INSTANCE" 2>/dev/null | grep -q '^web80:'; then
    incus config device add "$CADDY_INSTANCE" web80 proxy \
      listen="tcp:0.0.0.0:80" connect="tcp:$CADDY_IP:80"
  else
    log "proxy web80 déjà configuré"
  fi
  if ! incus config device show "$CADDY_INSTANCE" 2>/dev/null | grep -q '^web443:'; then
    incus config device add "$CADDY_INSTANCE" web443 proxy \
      listen="tcp:0.0.0.0:443" connect="tcp:$CADDY_IP:443"
  else
    log "proxy web443 déjà configuré"
  fi

  # --- Volume Vaultwarden monté dans vault-01 ---
  log "montage du volume $VOLUME_NAME dans $VAULT_INSTANCE…"
  incus stop "$VAULT_INSTANCE" || true
  sleep 2
  if ! incus config device show "$VAULT_INSTANCE" 2>/dev/null | grep -q '^data:'; then
    incus config device add "$VAULT_INSTANCE" data disk \
      "pool=$POOL" source="$VOLUME_NAME" path="/var/lib/vaultwarden"
  else
    log "device data déjà monté"
  fi
  incus start "$VAULT_INSTANCE"
  wait_instance "$VAULT_INSTANCE"

  log "instances créées. IPs :"
  log "  $CADDY_INSTANCE = $(incus_instance_ip "$CADDY_INSTANCE")"
  log "  $VAULT_INSTANCE = $(incus_instance_ip "$VAULT_INSTANCE")"
}

# ============================================================================
step_configs() {
  require_cmd jq
  cd "$REPO_DIR"

  deploy_one() { # deploy_one <flakename> <instance> <ip>
    local flake="$1" inst="$2" ip="$3"
    [ -n "$ip" ] || die "pas d IP pour $inst — instance démarrée ?"
    log "build du toplevel $flake…"
    nix build --print-build-logs ".#nixosConfigurations.$flake.config.system.build.toplevel"
    local toplevel
    toplevel="$(readlink -f result)"
    log "copie de la clôture vers $inst ($ip)…"
    # Known_hosts : ajouter l hôte s il est inconnu (première fois).
    if ! ssh-keygen -F "$ip" >/dev/null 2>&1; then
      ssh-keyscan -H "$ip" >> "$HOME/.ssh/known_hosts" 2>/dev/null || true
    fi
    nix copy --to "ssh://root@$ip?identity-file=$HOME/.ssh/id_ed25519" "$toplevel"

    log "bascule de $inst vers la nouvelle configuration…"
    local nix_bin
    nix_bin="$(nix build --print-build-logs --no-link --print-out-paths nixpkgs#nix || true)"
    # NIXOS_NO_CHECK évite les contrôles de version inutiles en conteneur.
    incus exec "$inst" -- env \
      PATH="$(dirname "$(command -v nix)"):$PATH" \
      NIXOS_NO_CHECK=1 \
      "$toplevel/bin/switch-to-configuration" switch
  }

  local caddy_ip vault_ip
  caddy_ip="$(incus_instance_ip "$CADDY_INSTANCE")"
  vault_ip="$(incus_instance_ip "$VAULT_INSTANCE")"

  deploy_one caddy-01  "$CADDY_INSTANCE" "$caddy_ip"
  deploy_one vault-01  "$VAULT_INSTANCE" "$vault_ip"

  log "configs déployées."
}

# ============================================================================
step_secrets() {
  require_cmd sops
  require_cmd age
  cd "$REPO_DIR"

  local secret_file="$REPO_DIR/secrets/vaultwarden.age"
  mkdir -p "$REPO_DIR/secrets"

  if [ ! -f "$secret_file" ]; then
    log "génère un ADMIN_TOKEN aléatoire et le chiffre (SOPS+age)…"
    local tmp plaintext token
    tmp="$(mktemp)"
    # Token admin Vaultwarden : 24 octets aléatoires en hex.
    token="$(od -An -tx1 -N24 /dev/urandom | tr -d ' \n')"
    printf 'ADMIN_TOKEN=%s\n' "$token" > "$tmp"
    SOPS_AGE_KEY_FILE="$AGE_KEYFILE" sops --encrypt "$tmp" > "$secret_file"
    rm -f "$tmp"
    chmod 600 "$secret_file"
    log "secret chiffré écrit : $secret_file"
  else
    log "secret déjà présent : $secret_file"
  fi

  log "distribue le secret vers $VAULT_INSTANCE…"
  local plain vault_ip
  plain="$(mktemp)"
  trap 'rm -f "$plain"' RETURN
  SOPS_AGE_KEY_FILE="$AGE_KEYFILE" sops --decrypt "$secret_file" > "$plain"

  vault_ip="$(incus_instance_ip "$VAULT_INSTANCE")"
  [ -n "$vault_ip" ] || die "pas d IP pour $VAULT_INSTANCE"

  incus file push "$plain" "$VAULT_INSTANCE/etc/nixlab/vaultwarden.env" \
    --create-dirs --mode 0600 --uid 0 --gid 0

  log "redémarre $VAULT_INSTANCE pour prendre le secret…"
  incus restart "$VAULT_INSTANCE"
  wait_instance "$VAULT_INSTANCE"
  log "secrets déployés."
}

# ============================================================================
step_verify() {
  require_cmd curl
  require_cmd jq

  log "état des instances :"
  incus list

  log "services dans les instances :"
  for inst in "$CADDY_INSTANCE" "$VAULT_INSTANCE"; do
    printf '--- %s ---\n' "$inst"
    incus exec "$inst" -- systemctl is-system-running 2>/dev/null || true
    incus exec "$inst" -- systemctl is-active caddy vaultwarden 2>/dev/null || true
  done

  # Vaultwarden accessible directement sur son IP de bridge.
  log "curl http://$VAULT_IP:$VAULTWARDEN_PORT/ (attendu : 200)…"
  curl -fsS --max-time 10 "http://$VAULT_IP:$VAULTWARDEN_PORT/" >/dev/null \
    && log "Vaultwarden OK ($VAULT_IP)" \
    || die "Vaultwarden inaccessible sur $VAULT_IP:$VAULTWARDEN_PORT"

  # Caddy expose Vaultwarden sur le port 80 de l hôte.
  log "curl http://$HOST_LAN_IP/ via Caddy (attendu : 200)…"
  curl -fsS --max-time 10 "http://$HOST_LAN_IP/" >/dev/null \
    && log "Caddy OK ($HOST_LAN_IP)" \
    || die "Caddy inaccessible sur $HOST_LAN_IP"

  # NÉGATIF : le port 8222 ne doit PAS être exposé sur l hôte.
  log "vérif négative : $HOST_LAN_IP:8222 doit être refusé…"
  if curl -fsS --max-time 5 "http://$HOST_LAN_IP:$VAULTWARDEN_PORT/" >/dev/null 2>&1; then
    die "FAILLE : le port $VAULTWARDEN_PORT est exposé sur l hôte !"
  else
    log "OK : port $VAULTWARDEN_PORT non exposé sur l hôte"
  fi

  log "vérification terminée."
}

# ============================================================================
step_all() {
  step_host
  step_image
  step_instances
  step_configs
  step_secrets
  step_verify
}

# --- Dispatch ---
STEP="${1:-help}"
case "$STEP" in
  host)      step_host ;;
  image)     step_image ;;
  instances) step_instances ;;
  configs)   step_configs ;;
  secrets)   step_secrets ;;
  verify)    step_verify ;;
  all)       step_all ;;
  help|*)
    cat <<'USAGE'
Usage : scripts/deploy.sh <étape>

  host        nixos-rebuild switch de homelab-01
  image       construit et importe l image nixlab-nixos
  instances   crée caddy-01 & vault-01 + volume Vaultwarden
  secrets     génère/distribue les secrets chiffrés
  configs     déploie les toplevels dans les instances
  verify      vérifie le bout en bout (positif + négatif)
  all         enchaîne toutes les étapes
USAGE
    ;;
esac
