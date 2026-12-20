#!/usr/bin/env bash
# Régression santé (hermétique, sans Nix, Incus réel ni réseau) :
#   - pas de cascade `is-failed` : un service snapshot/export en échec ne masque
#     plus les sondes suivantes (minuteries, fraîcheur, …) ;
#   - contrôle de `nixlab-assistant.service` dans assistant-01 ;
#   - grâce « jamais sauvegardé » : première observation, maintien, blocage ;
#   - verrou : le contrôle léger est ignoré sans échec (code 0), `--deep` attend
#     de façon bornée puis échoue tant que le verrou reste tenu.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPROOT="$(mktemp -d)"
HOLDER=""
cleanup_tmp() {
  if [ -n "$HOLDER" ]; then
    kill "$HOLDER" 2>/dev/null || true
    wait "$HOLDER" 2>/dev/null || true
  fi
  rm -rf -- "$TMPROOT"
}
trap cleanup_tmp EXIT

BIN="$TMPROOT/bin"
CALLS="$TMPROOT/calls.log"
OUT="$TMPROOT/out.log"
ERR="$TMPROOT/err.log"
mkdir -p "$BIN" "$TMPROOT/home"

export PATH="$BIN:$PATH"
export HOME="$TMPROOT/home"
export TEST_CALLS="$CALLS"
export LOG_PREFIX=health
export NIXLAB_HEALTH_STATE_FILE="$TMPROOT/health-state.env"
export NIXLAB_BACKUP_STATE_FILE="$TMPROOT/backup-state.env"
export NIXLAB_BACKUP_CONF_FILE="$TMPROOT/backup.conf"
export NIXLAB_TAILSCALE_AUTHKEY_FILE="$TMPROOT/tailscale.authkey.absent"
export NIXLAB_HEALTH_LOCK_FILE="$TMPROOT/health.lock"
export VAULT_INSTANCE="vault-01"
export ASSISTANT_INSTANCE="assistant-01"
export MAX_LIGHT_AGE=2700
export MAX_DEEP_AGE=648000
export MAX_WATCHDOG_AGE=1200
export MAX_SNAPSHOT_AGE=7200
export MAX_ARCHIVE_AGE=93600
: > "$NIXLAB_HEALTH_STATE_FILE"
: > "$NIXLAB_BACKUP_STATE_FILE"
: > "$NIXLAB_HEALTH_LOCK_FILE"

# --- Doublures minimales -----------------------------------------------------
cat > "$BIN/sudo" <<'EOF'
#!/usr/bin/env bash
{ printf 'sudo'; printf ' %q' "$@"; printf '\n'; } >> "${TEST_CALLS:-/dev/null}"
[ "$#" -gt 0 ] || exit 0
"$@"
EOF

cat > "$BIN/systemctl" <<'EOF'
#!/usr/bin/env bash
{ printf 'systemctl'; printf ' %q' "$@"; printf '\n'; } >> "${TEST_CALLS:-/dev/null}"
cmd="${1:-}"; shift || true
case "$cmd" in
  is-active)
    # Unités hôtes actives dans ce scénario ; l'assistant est testé via incus.
    exit 0
    ;;
  is-failed)
    # Simule des unités planifiées en échec : l'ancien code mourait ici.
    unit="${!#}"
    case "$unit" in
      nixlab-vault-snapshot.service|nixlab-vault-export.service) exit 0 ;;
      *) exit 1 ;;
    esac
    ;;
  show)
    case " $* " in
      *" LastTriggerUSec "*|*" ActiveEnterTimestamp "*)
        printf '@%s\n' "$(date -u +%s)" ;;
      *" ExecMainStatus "*) printf '1\n' ;;
      *) printf '\n' ;;
    esac
    ;;
  *)
    exit 0
    ;;
esac
EOF

cat > "$BIN/incus" <<'EOF'
#!/usr/bin/env bash
{ printf 'incus'; printf ' %q' "$@"; printf '\n'; } >> "${TEST_CALLS:-/dev/null}"
[ "${1:-}" = exec ] || exit 0
inst="$2"; shift 2
[ "${1:-}" = -- ] && shift
sub="${1:-}"; shift || true
if [ "$sub" = systemctl ]; then
  case " $* " in
    *" is-system-running "*)
      if [ "$inst" = "vault-01" ]; then printf 'running\n'; exit 0; fi
      exit 1
      ;;
    *" nixlab-assistant.service "*)
      if [ "${TEST_ASSISTANT_ACTIVE:-1}" = 1 ]; then exit 0; fi
      printf 'inactive\n'
      exit 3
      ;;
    *" vaultwarden "*) exit 0 ;;
  esac
fi
exit 0
EOF

# Commandes requises par health_require_tools mais non sollicitées ici.
for tool in curl ss openssl tailscale; do
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$BIN/$tool"
done
chmod +x "$BIN"/*

fail() { printf 'ECHEC health: %s\n' "$*" >&2; exit 1; }
assert_contains() {
  if ! grep -Fq -- "$2" "$1"; then
    printf -- '--- contenu de %s ---\n' "$1" >&2
    cat "$1" >&2
    fail "$3 (attendu : $2 dans $1)"
  fi
}
assert_not_contains() {
  ! grep -Fq -- "$2" "$1" || fail "$3 (inattendu : $2 dans $1)"
}

# Exécute une fonction de health.sh dans un sous-shell : die (exit 1) n'arrête
# pas le test, et les variables globales de health.sh restent isolées.
run_fn() { # run_fn <fonction> [arguments...]
  local fn="$1" rc=0
  shift
  (
    # shellcheck source=/dev/null
    . "$ROOT/scripts/lib.sh"
    # shellcheck source=/dev/null
    . "$ROOT/scripts/health.sh"
    "$fn" "$@"
  ) >"$OUT" 2>"$ERR" || rc=$?
  return "$rc"
}

now="$(date -u +%s)"

# --- 1. Un service planifié en échec ne masque plus les autres sondes --------
printf 'LAST_DEEP_OK_EPOCH=%s\n' "$now" > "$NIXLAB_HEALTH_STATE_FILE"
cat > "$NIXLAB_BACKUP_CONF_FILE" <<'EOF'
[lan]
type = smb
host = nas.invalid
path = lan/vaultwarden
EOF
{
  printf 'LAST_SNAPSHOT_EPOCH=%s\n' "$now"
  printf 'LAST_EXPORT_LAN_EPOCH=%s\n' "$now"
} > "$NIXLAB_BACKUP_STATE_FILE"
: > "$CALLS"
if ! run_fn health_check_scheduled_tasks 0; then
  cat "$OUT" "$ERR" >&2
  fail "un service planifié en échec ne doit plus faire échouer health_check_scheduled_tasks"
fi
assert_contains "$OUT" "OK : minuterie nixlab-health.timer active" \
  "les minuteries doivent rester contrôlées malgré un service en échec"
assert_contains "$OUT" "OK : dernier contrôle approfondi réussi" \
  "le dernier contrôle approfondi réussi doit rester contrôlé"
assert_not_contains "$CALLS" "is-failed" \
  "la santé ne doit plus interroger is-failed (cascade supprimée)"
if ! run_fn health_check_backup_freshness; then
  cat "$OUT" "$ERR" >&2
  fail "la fraîcheur des sauvegardes doit rester joignable après les minuteries"
fi
assert_contains "$OUT" "OK : dernier snapshot local enregistré" \
  "la fraîcheur du snapshot doit être contrôlée après les minuteries"
assert_contains "$OUT" "OK : dernière archive lan enregistrée" \
  "la fraîcheur de chaque cible active doit être contrôlée"

# La fraîcheur reste bloquante : le retrait de is-failed ne masque pas un vrai retard.
printf 'LAST_SNAPSHOT_EPOCH=%s\n' "$((now - 9000))" > "$NIXLAB_BACKUP_STATE_FILE"
if run_fn health_check_backup_freshness; then
  fail "un snapshot local périmé doit rester bloquant"
fi
assert_contains "$ERR" "dernier snapshot local trop ancien" \
  "un snapshot local périmé doit être signalé comme trop ancien"

# --- 2. Contrôle de nixlab-assistant.service dans assistant-01 ---------------
export TEST_ASSISTANT_ACTIVE=1
if ! run_fn health_check_services; then
  cat "$OUT" "$ERR" >&2
  fail "health_check_services doit réussir quand nixlab-assistant est actif"
fi
assert_contains "$OUT" "OK : nixlab-assistant actif dans assistant-01" \
  "le service assistant actif doit être contrôlé"
export TEST_ASSISTANT_ACTIVE=0
if run_fn health_check_services; then
  fail "un service nixlab-assistant inactif doit faire échouer health_check_services"
fi
assert_contains "$ERR" "service nixlab-assistant inactif dans assistant-01" \
  "l'échec du service assistant doit être explicite"
export TEST_ASSISTANT_ACTIVE=1

# --- 3. Grâce « jamais sauvegardé » ------------------------------------------
: > "$NIXLAB_HEALTH_STATE_FILE"
if ! run_fn _health_check_missing MISSING_SNAPSHOT_SINCE "snapshot local" 7200; then
  cat "$OUT" "$ERR" >&2
  fail "la première observation d'absence doit être une simple grâce"
fi
assert_contains "$OUT" "première absence observée" \
  "la première observation d'absence doit être journalisée"
assert_contains "$NIXLAB_HEALTH_STATE_FILE" "MISSING_SNAPSHOT_SINCE=" \
  "la première observation d'absence doit être mémorisée"
if ! run_fn _health_check_missing MISSING_SNAPSHOT_SINCE "snapshot local" 7200; then
  cat "$OUT" "$ERR" >&2
  fail "l'absence dans la grâce ne doit pas bloquer"
fi
assert_contains "$OUT" "encore dans la grâce" \
  "l'absence dans la grâce doit être signalée sans blocage"
printf 'MISSING_SNAPSHOT_SINCE=%s\n' "$(( $(date -u +%s) - 9000 ))" > "$NIXLAB_HEALTH_STATE_FILE"
if run_fn _health_check_missing MISSING_SNAPSHOT_SINCE "snapshot local" 7200; then
  fail "une absence prolongée au-delà de la grâce doit bloquer"
fi
assert_contains "$ERR" "aucun snapshot local enregistré depuis" \
  "l'absence prolongée doit produire une erreur explicite"

# --- 4. Verrou : léger ignoré sans échec, --deep borne puis échoue -----------
: > "$NIXLAB_HEALTH_LOCK_FILE"
READY="$TMPROOT/lock.ready"
bash -c 'exec 9>"$1"; flock -x 9 || exit 1; : > "$2"; exec sleep 30' \
  _ "$NIXLAB_HEALTH_LOCK_FILE" "$READY" &
HOLDER=$!
waited=0
while [ ! -f "$READY" ] && [ "$waited" -lt 100 ]; do
  sleep 0.1
  waited=$((waited + 1))
done
[ -f "$READY" ] || fail "le verrou de test n'a pas été acquis"
if flock -n "$NIXLAB_HEALTH_LOCK_FILE" true 2>/dev/null; then
  fail "le verrou de test devrait être tenu par le processus d'arrière-plan"
fi

: > "$CALLS"
if ! run_fn nixlab_health_main; then
  cat "$OUT" "$ERR" >&2
  fail "le contrôle léger doit être ignoré sans échec quand le verrou est tenu"
fi
assert_contains "$OUT" "contrôle ignoré sans échec" \
  "le contrôle léger ignoré doit être journalisé"
assert_not_contains "$CALLS" "incus" \
  "le contrôle léger ignoré ne doit lancer aucune sonde"

export NIXLAB_HEALTH_DEEP_LOCK_WAIT=1
start=$SECONDS
if run_fn nixlab_health_main --deep; then
  fail "le contrôle approfondi doit échouer quand le verrou reste tenu"
fi
elapsed=$((SECONDS - start))
assert_contains "$ERR" "encore tenu après 1s" \
  "le contrôle approfondi doit échouer explicitement après une attente bornée"
[ "$elapsed" -le 10 ] || fail "l'attente du verrou --deep n'est pas bornée (${elapsed}s)"

kill "$HOLDER" 2>/dev/null || true
wait "$HOLDER" 2>/dev/null || true
HOLDER=""
if ! run_fn health_lock_acquire 0; then
  cat "$OUT" "$ERR" >&2
  fail "le verrou doit être libéré à la fin du détenteur"
fi

printf 'OK health : pas de cascade is-failed, assistant contrôlé, grâce et verrou --deep validés (hermétique)\n'
