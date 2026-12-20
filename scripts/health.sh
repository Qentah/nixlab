#!/usr/bin/env bash
# Contrôles de santé NixLab, partagés entre `deploy.sh verify` (au déploiement
# ou après un changement) et le paquet `nixlab-health` (fonctionnement normal).
#
# Contrôles légers (toutes les 15 min par défaut) :
#   - services : vault-01/systemd « running », vaultwarden, assistant-01
#     (nixlab-assistant.service actif), Caddy, relais d'événements, Tailscale
#     s'il est configuré ;
#   - exposition Incus : incusd n'écoute que sur le loopback et l'UI Incus
#     répond 403 à une source du bridge Incus ;
#   - endpoints : Vaultwarden local/public (page + sonde applicative /alive),
#     UI Incus publique via Caddy (TLS validé), redirection 301 de l'IP LAN
#     vers l'URL HTTPS publique, expiration des certificats publics ;
#   - capacité : occupation du système de fichiers hôte et du pool Incus ;
#   - sauvegardes : minuteries actives, fraîcheur du dernier snapshot et de
#     chaque cible active, et absence anormalement prolongée d'une sauvegarde
#     (grâce persistée dans /var/lib/nixlab/health-state.env, non secret).
#
# Contrôle approfondi (`nixlab-health --deep`, hebdomadaire) : drill
# d'intégrité SQLite du dernier snapshot et présence de la dernière archive
# distante + de sa somme SHA-256 sur chaque cible déclarée.
#
# Deux modes d'exécution :
#   - dépôt : `bash scripts/health.sh [--deep]` (source lab.env + lib.sh) ;
#   - paquet Nix `nixlab-health` (hosts/homelab-01/health.nix) : les constantes
#     nixlab.* sont injectées en variables d'environnement, lib.sh et ce fichier
#     sont sourcés par le wrapper. `deploy.sh verify` source aussi ce fichier
#     après lab.env et lib.sh : les sondes ne sont définies qu'une fois.
#
# Codes de retour de `nixlab-health` : 0 santé OK ; 1 échec bloquant (die) ;
# 2 au moins un avertissement (seuil disque d'avertissement, certificat proche
# de l'expiration) — systemd marque le service en échec dans les deux derniers
# cas. Une invocation légère qui trouve le verrou de santé déjà tenu est
# ignorée avec le code 0 (un contrôle est déjà en cours) ; `--deep` attend le
# verrou de façon bornée (60 s par défaut) puis échoue s'il reste tenu ;
# `deploy.sh verify` attend le verrou avant de commencer ses sondes.
set -euo pipefail

LOG_PREFIX="${LOG_PREFIX:-health}"
HEALTH_WARNINGS=0

# Fichiers d'état et de configuration non secrets (surchargeables pour test).
NIXLAB_HEALTH_STATE_FILE="${NIXLAB_HEALTH_STATE_FILE:-/var/lib/nixlab/health-state.env}"
NIXLAB_BACKUP_STATE_FILE="${NIXLAB_BACKUP_STATE_FILE:-/var/lib/nixlab/backup-state.env}"
NIXLAB_BACKUP_CONF_FILE="${NIXLAB_BACKUP_CONF_FILE:-/etc/nixlab/backup.conf}"
NIXLAB_TAILSCALE_AUTHKEY_FILE="${NIXLAB_TAILSCALE_AUTHKEY_FILE:-/etc/nixlab/tailscale.authkey}"
# Verrou d'exécution unique (flock) : sérialise contrôles légers, approfondis,
# manuels et `deploy.sh verify`. Fichier vide persistant créé par tmpfiles et
# remplacé par personne (contrairement à health-state.env, jamais de mv).
NIXLAB_HEALTH_LOCK_FILE="${NIXLAB_HEALTH_LOCK_FILE:-/var/lib/nixlab/health.lock}"
# Attente maximale de `deploy.sh verify` pour obtenir le verrou (0 = non bloquant).
NIXLAB_HEALTH_VERIFY_LOCK_WAIT="${NIXLAB_HEALTH_VERIFY_LOCK_WAIT:-30}"
# Attente maximale du contrôle approfondi (`--deep`) pour obtenir le verrou :
# contrairement au tick léger (ignoré sans échec), il doit échouer s'il reste
# tenu, sinon un contrôle hebdomadaire pourrait être sauté indéfiniment.
NIXLAB_HEALTH_DEEP_LOCK_WAIT="${NIXLAB_HEALTH_DEEP_LOCK_WAIT:-60}"
_HEALTH_LOCK_FD=""
_HEALTH_LOCK_HELD=0

# Mode dépôt uniquement : dériver les constantes du flake + helpers partagés.
# En mode empaqueté ou sourcé depuis deploy.sh, l'appelant a déjà fourni les
# variables et lib.sh (BASH_SOURCE[0] diffère alors de $0).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  _health_scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=/dev/null
  . "${_health_scripts_dir}/lab.env"
  # shellcheck source=/dev/null
  . "${_SCRIPTS_DIR}/lib.sh"
  unset _health_scripts_dir
fi

usage() {
  cat <<'USAGE'
Usage : nixlab-health [--deep]

  (sans option)  contrôle léger : services, exposition Incus, endpoints, TLS,
                 capacité disque, fraîcheur et absence des sauvegardes
  --deep         contrôle léger + drill d'intégrité du dernier snapshot +
                 présence des archives distantes et de leur somme SHA-256
  -h, --help     affiche cette aide

Codes de retour : 0 santé OK ; 1 échec bloquant ; 2 avertissement(s).
Une seule exécution de contrôle à la fois (verrou /var/lib/nixlab/health.lock) :
si un contrôle est déjà en cours, le contrôle léger est ignoré avec le code 0 ;
le contrôle approfondi attend jusqu'à 60 s puis échoue si le verrou reste tenu.
USAGE
}

# ----------------------------------------------------------------------------
# Helpers internes
# ----------------------------------------------------------------------------

_health_as_root() {
  if [ "$(id -u)" -eq 0 ]; then
    "$@"
  else
    sudo "$@"
  fi
}

# Prépare le fichier de verrou (lecture seule suffit pour flock sous Linux).
# S'il manque ou n'est pas lisible par admin, le créer via sudo en 0644.
_health_prepare_lock_file() {
  local file="$NIXLAB_HEALTH_LOCK_FILE"
  if [ ! -r "$file" ]; then
    _health_as_root mkdir -p -- "$(dirname "$file")" \
      || die "impossible de créer le dossier du verrou de santé $file"
    _health_as_root touch -- "$file" \
      || die "impossible de créer le verrou de santé $file"
    _health_as_root chmod 0644 -- "$file" \
      || die "impossible de régler les permissions du verrou de santé $file"
  fi
  [ -r "$file" ] || die "verrou de santé illisible : $file"
}

# Acquiert le verrou exclusif partagé par nixlab-health et deploy.sh verify.
# <attente_s> = 0 : non bloquant (retourne 1 si déjà tenu) ; > 0 : attend
# jusqu'à <attente_s> secondes (retourne 1 si le délai expire). Le descripteur
# est conservé dans _HEALTH_LOCK_FD jusqu'à la fin du script ou la libération.
health_lock_acquire() { # health_lock_acquire [attente_s]
  local wait_s="${1:-0}" rc=0
  case "$wait_s" in
    ''|*[!0-9]*) die "durée d'attente du verrou de santé invalide : « $wait_s »" ;;
  esac
  if [ "${_HEALTH_LOCK_HELD:-0}" -eq 1 ]; then
    return 0
  fi
  require_cmd flock
  _health_prepare_lock_file
  # Lecture seule volontairement : admin (wheel) peut ouvrir le fichier 0644
  # sans sudo ; flock(2) Linux accepte un verrou exclusif sur un fd lisible.
  exec {_HEALTH_LOCK_FD}<"$NIXLAB_HEALTH_LOCK_FILE" \
    || die "impossible d'ouvrir le verrou de santé $NIXLAB_HEALTH_LOCK_FILE"
  flock -n -E 75 "$_HEALTH_LOCK_FD" || rc=$?
  if [ "$rc" -eq 75 ] && [ "$wait_s" -gt 0 ]; then
    log "verrou de santé occupé (un autre contrôle est en cours) : attente max ${wait_s}s…"
    rc=0
    flock -w "$wait_s" -E 75 "$_HEALTH_LOCK_FD" || rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    exec {_HEALTH_LOCK_FD}<&-
    _HEALTH_LOCK_FD=""
    _HEALTH_LOCK_HELD=0
    [ "$rc" -eq 75 ] && return 1
    die "échec du verrouillage de santé $NIXLAB_HEALTH_LOCK_FILE (flock code $rc)"
  fi
  _HEALTH_LOCK_HELD=1
  return 0
}

health_lock_release() {
  if [ "${_HEALTH_LOCK_HELD:-0}" -eq 1 ]; then
    exec {_HEALTH_LOCK_FD}<&-
    _HEALTH_LOCK_FD=""
    _HEALTH_LOCK_HELD=0
  fi
}

# Avertissement « actionnable » : journalisé et compté pour le code de retour
# de nixlab-health. deploy.sh verify ne fait pas échouer le déploiement sur un
# avertissement (seuls les die() sont bloquants).
health_warn() {
  log_warn "$*"
  HEALTH_WARNINGS=$((HEALTH_WARNINGS + 1))
}

# Publie un fait silencieux (health.ok / deep.ok) dans le journal
# d'événements. Un échec de publication est signalé mais ne fait pas échouer
# le contrôle de santé (le journal reste consultable dans le journal systemd).
_health_publish_event() { # _health_publish_event <kind> <source>
  local kind="$1" source="$2" cli="${NIXLAB_EVENT_CLI:-nixlab-event}" rc=0
  if command -v "$cli" >/dev/null 2>&1; then
    "$cli" publish "$kind" "$source" >/dev/null 2>&1 || rc=$?
  elif [ -n "${REPO_DIR:-}" ] && [ -f "${REPO_DIR}/scripts/event.sh" ]; then
    bash "${REPO_DIR}/scripts/event.sh" publish "$kind" "$source" >/dev/null 2>&1 || rc=$?
  else
    log_warn "publication de l'événement $kind impossible : nixlab-event introuvable"
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    log_warn "publication de l'événement $kind ($source) échouée (code $rc)"
  else
    log "événement $kind publié ($source)"
  fi
  return 0
}

health_require_tools() {
  local tool
  for tool in awk curl date df flock grep jq openssl ss tee timeout tr; do
    require_cmd "$tool"
  done
  require_cmd incus
}

# Décompose une URL http(s) simple (hôte DNS, port explicite ou implicite).
# Résultat dans _HEALTH_URL_SCHEME, _HEALTH_URL_HOST, _HEALTH_URL_PORT.
_health_url_parts() { # _health_url_parts <url>
  local url="$1"
  if [[ ! "$url" =~ ^(https?)://([^/:]+)(:([0-9]+))?(/.*)?$ ]]; then
    die "URL invalide : $url"
  fi
  _HEALTH_URL_SCHEME="${BASH_REMATCH[1]}"
  _HEALTH_URL_HOST="${BASH_REMATCH[2]}"
  if [ -n "${BASH_REMATCH[4]:-}" ]; then
    _HEALTH_URL_PORT="${BASH_REMATCH[4]}"
  elif [ "$_HEALTH_URL_SCHEME" = "https" ]; then
    _HEALTH_URL_PORT="443"
  else
    _HEALTH_URL_PORT="80"
  fi
}

# Lit une clé « CLÉ=valeur » d'un fichier d'état (vide si absent/illisible).
_health_key_value() { # _health_key_value <fichier> <clé>
  local file="$1" key="$2"
  awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$file" 2>/dev/null || true
}

# Grâce persistante pour les sauvegardes jamais observées avec succès.
# L'horodatage est créé à la première observation d'absence, puis l'absence
# devient bloquante au-delà de max_age secondes (mêmes seuils que la fraîcheur).
_health_missing_get() { # _health_missing_get <clé>
  _health_key_value "$NIXLAB_HEALTH_STATE_FILE" "$1"
}

_health_state_set() { # _health_state_set <clé> <valeur|vide pour supprimer>
  local key="$1" value="${2:-}" current existing updated file tmp
  current="$(_health_missing_get "$key")"
  [ "$current" = "$value" ] && return 0
  file="$NIXLAB_HEALTH_STATE_FILE"
  existing=""
  if [ -r "$file" ]; then
    existing="$(grep -Ev "^${key}=" "$file" 2>/dev/null || true)"
  fi
  updated="$existing"
  if [ -n "$value" ]; then
    if [ -n "$updated" ]; then
      updated="${updated}"$'\n'"${key}=${value}"
    else
      updated="${key}=${value}"
    fi
  fi
  tmp="${file}.tmp.$$"
  _health_as_root mkdir -p -- "$(dirname "$file")" \
    || die "impossible de créer le dossier d'état $file"
  if [ -n "$updated" ]; then
    if ! printf '%s\n' "$updated" | _health_as_root tee -- "$tmp" >/dev/null; then
      _health_as_root rm -f -- "$tmp" 2>/dev/null || true
      die "impossible d'écrire l'état de santé $file"
    fi
  else
    if ! : | _health_as_root tee -- "$tmp" >/dev/null; then
      _health_as_root rm -f -- "$tmp" 2>/dev/null || true
      die "impossible d'écrire l'état de santé $file"
    fi
  fi
  _health_as_root chmod 0644 -- "$tmp" \
    || { _health_as_root rm -f -- "$tmp" 2>/dev/null || true; die "impossible de régler les permissions de $tmp"; }
  _health_as_root mv -f -- "$tmp" "$file" \
    || { _health_as_root rm -f -- "$tmp" 2>/dev/null || true; die "impossible de remplacer l'état de santé $file"; }
}

_health_missing_clear() { # _health_missing_clear <clé>
  if [ -n "$(_health_missing_get "$1")" ]; then
    _health_state_set "$1" ""
  fi
}

_health_check_missing() { # _health_check_missing <clé> <libellé> <max_age_s> [<indice>]
  local key="$1" label="$2" max_age="$3" hint="${4:-vérifier la minuterie et les journaux de sauvegarde}"
  local since now age remaining
  since="$(_health_missing_get "$key")"
  now="$(date -u +%s)"
  if [ -z "$since" ]; then
    _health_state_set "$key" "$now"
    log "aucun $label enregistré : première absence observée, grâce de ${max_age}s"
    return 0
  fi
  if [[ ! "$since" =~ ^[0-9]+$ ]]; then
    _health_state_set "$key" "$now"
    log_warn "horodatage de grâce invalide pour $key : réinitialisé"
    return 0
  fi
  age=$((now - since))
  if [ "$age" -gt "$max_age" ]; then
    die "aucun $label enregistré depuis ${age}s (seuil ${max_age}s, absence observée depuis $since) — ${hint}"
  fi
  remaining=$((max_age - age))
  log "aucun $label enregistré : encore dans la grâce (${remaining}s restants)"
}

# ----------------------------------------------------------------------------
# Services
# ----------------------------------------------------------------------------

_health_check_tailscale() {
  if ! _health_as_root test -s "$NIXLAB_TAILSCALE_AUTHKEY_FILE"; then
    return 0
  fi
  log "Tailscale configuré : contrôle du client…"
  systemctl is-active --quiet tailscaled \
    || die "service tailscaled inactif alors que $NIXLAB_TAILSCALE_AUTHKEY_FILE est installé"
  local json state
  if [ "$(id -u)" -eq 0 ]; then
    json="$(tailscale status --json --peers=false 2>/dev/null || true)"
  else
    json="$(sudo tailscale status --json --peers=false 2>/dev/null || true)"
  fi
  state="$(printf '%s\n' "$json" | jq -r '.BackendState // empty' 2>/dev/null || true)"
  [ "$state" = "Running" ] \
    || die "Tailscale non connecté (BackendState=${state:-inconnu}) — voir « journalctl -u tailscaled-autoconnect -u tailscaled » puis relancer « ./scripts/deploy.sh tailscale »"
  log "OK : Tailscale connecté (BackendState=Running)"
}

health_check_services() {
  require_cmd jq
  local inst="$VAULT_INSTANCE" system_state=""
  log "services dans les instances :"
  printf '%s\n' "--- $inst ---"
  # is-system-running renvoie un code non nul si l'état n'est pas « running »
  # (degraded, starting…) : capturer la sortie ET le code sans laisser set -e
  # interrompre le script, puis exiger explicitement « running ».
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

  log "service assistant dans l'instance $ASSISTANT_INSTANCE :"
  if ! incus exec "$ASSISTANT_INSTANCE" -- systemctl is-active --quiet nixlab-assistant.service; then
    die "service nixlab-assistant inactif dans $ASSISTANT_INSTANCE — voir « incus exec $ASSISTANT_INSTANCE -- systemctl status nixlab-assistant.service »"
  fi
  log "OK : nixlab-assistant actif dans $ASSISTANT_INSTANCE"

  log "service Caddy sur l'hôte :"
  systemctl is-active --quiet caddy \
    || die "service caddy inactif sur l'hôte — voir « systemctl status caddy » et « journalctl -u caddy »"
  log "OK : caddy actif sur l'hôte"

  log "relais d'événements sur l'hôte :"
  systemctl is-active --quiet nixlab-event-relay.service \
    || die "service nixlab-event-relay inactif sur l'hôte — voir « systemctl status nixlab-event-relay » et « journalctl -u nixlab-event-relay »"
  log "OK : relais d'événements actif (journal → notification)"

  _health_check_tailscale
}

# ----------------------------------------------------------------------------
# Exposition Incus (invariants de sécurité)
# ----------------------------------------------------------------------------

health_check_incus_exposure() {
  require_cmd awk
  require_cmd grep
  require_cmd ss
  local port="$INCUS_UI_PORT" rows incus_rows bad

  # Le port 8443 est aussi écouté par Caddy sur hostLanIp : on ne contrôle que
  # les sockets du processus incusd, qui doivent tous être sur le loopback.
  rows="$(_health_as_root ss -ltnpH "sport = :$port" 2>/dev/null || true)"
  incus_rows="$(printf '%s\n' "$rows" | grep -F '"incusd"' || true)"
  [ -n "$incus_rows" ] \
    || die "aucun socket d'écoute du démon incusd trouvé sur le port $port — incusd est-il actif ?"
  bad="$(printf '%s\n' "$incus_rows" \
    | awk -v p="$port" '{ addr=$4; if (addr != "127.0.0.1:" p && addr != "[::1]:" p) print addr }')"
  [ -z "$bad" ] \
    || die "incusd écoute hors du loopback sur le port $port : $bad (attendu : 127.0.0.1:$port uniquement)"
  log "OK : incusd n'écoute que sur le loopback (port $port)"

  # Test négatif réel depuis le conteneur vault-01 (source 10.20.10.20 dans le
  # sous-réseau du bridge) : Caddy doit répondre 403 via le site public, TLS
  # validé, sans joindre l'API Incus. --resolve évite toute dépendance au DNS
  # du conteneur ; le certificat public est vérifié normalement.
  local host port_url code
  _health_url_parts "$INCUS_PUBLIC_URL"
  host="$_HEALTH_URL_HOST"
  port_url="$_HEALTH_URL_PORT"
  code="$(incus exec "$VAULT_INSTANCE" -- curl -sS --max-time 10 \
    --resolve "${host}:${port_url}:${HOST_LAN_IP}" \
    -o /dev/null -w '%{http_code}' "${INCUS_PUBLIC_URL%/}/" 2>/dev/null || true)"
  [ "$code" = "403" ] \
    || die "accès à l'UI Incus depuis le bridge $VAULT_INSTANCE non refusé (code HTTP ${code:-aucun}, 403 attendu) — vérifier la règle @bridge de Caddy"
  log "OK : UI Incus refusée (403) depuis le bridge ($VAULT_INSTANCE → $INCUS_PUBLIC_URL)"
}

# ----------------------------------------------------------------------------
# Endpoints, redirection et TLS
# ----------------------------------------------------------------------------

_health_check_tls_expiry() { # _health_check_tls_expiry <url>
  local url="$1" host port cert_pem not_after rc=0 seconds
  _health_url_parts "$url"
  host="$_HEALTH_URL_HOST"
  port="$_HEALTH_URL_PORT"
  seconds=$((TLS_WARN_DAYS * 86400))
  cert_pem="$(timeout 10 openssl s_client -servername "$host" -connect "${host}:${port}" </dev/null 2>/dev/null || true)"
  [ -n "$cert_pem" ] \
    || die "impossible de récupérer le certificat TLS de $host:$port (openssl s_client)"
  not_after="$(printf '%s\n' "$cert_pem" | openssl x509 -noout -enddate 2>/dev/null \
    | awk -F= '/^notAfter=/ { print substr($0, index($0, "=") + 1); exit }')" || true
  [ -n "$not_after" ] \
    || die "impossible de lire la date d'expiration du certificat TLS de $host:$port"
  printf '%s\n' "$cert_pem" | openssl x509 -noout -checkend "$seconds" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    log "OK : certificat $host valide plus de ${TLS_WARN_DAYS} jours (expire $not_after)"
  elif [ "$rc" -eq 1 ]; then
    health_warn "certificat $host expire dans moins de ${TLS_WARN_DAYS} jours (notAfter=$not_after) — renouvellement ACME Infomaniak à vérifier"
  else
    die "contrôle d'expiration du certificat $host impossible (openssl x509 code $rc)"
  fi
}

health_check_endpoints() {
  require_cmd curl
  require_cmd openssl
  local vault_ip vault_base incus_base
  vault_ip="$(require_instance_ip "$VAULT_INSTANCE")"
  [ "$vault_ip" = "$VAULT_IP" ] \
    || die "$VAULT_INSTANCE utilise $vault_ip au lieu de l'adresse configurée $VAULT_IP"
  vault_base="${VAULT_PUBLIC_URL%/}"
  incus_base="${INCUS_PUBLIC_URL%/}"

  log "curl http://$vault_ip:$VAULTWARDEN_PORT/ (attendu : 200)…"
  curl -fsS --max-time 10 "http://$vault_ip:$VAULTWARDEN_PORT/" >/dev/null \
    && log "Vaultwarden OK ($vault_ip)" \
    || die "Vaultwarden inaccessible sur $vault_ip:$VAULTWARDEN_PORT"

  # Sonde applicative Vaultwarden (et non simple page statique) : /alive est
  # l'endpoint de santé non authentifié de Vaultwarden. Testé en direct puis à
  # travers Caddy (TLS public validé) pour couvrir la chaîne complète.
  log "curl http://$vault_ip:$VAULTWARDEN_PORT/alive (sonde applicative, attendu : 200)…"
  curl -fsS --max-time 10 "http://$vault_ip:$VAULTWARDEN_PORT/alive" >/dev/null \
    || die "sonde applicative Vaultwarden en échec sur $vault_ip:$VAULTWARDEN_PORT/alive"
  log "OK : sonde applicative Vaultwarden (/alive, direct)"

  # Les URLs publiques portent des domaines publics servis par des certificats
  # ACME DNS-01 Infomaniak → curl valide la chaîne et le nom d'hôte : PAS de
  # -k (un certificat invalide ou expiré doit faire échouer le contrôle).
  log "curl $VAULT_PUBLIC_URL/ via Caddy hôte (attendu : 200, TLS public validé)…"
  curl -fsS --max-time 10 "$vault_base/" >/dev/null \
    && log "Caddy OK ($VAULT_PUBLIC_URL, TLS validé)" \
    || die "Caddy inaccessible ou certificat TLS public invalide sur $VAULT_PUBLIC_URL"

  log "curl $vault_base/alive via Caddy hôte (attendu : 200, TLS public validé)…"
  curl -fsS --max-time 10 "$vault_base/alive" >/dev/null \
    && log "Caddy OK ($vault_base/alive, sonde applicative via TLS public)" \
    || die "sonde applicative Vaultwarden en échec via Caddy sur $vault_base/alive"

  log "curl $INCUS_PUBLIC_URL/ via Caddy hôte (attendu : 200, TLS public validé)…"
  curl -fsS --max-time 10 "$incus_base/" >/dev/null \
    && log "Caddy OK ($INCUS_PUBLIC_URL, TLS validé)" \
    || die "Caddy inaccessible ou certificat TLS public invalide sur $INCUS_PUBLIC_URL"

  # Redirection HTTP→HTTPS : code 301 ET destination conforme à l'URL HTTPS
  # publique de Vaultwarden (port explicite accepté, omis s'il vaut 443).
  log "vérif redirection HTTP→HTTPS sur $HOST_LAN_IP:80 (301 + destination)…"
  local redirect_out redirect_code redirect_url expected_host expected_port expected_with_port expected_default
  if ! redirect_out="$(curl -sS --max-time 10 -o /dev/null \
      -w '%{http_code}\n%{redirect_url}' "http://$HOST_LAN_IP/")"; then
    die "redirection HTTP→HTTPS : requête http://$HOST_LAN_IP/ impossible — voir « systemctl status caddy »"
  fi
  redirect_code="${redirect_out%%$'\n'*}"
  redirect_url="${redirect_out#*$'\n'}"
  [ "$redirect_code" = "301" ] \
    || die "redirection HTTP→HTTPS absente sur http://$HOST_LAN_IP/ : code HTTP ${redirect_code:-inconnu} (301 attendu)"
  _health_url_parts "$VAULT_PUBLIC_URL"
  expected_host="$_HEALTH_URL_HOST"
  expected_port="$_HEALTH_URL_PORT"
  expected_with_port="https://${expected_host}:${expected_port}"
  expected_default="https://${expected_host}"
  if [ "$expected_port" = "443" ]; then
    case "$redirect_url" in
      "$expected_with_port/"|"$expected_with_port"|"$expected_default/"|"$expected_default") ;;
      *) die "redirection HTTP→HTTPS vers une cible inattendue : « ${redirect_url:-vide} » (attendu : https://${expected_host}/)" ;;
    esac
  else
    case "$redirect_url" in
      "$expected_with_port/"|"$expected_with_port") ;;
      *) die "redirection HTTP→HTTPS vers une cible inattendue : « ${redirect_url:-vide} » (attendu : ${expected_with_port}/)" ;;
    esac
  fi
  log "OK : redirection 301 HTTP→HTTPS vers $redirect_url"

  # NÉGATIF : le port Vaultwarden ne doit PAS être exposé sur l'hôte.
  log "vérif négative : $HOST_LAN_IP:$VAULTWARDEN_PORT doit être refusé…"
  if curl -fsS --max-time 5 "http://$HOST_LAN_IP:$VAULTWARDEN_PORT/" >/dev/null 2>&1; then
    die "FAILLE : le port $VAULTWARDEN_PORT est exposé sur l'hôte !"
  else
    log "OK : port $VAULTWARDEN_PORT non exposé sur l'hôte"
  fi

  _health_check_tls_expiry "$VAULT_PUBLIC_URL"
  _health_check_tls_expiry "$INCUS_PUBLIC_URL"
}

# ----------------------------------------------------------------------------
# Capacité disque
# ----------------------------------------------------------------------------

_health_check_df() { # _health_check_df <libellé> <chemin> [warn%] [critique%]
  local label="$1" path="$2" warn="${3:-$DISK_WARN_PERCENT}" critical="${4:-$DISK_CRITICAL_PERCENT}"
  local usage
  if ! usage="$(_health_as_root df -P -B1 -- "$path" 2>/dev/null \
      | awk 'NR == 2 { gsub(/%/, "", $5); print $5 }')"; then
    die "capacité $label : impossible de lire l'occupation de $path (df)"
  fi
  [[ "$usage" =~ ^[0-9]+$ ]] \
    || die "capacité $label : occupation illisible pour $path (reçu : « ${usage:-vide} »)"
  if [ "$usage" -ge "$critical" ]; then
    die "capacité $label : ${usage}% utilisé (seuil critique ${critical}%) sur $path"
  elif [ "$usage" -ge "$warn" ]; then
    health_warn "capacité $label : ${usage}% utilisé (seuil d'avertissement ${warn}%) sur $path"
  else
    log "OK : capacité $label ${usage}% utilisé (seuils ${warn}% / ${critical}%)"
  fi
}

health_check_capacity() {
  require_cmd df
  require_cmd awk
  _health_check_df "système de fichiers hôte (/)" "/"
  # Le pool Btrfs Incus est monté sous /var/lib/incus/storage-pools/<pool> :
  # df y mesure l'occupation du pool lui-même (et non le disque hôte sous-jacent).
  _health_check_df "pool Incus $POOL" "/var/lib/incus/storage-pools/$POOL"
}

# ----------------------------------------------------------------------------
# Tâches planifiées : minuteries actives, déclenchements récents, watchdog
# ----------------------------------------------------------------------------

# Époque de la dernière activité observable de la minuterie : dernier
# déclenchement s'il est plus récent, sinon l'activation (grâce naturelle
# d'un déploiement neuf ou d'un redémarrage avant le premier créneau).
_health_timer_epoch() { # _health_timer_epoch <minuterie.timer>
  local timer="$1" last active
  last="$(systemctl show "$timer" -p LastTriggerUSec --value --timestamp=unix 2>/dev/null || true)"
  active="$(systemctl show "$timer" -p ActiveEnterTimestamp --value --timestamp=unix 2>/dev/null || true)"
  last="${last#@}"
  active="${active#@}"
  case "$last" in ''|*[!0-9]*) last="" ;; esac
  case "$active" in ''|*[!0-9]*) active=0 ;; esac
  if [ -n "$last" ] && [ "$last" -ge "$active" ]; then
    printf '%s' "$last"
  else
    printf '%s' "$active"
  fi
}

_health_timer_fresh() { # _health_timer_fresh <minuterie.timer> <max_age_s> <libellé>
  local timer="$1" max_age="$2" label="$3" now epoch age
  now="$(date -u +%s)"
  epoch="$(_health_timer_epoch "$timer")"
  if [ -z "$epoch" ] || [ "$epoch" -eq 0 ]; then
    die "minuterie $timer : aucun déclenchement ni activation lisible — la tâche « $label » ne s'exécute pas comme prévu (systemctl status $timer)"
  fi
  age=$((now - epoch))
  [ "$age" -ge 0 ] || age=0
  if [ "$age" -gt "$max_age" ]; then
    die "minuterie $timer sans dernière activité depuis ${age}s (seuil ${max_age}s) : la tâche « $label » ne s'exécute plus comme prévu — voir systemctl status $timer et journalctl -u $timer"
  fi
  log "OK : minuterie $timer active, dernière activité il y a ${age}s (seuil ${max_age}s)"
}

health_check_scheduled_tasks() { # [deep_en_cours=0|1]
  local deep_run="${1:-0}" timer epoch now age
  local -a timers=(
    nixlab-health.timer
    nixlab-health-deep.timer
    nixlab-vault-snapshot.timer
    nixlab-vault-export.timer
    nixlab-schedule-watchdog.timer
  )
  require_cmd systemctl
  require_cmd date
  log "tâches planifiées : minuteries actives, déclenchements récents et surveillance…"

  # Toutes les minuteries (santé, sauvegardes, surveillance) doivent être
  # actives : une minuterie arrêtée/désactivée ne déclenche plus rien et
  # n'émet aucun OnFailure.
  for timer in "${timers[@]}"; do
    if ! systemctl is-active --quiet "$timer"; then
      die "minuterie planifiée inactive ou en échec : $timer — les exécutions planifiées ne seront plus lancées (voir systemctl status $timer)"
    fi
  done
  # Ne pas tester ici `is-failed` sur snapshot/export/deep : un échec ferait
  # mourir le tick avant les sondes Incus/TLS/capacité/fraîcheur. Ces échecs
  # restent couverts par OnFailure= (unit.failed), health_check_backup_freshness,
  # LAST_DEEP_OK_EPOCH et le watchdog.

  # Déclenchements récents des contrôles de santé et de la surveillance. Les
  # sauvegardes sont vérifiées plus finement par leur état de succès
  # (health_check_backup_freshness) ; le watchdog les surveille aussi.
  _health_timer_fresh nixlab-health.timer "$MAX_LIGHT_AGE" "contrôle léger de santé"
  _health_timer_fresh nixlab-health-deep.timer "$MAX_DEEP_AGE" "contrôle approfondi de santé"
  _health_timer_fresh nixlab-schedule-watchdog.timer "$MAX_WATCHDOG_AGE" "surveillance des tâches planifiées"

  # Le contrôle approfondi doit déjà avoir réussi récemment. Pendant son
  # exécution, on saute ce contrôle : il ne pourrait qu'échouer sur son propre
  # retard avant d'avoir eu la possibilité de réussir et d'être enregistré.
  [ "$deep_run" -eq 0 ] || return 0
  epoch="$(_health_key_value "$NIXLAB_HEALTH_STATE_FILE" LAST_DEEP_OK_EPOCH)"
  if [ -n "$epoch" ]; then
    [[ "$epoch" =~ ^[0-9]+$ ]] \
      || die "horodatage LAST_DEEP_OK_EPOCH invalide dans $NIXLAB_HEALTH_STATE_FILE : « $epoch »"
    now="$(date -u +%s)"
    age=$((now - epoch))
    [ "$age" -le "$MAX_DEEP_AGE" ] \
      || die "dernier contrôle approfondi réussi trop ancien (${age}s > ${MAX_DEEP_AGE}s) : vérifier nixlab-health-deep.timer et journalctl -u nixlab-health-deep"
    _health_missing_clear MISSING_DEEP_OK_SINCE
    log "OK : dernier contrôle approfondi réussi il y a ${age}s"
  else
    _health_check_missing MISSING_DEEP_OK_SINCE "contrôle approfondi réussi" "$MAX_DEEP_AGE" \
      "vérifier nixlab-health-deep.timer et journalctl -u nixlab-health-deep"
  fi
}

# ----------------------------------------------------------------------------
# Sauvegardes : minuteries, fraîcheur et absence prolongée
# ----------------------------------------------------------------------------

health_check_backup_freshness() {
  require_cmd awk
  require_cmd grep
  log "sauvegardes Vaultwarden : fraîcheur et absence prolongée (minuteries contrôlées avec les tâches planifiées)…"

  local state_file="$NIXLAB_BACKUP_STATE_FILE"
  local conf_file="$NIXLAB_BACKUP_CONF_FILE"
  local backup_state_ok=0 now epoch age targets_checked=0
  local line target_name state_key missing_key
  now="$(date -u +%s)"
  if [ -r "$state_file" ] && grep -q . "$state_file" 2>/dev/null; then
    backup_state_ok=1
  fi

  # --- Snapshot local horaire ---
  epoch=""
  if [ "$backup_state_ok" -eq 1 ]; then
    epoch="$(_health_key_value "$state_file" LAST_SNAPSHOT_EPOCH)"
  fi
  if [ -n "$epoch" ]; then
    [[ "$epoch" =~ ^[0-9]+$ ]] \
      || die "horodatage LAST_SNAPSHOT_EPOCH invalide dans $state_file : « $epoch »"
    age=$((now - epoch))
    [ "$age" -le "$MAX_SNAPSHOT_AGE" ] \
      || die "dernier snapshot local trop ancien (${age}s > ${MAX_SNAPSHOT_AGE}s) : vérifier nixlab-vault-snapshot.timer"
    log "OK : dernier snapshot local enregistré il y a ${age}s"
    _health_missing_clear MISSING_SNAPSHOT_SINCE
  else
    _health_check_missing MISSING_SNAPSHOT_SINCE "snapshot local" "$MAX_SNAPSHOT_AGE"
  fi

  # --- Cibles actives : blocs [nom] non commentés du fichier fusionné ---
  if [ -r "$conf_file" ]; then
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
      missing_key="MISSING_EXPORT_${state_key}_SINCE"
      epoch=""
      if [ "$backup_state_ok" -eq 1 ]; then
        epoch="$(_health_key_value "$state_file" "LAST_EXPORT_${state_key}_EPOCH")"
      fi
      if [ -n "$epoch" ]; then
        [[ "$epoch" =~ ^[0-9]+$ ]] \
          || die "horodatage LAST_EXPORT_${state_key}_EPOCH invalide dans $state_file : « $epoch »"
        age=$((now - epoch))
        [ "$age" -le "$MAX_ARCHIVE_AGE" ] \
          || die "dernière archive $target_name trop ancienne (${age}s > ${MAX_ARCHIVE_AGE}s) : vérifier nixlab-vault-export.timer"
        log "OK : dernière archive $target_name enregistrée il y a ${age}s"
        _health_missing_clear "$missing_key"
      else
        _health_check_missing "$missing_key" "export vers la cible $target_name" "$MAX_ARCHIVE_AGE"
      fi
    done < "$conf_file"
  fi

  if [ "$targets_checked" -eq 0 ]; then
    log_warn "aucune cible hors site active dans $conf_file (sauvegardes distantes non configurées)"
    _health_check_missing MISSING_TARGETS_SINCE "cible hors site active" "$MAX_ARCHIVE_AGE"
  else
    _health_missing_clear MISSING_TARGETS_SINCE
  fi
}

# ----------------------------------------------------------------------------
# Contrôle approfondi (hebdomadaire) : drill local + présence distante
# ----------------------------------------------------------------------------

health_check_deep() {
  require_cmd nixlab-vault-backup
  log "contrôle approfondi : drill d'intégrité SQLite du dernier snapshot (non destructif)…"
  nixlab-vault-backup drill
  log "contrôle approfondi : présence de la dernière archive et de sa somme SHA-256 sur chaque cible déclarée…"
  nixlab-vault-backup check-remote
}

# ----------------------------------------------------------------------------
# Dispatch
# ----------------------------------------------------------------------------

nixlab_health_main() {
  local deep=0
  if [ "$#" -gt 1 ]; then
    usage >&2
    die "trop d'arguments (nixlab-health [--deep])"
  fi
  case "${1:-}" in
    "") ;;
    --deep) deep=1 ;;
    -h|--help) usage; return 0 ;;
    *) usage >&2; die "argument inconnu : $1" ;;
  esac

  health_require_tools
  if [ "$deep" -eq 1 ]; then
    # Le contrôle approfondi ne doit pas être sauté silencieusement : il attend
    # le verrou de façon bornée puis échoue s'il reste tenu.
    if ! health_lock_acquire "$NIXLAB_HEALTH_DEEP_LOCK_WAIT"; then
      die "verrou de santé $NIXLAB_HEALTH_LOCK_FILE encore tenu après ${NIXLAB_HEALTH_DEEP_LOCK_WAIT}s : contrôle approfondi abandonné (un autre contrôle est en cours)"
    fi
  elif ! health_lock_acquire 0; then
    log "une autre exécution de santé est en cours (verrou $NIXLAB_HEALTH_LOCK_FILE) : contrôle ignoré sans échec"
    return 0
  fi
  if [ "$deep" -eq 1 ]; then
    log "contrôle de santé NixLab approfondi (léger + drill + archives distantes)…"
  else
    log "contrôle de santé NixLab léger…"
  fi
  health_check_services
  health_check_scheduled_tasks "$deep"
  health_check_incus_exposure
  health_check_endpoints
  health_check_capacity
  health_check_backup_freshness
  if [ "$deep" -eq 1 ]; then
    health_check_deep
  fi
  # Un code 2 est un contrôle approfondi terminé avec avertissements : la
  # tâche s'est bien exécutée, on enregistre sa date de dernier succès pour ne
  # pas la déclarer « manquée » après deepMaxAgeSeconds.
  if [ "$deep" -eq 1 ]; then
    _health_state_set LAST_DEEP_OK_EPOCH "$(date -u +%s)"
    _health_missing_clear MISSING_DEEP_OK_SINCE
  fi
  health_lock_release

  if [ "$HEALTH_WARNINGS" -gt 0 ]; then
    log_warn "santé dégradée : ${HEALTH_WARNINGS} avertissement(s) (voir ci-dessus)"
    return 2
  fi
  if [ "$deep" -eq 1 ]; then
    _health_publish_event "deep.ok" "nixlab-health-deep.service"
  else
    _health_publish_event "health.ok" "nixlab-health.service"
  fi
  log "santé OK"
}

# Exécution directe depuis le dépôt ou via le wrapper Nix (qui source ce
# fichier puis appelle nixlab_health_main).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  nixlab_health_main "$@"
fi
