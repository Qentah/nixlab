#!/usr/bin/env bash
# Régression cleanup (hermétique) : les deux conteneurs NixOS sont élagués
# (courante + précédente conservées, puis GC), et seul assistant-01 perd son
# cache npm régénérable. Aucune dépendance à Nix ni /nix : le profil de l'hôte
# et ceux des conteneurs sont de faux liens dans $TMPROOT (NIXLAB_PROFILES_DIR),
# et la doublure incus refuse tout chemin de lien inexistant (test -L réel).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMPROOT"' EXIT

WORK="$TMPROOT/repo"
BIN="$TMPROOT/bin"
STATE="$TMPROOT/state"
PROFILES="$TMPROOT/profiles"
mkdir -p "$WORK/scripts" "$BIN" "$STATE" "$TMPROOT/home" "$PROFILES"
cp "$ROOT/scripts/cleanup.sh" "$ROOT/scripts/lab.env" "$ROOT/scripts/lib.sh" "$WORK/scripts/"

# Faux profils : générations 1 à 7, hôte courant = 5, vault-01 courant = 4,
# assistant-01 courant = 7. Aucun /nix n'est créé ni lu.
for n in 1 2 3 4 5 6 7; do
  ln -s "/nix/store/gen-$n" "$PROFILES/system-$n-link"
done
ln -s "system-5-link" "$PROFILES/system"

cat > "$BIN/nix" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = eval ]; then
  cat <<'VARS'
: "${BRIDGE:=incusbr0}"
: "${SUBNET:=10.20.10.0/24}"
: "${GATEWAY:=10.20.10.1}"
: "${VAULT_IP:=10.20.10.20}"
: "${HOST_LAN_IP:=127.0.0.1}"
: "${VAULT_INSTANCE:=vault-01}"
: "${ASSISTANT_INSTANCE:=assistant-01}"
: "${VAULTWARDEN_PORT:=8222}"
: "${INCUS_UI_PORT:=8443}"
: "${IMAGE_ALIAS:=nixlab-nixos}"
: "${VOLUME_NAME:=nixlab-vaultwarden}"
: "${POOL:=nixlab-btrfs}"
: "${SNAPSHOT_PREFIX:=nixlab-hourly}"
: "${FULL_PREFIX:=nixlab-vaultwarden-full}"
: "${LOCAL_KEEP:=168}"
: "${MAX_SNAPSHOT_AGE:=7200}"
: "${MAX_ARCHIVE_AGE:=93600}"
: "${MAX_LIGHT_AGE:=2700}"
: "${MAX_DEEP_AGE:=648000}"
: "${MAX_WATCHDOG_AGE:=1200}"
: "${DISK_WARN_PERCENT:=80}"
: "${DISK_CRITICAL_PERCENT:=90}"
: "${TLS_WARN_DAYS:=14}"
: "${NOTIFY_COOLDOWN_SECONDS:=21600}"
: "${EVENTS_DIR:=/var/lib/nixlab-events}"
: "${EVENT_ARCHIVE_DAYS:=30}"
: "${ADMIN_USER:=admin}"
: "${VAULT_PUBLIC_URL:=https://vault.nixlab.qenta.fr:443}"
: "${INCUS_PUBLIC_URL:=https://incus.nixlab.qenta.fr:8443}"
VARS
  exit 0
fi
exit 0
EOF

cat > "$BIN/sudo" <<'EOF'
#!/usr/bin/env bash
{ printf 'sudo'; printf ' %q' "$@"; printf '\n'; } >> "$TEST_CALLS"
if [ "${1:-}" = incus ]; then
  shift
  exec "$TEST_INCUS" "$@"
fi
exit 0
EOF

cat > "$BIN/incus" <<'EOF'
#!/usr/bin/env bash
{ printf 'incus'; printf ' %q' "$@"; printf '\n'; } >> "$TEST_CALLS"
cmd="${1:-}"; shift || true
case "$cmd" in
  list)
    if [ "${1:-}" = --format ]; then
      printf '[{"status":"Running","config":{"volatile.base_image":"img"}},{"status":"Running","config":{"volatile.base_image":"img"}}]\n'
    elif [ "${1:-}" = "${TEST_STOPPED_INSTANCE:-__none__}" ]; then
      printf '[{"status":"Stopped"}]\n'
    else
      printf '[{"status":"Running"}]\n'
    fi
    ;;
  image)
    printf '[]\n'
    ;;
  exec)
    inst="$1"; shift
    [ "${1:-}" = -- ] && shift
    sub="${1:-}"; shift || true
    case "$sub" in
      readlink)
        if [ "${1:-}" = -f ]; then
          case "${2:-}" in
            /run/current-system) printf '/nix/store/runtime\n' ;;
            */profiles/system|/nix/var/nix/profiles/system)
              if [ "$inst" = "${TEST_DESYNC_INSTANCE:-__none__}" ]; then
                printf '/nix/store/old-profile\n'
              else
                printf '/nix/store/runtime\n'
              fi
              ;;
            *) exit 1 ;;
          esac
        elif [[ "${1:-}" == */profiles/system || "${1:-}" == /nix/var/nix/profiles/system ]]; then
          if [ "$inst" = assistant-01 ]; then printf 'system-7-link\n'; else printf 'system-4-link\n'; fi
        else
          exit 1
        fi
        ;;
      ls)
        # Le dossier de profils passé par cleanup.sh doit exister réellement.
        [ -d "${1:-}" ] || { printf 'dossier de profils absent: %s\n' "${1:-}" >&2; exit 1; }
        ls "${1:-}"
        ;;
      nix-env|nix|rm)
        exit 0
        ;;
      test)
        # Doublure stricte : un lien testé doit exister réellement sur le
        # disque (fait échouer l'ancien chemin « system-system-N-link »).
        case "${1:-}" in
          -L)
            [ -L "${2:-}" ] || { printf 'lien absent: %s\n' "${2:-}" >&2; exit 1; }
            ;;
          -e)
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
        ;;
      *)
        printf 'incus exec inattendu: %s %s %s\n' "$inst" "$sub" "$*" >&2
        exit 90
        ;;
    esac
    ;;
  *)
    printf 'incus inattendu: %s\n' "$cmd" >&2
    exit 90
    ;;
esac
EOF
chmod +x "$BIN/nix" "$BIN/sudo" "$BIN/incus"

fail() { printf 'ECHEC cleanup: %s\n' "$*" >&2; exit 1; }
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
run_cleanup() {
  local calls="$1" out="$2" err="$3"
  shift 3
  PATH="$BIN:$PATH" HOME="$TMPROOT/home" TEST_CALLS="$calls" TEST_INCUS="$BIN/incus" \
    NIXLAB_PROFILES_DIR="$PROFILES" \
    TEST_DESYNC_INSTANCE="${TEST_DESYNC_INSTANCE:-__none__}" TEST_STOPPED_INSTANCE="${TEST_STOPPED_INSTANCE:-__none__}" \
    bash "$WORK/scripts/cleanup.sh" "$@" >"$out" 2>"$err"
}

DRY_CALLS="$TMPROOT/dry.calls"; RUN_CALLS="$TMPROOT/run.calls"
DRY_OUT="$TMPROOT/dry.out"; DRY_ERR="$TMPROOT/dry.err"
RUN_OUT="$TMPROOT/run.out"; RUN_ERR="$TMPROOT/run.err"

if ! run_cleanup "$DRY_CALLS" "$DRY_OUT" "$DRY_ERR" --dry-run; then
  cat "$DRY_OUT" "$DRY_ERR" >&2
  fail "le dry-run a échoué"
fi
assert_contains "$DRY_OUT" "générations NixOS hôte : courante=5, précédente conservée=4, à supprimer=1 2 3" \
  "le plan hôte doit garder les générations 4 et 5"
assert_contains "$DRY_OUT" "générations NixOS assistant-01 : courante=7, précédente conservée=6, à supprimer=1 2 3 4 5" \
  "le plan assistant-01 doit garder les générations 6 et 7"
assert_contains "$DRY_OUT" "générations NixOS vault-01 : courante=4, précédente conservée=3, à supprimer=1 2" \
  "le plan vault-01 doit garder les générations 3 et 4"
assert_contains "$DRY_OUT" "supprimerait le cache npm régénérable assistant-01:/var/lib/nixlab-assistant/.npm/_cacache" \
  "le dry-run doit annoncer le cache npm"
assert_not_contains "$DRY_CALLS" "incus exec assistant-01 -- nix-env" \
  "le dry-run ne doit pas supprimer de génération dans assistant-01"
assert_not_contains "$DRY_CALLS" "incus exec assistant-01 -- nix store gc" \
  "le dry-run ne doit pas lancer le GC dans assistant-01"
assert_not_contains "$DRY_CALLS" "incus exec assistant-01 -- rm -rf" \
  "le dry-run ne doit pas supprimer le cache npm"
assert_not_contains "$DRY_CALLS" "sudo nix-env" \
  "le dry-run ne doit pas supprimer de génération hôte"

if ! run_cleanup "$RUN_CALLS" "$RUN_OUT" "$RUN_ERR"; then
  cat "$RUN_OUT" "$RUN_ERR" >&2
  fail "le nettoyage a échoué"
fi
assert_contains "$RUN_CALLS" "incus exec assistant-01 -- nix-env --profile $PROFILES/system --delete-generations 1 2 3 4 5" \
  "assistant-01 doit supprimer les générations 1 à 5"
assert_contains "$RUN_CALLS" "incus exec vault-01 -- nix-env --profile $PROFILES/system --delete-generations 1 2" \
  "vault-01 doit supprimer les générations 1 et 2"
# Vérification réelle des chemins de liens (chemin corrigé, jamais doublé).
assert_contains "$RUN_CALLS" "incus exec assistant-01 -- test -L $PROFILES/system-7-link" \
  "assistant-01 doit vérifier le lien réel de la génération courante 7"
assert_contains "$RUN_CALLS" "incus exec assistant-01 -- test -L $PROFILES/system-6-link" \
  "assistant-01 doit vérifier le lien réel de la génération précédente 6"
assert_contains "$RUN_CALLS" "incus exec vault-01 -- test -L $PROFILES/system-4-link" \
  "vault-01 doit vérifier le lien réel de la génération courante 4"
assert_contains "$RUN_CALLS" "incus exec vault-01 -- test -L $PROFILES/system-3-link" \
  "vault-01 doit vérifier le lien réel de la génération précédente 3"
assert_not_contains "$RUN_CALLS" "system-system-" \
  "le chemin de lien ne doit jamais être doublé (system-system-N-link)"
assert_contains "$RUN_CALLS" "sudo nix-env --profile $PROFILES/system --delete-generations 1 2 3" \
  "l'hôte doit supprimer les générations 1 à 3"
assert_contains "$RUN_CALLS" "incus exec assistant-01 -- rm -rf -- /var/lib/nixlab-assistant/.npm/_cacache" \
  "assistant-01 doit purger son cache npm"
assert_contains "$RUN_CALLS" "incus exec assistant-01 -- rm -rf -- /var/lib/nixlab-assistant/.npm/_logs" \
  "assistant-01 doit purger ses journaux npm"
assert_contains "$RUN_CALLS" "incus exec assistant-01 -- nix store gc" \
  "assistant-01 doit lancer son GC"
assert_contains "$RUN_CALLS" "incus exec vault-01 -- nix store gc" \
  "vault-01 doit lancer son GC"
assert_not_contains "$RUN_CALLS" "incus exec vault-01 -- rm -rf" \
  "vault-01 ne doit pas recevoir le nettoyage npm"

del_line="$(grep -Fn "incus exec assistant-01 -- nix-env --profile $PROFILES/system --delete-generations 1 2 3 4 5" "$RUN_CALLS" | cut -d: -f1 | head -1)"
gc_line="$(grep -Fn 'incus exec assistant-01 -- nix store gc' "$RUN_CALLS" | cut -d: -f1 | head -1)"
[ "$del_line" -lt "$gc_line" ] || fail "le GC assistant-01 doit suivre la suppression des générations"

SYNC_CALLS="$TMPROOT/sync.calls"; SYNC_OUT="$TMPROOT/sync.out"; SYNC_ERR="$TMPROOT/sync.err"
if ! TEST_DESYNC_INSTANCE=vault-01 run_cleanup "$SYNC_CALLS" "$SYNC_OUT" "$SYNC_ERR" --dry-run; then
  cat "$SYNC_OUT" "$SYNC_ERR" >&2
  fail "le dry-run avec profil désynchronisé a échoué"
fi
assert_contains "$SYNC_OUT" "générations NixOS vault-01 : courante=5, précédente conservée=4, à supprimer=1 2 3" \
  "le dry-run désynchronisé doit simuler la génération N+1"
assert_not_contains "$SYNC_CALLS" "incus exec vault-01 -- nix-env" \
  "le dry-run désynchronisé ne doit pas modifier le profil"

STOP_CALLS="$TMPROOT/stop.calls"; STOP_OUT="$TMPROOT/stop.out"; STOP_ERR="$TMPROOT/stop.err"
if ! TEST_STOPPED_INSTANCE=assistant-01 run_cleanup "$STOP_CALLS" "$STOP_OUT" "$STOP_ERR" --dry-run; then
  cat "$STOP_OUT" "$STOP_ERR" >&2
  fail "le dry-run avec assistant-01 arrêté a échoué"
fi
assert_contains "$STOP_ERR" "instance assistant-01 absente ou non démarrée (Stopped)" \
  "une instance arrêtée doit être signalée"
assert_not_contains "$STOP_CALLS" "incus exec assistant-01 --" \
  "aucune commande ne doit être exécutée dans une instance arrêtée"

printf 'OK cleanup : plans et exécution assistant-01/vault-01 validés (hermétique, sans Nix)\n'
