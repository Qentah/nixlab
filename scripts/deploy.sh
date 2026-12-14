#!/usr/bin/env bash
# Déploiement du lab NixLab, étape par étape.
#
# Usage : scripts/deploy.sh <étape>
#   host        : nixos-rebuild switch de la configuration hôte (homelab-01)
#   image       : voir scripts/build-image.sh
#   instances   : crée le volume/instance vault-01 depuis l image
#   secrets     : génère/distribue les secrets chiffrés (vaultwarden.env)
#   configs     : déploie le toplevel vault-01 dans l instance
#   verify      : vérifie le bout en bout (positif + négatif)
#   all         : host + image + instances + secrets + configs + verify
#
# Chaque étape est idempotente et peut être rejouée indépendamment.
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

STEP="${1:-help}"
LOG_PREFIX="deploy:${STEP}"
# Helpers partagés (log, die, require_cmd, instance_ready, wait_instance,
# incus_instance_ip…) : scripts/lib.sh.
. "${_SCRIPTS_DIR}/lib.sh"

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
  sudo -H -E nixos-rebuild switch --flake "$REPO_DIR#homelab-01"

  log "idempotence : second switch (doit être sans changement)…"
  sudo -H -E nixos-rebuild switch --flake "$REPO_DIR#homelab-01"

  # Distribution du token Infomaniak (fichier non suivi) vers /etc/nixlab/caddy.env
  # pour services.caddy.environmentFile (challenge DNS-01). Jamais dans le store.
  if [ -f "$REPO_DIR/secrets/caddy.env" ]; then
    sudo mkdir -p /etc/nixlab
    sudo install -m 0600 "$REPO_DIR/secrets/caddy.env" /etc/nixlab/caddy.env
    log "token Infomaniak distribué (/etc/nixlab/caddy.env)"
  else
    log "WARN : secrets/caddy.env absent — Caddy DNS-01 échouera"
  fi

  # Distribution de la config rclone (credentials Freebox + kDrive via WebDAV).
  # Jamais dans le store Nix ; fichier non suivi distribué à l'exécution.
  if [ -f "$REPO_DIR/secrets/rclone.conf" ]; then
    sudo mkdir -p /etc/nixlab
    sudo install -m 0640 -g wheel "$REPO_DIR/secrets/rclone.conf" /etc/nixlab/rclone.conf
    log "config rclone distribuée (/etc/nixlab/rclone.conf)"
  else
    log "WARN : secrets/rclone.conf absent — les backups distants échoueront"
  fi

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
    # L image embarque déjà « /nix-path-registration » à la racine du
    # conteneur :register-nix-paths.service (activé par le module
    # container-base) exécute « nix-store --load-db » au premier boot, ce qui
    # valide la clôture complète. Aucun transfert de NAR n est donc nécessaire.
    incus launch "$IMAGE_ALIAS" "$name"
    incus start "$name"
  }

  # Vaultwarden : données sur volume partagé.
  create_instance "$VAULT_INSTANCE"
  wait_instance "$VAULT_INSTANCE"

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

  log "instance créée. IP :"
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
    # Pas de « ?identity-file=… » dans l URI : ce n est pas un réglage nix
    # (warning « unknown setting »). ssh prend la clé par défaut
    # ~/.ssh/id_ed25519 (générée par bootstrap-host.sh, autorisée pour root
    # par container-base).
    nix copy --to "ssh://root@$ip" "$toplevel"

    log "bascule de $inst vers la nouvelle configuration…"
    # NIXOS_NO_CHECK évite les contrôles de version inutiles en conteneur.
    incus exec "$inst" -- env \
      PATH="$(dirname "$(command -v nix)"):$PATH" \
      NIXOS_NO_CHECK=1 \
      "$toplevel/bin/switch-to-configuration" switch
  }

  local vault_ip
  vault_ip="$(incus_instance_ip "$VAULT_INSTANCE")"

  # Snapshot de sécurité avant tout déploiement de configuration : permet
  # de revenir à l'état précédent en cas d'échec de la bascule.
  if incus info "$VAULT_INSTANCE" >/dev/null 2>&1; then
    local snap_name="pre-deploy-$(date +%Y%m%d-%H%M%S)"
    log "snapshot de sécurité $snap_name sur $VAULT_INSTANCE…"
    incus snapshot create "$VAULT_INSTANCE" "$snap_name"
    log "snapshot créé : $snap_name"
  else
    log "instance $VAULT_INSTANCE absente — pas de snapshot (premier déploiement)"
  fi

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

  # Snapshot de sécurité avant le redémarrage lié à la distribution du secret.
  if incus info "$VAULT_INSTANCE" >/dev/null 2>&1; then
    local snap_name="pre-secrets-$(date +%Y%m%d-%H%M%S)"
    log "snapshot de sécurité $snap_name sur $VAULT_INSTANCE…"
    incus snapshot create "$VAULT_INSTANCE" "$snap_name"
    log "snapshot créé : $snap_name"
  fi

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
  for inst in "$VAULT_INSTANCE"; do
    printf '%s\n' "--- $inst ---"
    incus exec "$inst" -- systemctl is-system-running 2>/dev/null || true
    incus exec "$inst" -- systemctl is-active vaultwarden 2>/dev/null || true
  done

  log "service Caddy sur l'hôte :"
  systemctl is-active caddy 2>/dev/null || true

  # Vaultwarden accessible directement sur son IP de bridge.
  log "curl http://$VAULT_IP:$VAULTWARDEN_PORT/ (attendu : 200)…"
  curl -fsS --max-time 10 "http://$VAULT_IP:$VAULTWARDEN_PORT/" >/dev/null \
    && log "Vaultwarden OK ($VAULT_IP)" \
    || die "Vaultwarden inaccessible sur $VAULT_IP:$VAULTWARDEN_PORT"

  # Caddy sur l'hôte expose Vaultwarden en HTTPS sur le port 443
  # (certificat auto-signé → -k pour ignorer la vérification).
  # VAULT_PUBLIC_URL : point d'entrée public de Vaultwarden (vault.<domain>,
  # dérivé du flake par lab.env) — la vérification suit la valeur centrale,
  # pas une IP recopiée.
  log "curl $VAULT_PUBLIC_URL/ via Caddy hôte (attendu : 200)…"
  curl -kfsS --max-time 10 "$VAULT_PUBLIC_URL/" >/dev/null \
    && log "Caddy OK ($VAULT_PUBLIC_URL)" \
    || die "Caddy inaccessible sur $VAULT_PUBLIC_URL"

  # Incus UI exposée publiquement derrière Caddy (incus.<domain>).
  log "curl $INCUS_PUBLIC_URL/ via Caddy hôte (attendu : 200)…"
  curl -kfsS --max-time 10 "$INCUS_PUBLIC_URL/" >/dev/null \
    && log "Caddy OK ($INCUS_PUBLIC_URL)" \
    || die "Caddy inaccessible sur $INCUS_PUBLIC_URL"

  # Le port 80 redirige désormais vers HTTPS (301).
  log "vérif redirection HTTP→HTTPS sur $HOST_LAN_IP:80…"
  curl -sS --max-time 10 -o /dev/null -w "%{http_code}" "http://$HOST_LAN_IP/" | grep -q 301 \
    && log "OK : redirection 301 HTTP→HTTPS" \
    || log "WARN : pas de redirection 301 détectée"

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
# Ordre documenté (en-tête de ce fichier, AGENTS.md) : les secrets sont
# poussés AVANT le premier switch — le service Vaultwarden exige
# /etc/nixlab/vaultwarden.env (EnvironmentFile sans « - » : absence = échec
# au démarrage).
step_all() {
  step_host
  step_image
  step_instances
  step_secrets
  step_configs
  step_verify
}

# --- Dispatch ---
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
  instances   crée vault-01 + volume Vaultwarden
  secrets     génère/distribue les secrets chiffrés
  configs     déploie les toplevels dans les instances
  verify      vérifie le bout en bout (positif + négatif)
  all         enchaîne toutes les étapes
USAGE
    ;;
esac
