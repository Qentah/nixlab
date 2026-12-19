#!/usr/bin/env bash
# Déploiement du lab NixLab, étape par étape.
#
# Usage : scripts/deploy.sh <étape>
#   host        : nixos-rebuild switch de la configuration hôte (homelab-01)
#   image       : voir scripts/build-image.sh
#   instances   : crée le volume/instance vault-01 depuis l image
#   secrets     : génère sur l hôte et distribue le secret Vaultwarden
#   configs     : déploie le toplevel vault-01 dans l instance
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

# ============================================================================
# Tailscale optionnel (client simple). La clé d'authentification est un secret
# hors dépôt, jamais dans le store Nix : seule sa présence est contrôlée ici.
TAILSCALE_AUTHKEY_FILE="/etc/nixlab/tailscale.authkey"
# Adresse IPv4 souhaitée. Elle n'est PAS imposable depuis l'hôte : Tailscale
# attribue l'adresse à l'enregistrement et seul un administrateur du tailnet
# peut la modifier dans la console (IP pool, beta). On avertit si elle diffère.
TAILSCALE_DESIRED_IPV4="100.64.2.254"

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
  # day, pass en clair) → /etc/nixlab/backup.conf avec les valeurs `pass`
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
  # par provision-ssh.sh / setup.ps1). Normalisation CR + validation de format.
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

  log "configs déployées."
}

# ============================================================================
step_secrets() {
  require_cmd incus

  local secret_dir="${XDG_CONFIG_HOME:-$HOME/.config}/nixlab"
  local secret_file="$secret_dir/vaultwarden.env"
  mkdir -p "$secret_dir"
  chmod 700 "$secret_dir"

  if [ ! -e "$secret_file" ]; then
    log "génère un ADMIN_TOKEN aléatoire sur l hôte…"
    local tmp token
    tmp="$(mktemp "$secret_dir/.vaultwarden.env.XXXXXX")"
    trap 'rm -f "$tmp"' RETURN
    token="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
    printf 'ADMIN_TOKEN=%s\n' "$token" > "$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$secret_file"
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
    # is-system-running renvoie un code non nul si l'état n'est pas « running »
    # (degraded, starting…) : capturer la sortie ET le code sans laisser set -e
    # interrompre le script, puis exiger explicitement « running ».
    local system_state=""
    if ! system_state="$(incus exec "$inst" -- systemctl is-system-running 2>/dev/null)"; then
      : # état non « running » (degraded, starting…) ou incus exec en échec
    fi
    system_state="${system_state:-inconnu}"
    log "état systemd de $inst : $system_state"
    [ "$system_state" = "running" ] \
      || die "état systemd de $inst non satisfaisant : « $system_state » (attendu : running) — voir « incus exec $inst -- systemctl --failed »"

    if ! incus exec "$inst" -- systemctl is-active --quiet vaultwarden; then
      die "service vaultwarden inactif dans $inst — voir « incus exec $inst -- systemctl status vaultwarden »"
    fi
    log "OK : vaultwarden actif dans $inst"
  done

  log "service Caddy sur l'hôte :"
  if ! systemctl is-active --quiet caddy; then
    die "service caddy inactif sur l hôte — voir « systemctl status caddy » et « journalctl -u caddy »"
  fi
  log "OK : caddy actif sur l hôte"

  # --- Tailscale optionnel : bloquant uniquement si une clé est installée ---
  if sudo test -s "$TAILSCALE_AUTHKEY_FILE"; then
    log "Tailscale configuré : contrôle du client…"
    systemctl is-active --quiet tailscaled \
      || die "service tailscaled inactif alors que $TAILSCALE_AUTHKEY_FILE est installé"
    local tailscale_json tailscale_state=""
    tailscale_json="$(sudo tailscale status --json --peers=false 2>/dev/null || true)"
    tailscale_state="$(printf '%s\n' "$tailscale_json" | jq -r '.BackendState // empty' 2>/dev/null || true)"
    [ "$tailscale_state" = "Running" ] \
      || die "Tailscale non connecté (BackendState=${tailscale_state:-inconnu}) — voir « journalctl -u tailscaled-autoconnect -u tailscaled » puis relancer « ./scripts/deploy.sh tailscale »"
    log "OK : Tailscale connecté (BackendState=Running)"
    warn_if_tailscale_ipv4_differs
  fi

  # --- Sauvegardes : contrôles bloquants (minuteries, échecs, fraîcheur) ---
  log "sauvegardes Vaultwarden : contrôles bloquants (minuteries + fraîcheur)…"
  for unit in nixlab-vault-snapshot.timer nixlab-vault-export.timer; do
    systemctl is-active --quiet "$unit" \
      || die "minuterie de sauvegarde inactive : $unit"
  done
  for unit in nixlab-vault-snapshot.service nixlab-vault-export.service; do
    if systemctl is-failed --quiet "$unit"; then
      die "dernière exécution en échec : $unit (journalctl -u $unit)"
    fi
  done

  # Fraîcheur lue dans l'état non secret écrit atomiquement par backup.sh
  # (/var/lib/nixlab/backup-state.env, 0644). Absence = premier passage encore
  # à venir (avertissement) ; clé présente et périmée = échec bloquant.
  local backup_state_file="/var/lib/nixlab/backup-state.env"
  local backup_conf_file="/etc/nixlab/backup.conf"
  local backup_state_ok=0 now epoch age targets_checked
  local line target_name state_key
  now="$(date +%s)"
  backup_state_value() { # backup_state_value <fichier> <clé>
    awk -F= -v k="$2" '$1 == k { print $2; exit }' "$1" 2>/dev/null || true
  }
  if [ -r "$backup_state_file" ] && grep -q . "$backup_state_file" 2>/dev/null; then
    backup_state_ok=1
    epoch="$(backup_state_value "$backup_state_file" LAST_SNAPSHOT_EPOCH)"
    if [ -n "$epoch" ]; then
      age=$((now - epoch))
      [ "$age" -le "$MAX_SNAPSHOT_AGE" ] \
        || die "dernier snapshot local trop ancien (${age}s > ${MAX_SNAPSHOT_AGE}s) : vérifier nixlab-vault-snapshot.timer"
      log "OK : dernier snapshot local enregistré il y a ${age}s"
    else
      log_warn "aucun snapshot local enregistré (premier tick horaire à venir)"
    fi
  else
    log_warn "état de sauvegarde absent ($backup_state_file) : premier passage à venir"
  fi

  # Cibles actives : blocs [nom] non commentés du fichier fusionné (les blocs
  # commentés sont ignorés). Le nom pilote LAST_EXPORT_<NOM>_EPOCH.
  targets_checked=0
  if [ -r "$backup_conf_file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line="${line%$'\r'}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      case "$line" in
        ''|'#'*) continue ;;
        \[*\]) ;;
        *) continue ;;
      esac
      target_name="${line#[}"
      target_name="${target_name%]}"
      targets_checked=$((targets_checked + 1))
      state_key="$(printf '%s' "$target_name" | tr '[:lower:]-' '[:upper:]_')"
      epoch=""
      if [ "$backup_state_ok" -eq 1 ]; then
        epoch="$(backup_state_value "$backup_state_file" "LAST_EXPORT_${state_key}_EPOCH")"
      fi
      if [ -n "$epoch" ]; then
        age=$((now - epoch))
        [ "$age" -le "$MAX_ARCHIVE_AGE" ] \
          || die "dernière archive $target_name trop ancienne (${age}s > ${MAX_ARCHIVE_AGE}s) : vérifier nixlab-vault-export.timer"
        log "OK : dernière archive $target_name enregistrée il y a ${age}s"
      else
        log_warn "aucune archive $target_name enregistrée (premier export quotidien à venir)"
      fi
    done < "$backup_conf_file"
  fi
  if [ "$targets_checked" -eq 0 ]; then
    log_warn "aucune cible hors site configurée dans $backup_conf_file (sauvegardes distantes non configurées)"
  fi

  log "snapshots locaux (informations) :"
  incus storage volume snapshot list "$POOL" "$VOLUME_NAME" 2>/dev/null || true

  # Vérifie que l'adresse réellement attribuée correspond à l'adresse statique du flake.
  local vault_ip
  vault_ip="$(require_instance_ip "$VAULT_INSTANCE")"
  [ "$vault_ip" = "$VAULT_IP" ] || die "$VAULT_INSTANCE utilise $vault_ip au lieu de l'adresse configurée $VAULT_IP"

  log "curl http://$vault_ip:$VAULTWARDEN_PORT/ (attendu : 200)…"
  curl -fsS --max-time 10 "http://$vault_ip:$VAULTWARDEN_PORT/" >/dev/null \
    && log "Vaultwarden OK ($vault_ip)" \
    || die "Vaultwarden inaccessible sur $vault_ip:$VAULTWARDEN_PORT"

  # Caddy sur l'hôte expose Vaultwarden en HTTPS. Les URLs publiques
  # ($VAULT_PUBLIC_URL, $INCUS_PUBLIC_URL) portent des domaines publics
  # (vault.<domaine>, incus.<domaine>) servis par des certificats publics
  # obtenus par challenge DNS-01 Infomaniak → curl valide normalement la
  # chaîne et le nom d'hôte : PAS de -k (un certificat invalide ou expiré
  # doit faire échouer verify).
  # VAULT_PUBLIC_URL : URL publique de Vaultwarden (vault.<domaine>:<port>,
  # dérivée du flake par lab.env) — la vérification suit les valeurs centrales,
  # pas une IP ou un port recopié.
  log "curl $VAULT_PUBLIC_URL/ via Caddy hôte (attendu : 200, TLS public validé)…"
  curl -fsS --max-time 10 "$VAULT_PUBLIC_URL/" >/dev/null \
    && log "Caddy OK ($VAULT_PUBLIC_URL, TLS validé)" \
    || die "Caddy inaccessible ou certificat TLS public invalide sur $VAULT_PUBLIC_URL"

  # Interface Incus derrière Caddy (incus.<domaine>:<port public>), même
  # certificat public DNS-01 : pas de -k ici non plus.
  log "curl $INCUS_PUBLIC_URL/ via Caddy hôte (attendu : 200, TLS public validé)…"
  curl -fsS --max-time 10 "$INCUS_PUBLIC_URL/" >/dev/null \
    && log "Caddy OK ($INCUS_PUBLIC_URL, TLS validé)" \
    || die "Caddy inaccessible ou certificat TLS public invalide sur $INCUS_PUBLIC_URL"

  # L'accès LAN par IP (site Caddy « tls internal ») n'est pas contrôlé ici :
  # le vérifier exigerait le chemin prouvé de la racine de la CA interne
  # (--cacert), non disponible dans ce dépôt. Ne pas réintroduire -k.

  # Le port 80 doit rediriger vers HTTPS : code 301 obligatoire. Le code est
  # capturé dans une variable (sans pipeline grep -q : sous pipefail, grep -q
  # peut fermer le tube avant la fin de curl → SIGPIPE et faux échec), puis
  # comparé explicitement.
  log "vérif redirection HTTP→HTTPS sur $HOST_LAN_IP:80 (301 obligatoire)…"
  local redirect_code=""
  if ! redirect_code="$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "http://$HOST_LAN_IP/")"; then
    die "redirection HTTP→HTTPS : requête http://$HOST_LAN_IP/ impossible — voir « systemctl status caddy »"
  fi
  [ "$redirect_code" = "301" ] \
    || die "redirection HTTP→HTTPS absente sur http://$HOST_LAN_IP/ : code HTTP ${redirect_code:-inconnu} (301 attendu)"
  log "OK : redirection 301 HTTP→HTTPS"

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
# au démarrage). Le secret est généré et conservé dans ~/.config/nixlab/ sur l hôte.
step_all() {
  [ -n "$NIXLAB_SSH_HOST" ] || die "NIXLAB_SSH_HOST est absent de .ssh/connections.conf"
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
  tailscale) step_tailscale ;;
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
  tailscale   installe la clé Tailscale si fournie et connecte l'hôte (sans rebuild)
  verify      vérifie le bout en bout (positif + négatif)
  all         enchaîne toutes les étapes (installation / déploiement complet)

Pour un changement applicatif courant, lancer plutôt :
  scripts/deploy.sh configs
USAGE
    ;;
esac
