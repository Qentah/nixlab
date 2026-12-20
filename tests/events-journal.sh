#!/usr/bin/env bash
# Régression locale du journal d'événements et de l'archiveur.
#
# À exécuter depuis la racine du dépôt (bash, jq ; aucun Nix réel, aucun envoi
# Telegram, aucun systemd démarré) :
#   bash tests/events-journal.sh
# `nix` est remplacé par une doublure locale des constantes du flake ; le
# dossier d'événements est dans un répertoire temporaire supprimé en sortie.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
for tool in jq base64 mktemp; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ECHEC: outil requis introuvable : $tool" >&2; exit 1; }
done

WORK="$(mktemp -d)" || exit 1
RELAY_PID=""
cleanup() {
  if [ -n "$RELAY_PID" ]; then
    kill "$RELAY_PID" 2>/dev/null || true
    wait "$RELAY_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "ECHEC: $*" >&2; exit 1; }
pass() { echo "OK: $*"; }
wait_until() { # <description> <commande...>
  local desc="$1"
  shift
  for _ in $(seq 1 100); do
    if "$@"; then return 0; fi
    sleep 0.2
  done
  fail "$desc (délai dépassé)"
}
inbox_empty() { [ -z "$(find "$WORK/events/inbox" -name '*.json' -print -quit)" ]; }

mkdir -p "$WORK/bin" "$WORK/events/inbox" "$WORK/events/archive" "$WORK/events/dead-letter"
# Comme tmpfiles sur l'hôte : dossier partagé setgid lisible par l'assistant.
chmod 2775 "$WORK/events" "$WORK/events/inbox" "$WORK/events/archive" "$WORK/events/dead-letter"

# Doublure hermétique de `nix eval --raw --impure --file scripts/facts.nix` :
# mêmes constantes que modules/common.nix, sans Nix ni évaluation du flake.
cat > "$WORK/bin/nix" <<'FAKE'
#!/usr/bin/env bash
cat <<'FACTS'
: "${BRIDGE:="incusbr0"}"
: "${SUBNET:="10.20.10.0/24"}"
: "${GATEWAY:="10.20.10.1"}"
: "${VAULT_IP:="10.20.10.20"}"
: "${HOST_LAN_IP:="10.64.1.127"}"
: "${VAULT_INSTANCE:="vault-01"}"
: "${ASSISTANT_INSTANCE:="assistant-01"}"
: "${VAULTWARDEN_PORT:="8222"}"
: "${INCUS_UI_PORT:="8443"}"
: "${IMAGE_ALIAS:="nixlab-nixos"}"
: "${VOLUME_NAME:="nixlab-vaultwarden"}"
: "${POOL:="nixlab-btrfs"}"
: "${SNAPSHOT_PREFIX:="nixlab-hourly"}"
: "${FULL_PREFIX:="nixlab-vaultwarden-full"}"
: "${LOCAL_KEEP:="168"}"
: "${MAX_SNAPSHOT_AGE:="7200"}"
: "${MAX_ARCHIVE_AGE:="93600"}"
: "${DISK_WARN_PERCENT:="80"}"
: "${DISK_CRITICAL_PERCENT:="90"}"
: "${TLS_WARN_DAYS:="14"}"
: "${MAX_LIGHT_AGE:="2700"}"
: "${MAX_DEEP_AGE:="648000"}"
: "${MAX_WATCHDOG_AGE:="1200"}"
: "${NOTIFY_COOLDOWN_SECONDS:="21600"}"
: "${EVENTS_DIR:="/var/lib/nixlab-events"}"
: "${EVENT_ARCHIVE_DAYS:="30"}"
: "${ADMIN_USER:="admin"}"
: "${VAULT_PUBLIC_URL:="https://vault.nixlab.qenta.fr:443"}"
: "${INCUS_PUBLIC_URL:="https://incus.nixlab.qenta.fr:8443"}"
FACTS
FAKE
chmod +x "$WORK/bin/nix"

export PATH="$WORK/bin:$PATH"
export NIXLAB_EVENTS_DIR="$WORK/events"
export NIXLAB_EVENT_RELAY_POLL_SECONDS=1
export EVENT_ARCHIVE_DAYS=30

# --- 1. publication et schéma du journal -----------------------------------
echo "=== 1. publication (health.ok, unit.failed avec causes) ==="
bash scripts/event.sh publish health.ok nixlab-health.service >/dev/null
bash scripts/event.sh publish unit.failed nixlab-health.service "cause <&> test" "deuxième cause" >/dev/null 2>&1 || true
# publish n'accepte pas result/exec_status : on utilise trap si un unité existe,
# sinon on complète le JSON de test avec jq.
bash scripts/event.sh publish health.ok nixlab-health.service >/dev/null
ok_file="$(grep -l '"kind":"health.ok"' "$WORK/events/inbox"/*.json | head -n 1)"
[ -n "$ok_file" ] || fail "événement health.ok absent de inbox"
jq -e '.schema == 1 and .kind == "health.ok" and .source == "nixlab-health.service"
  and .host != "" and (.ts | type == "number") and (.causes | type == "array")' "$ok_file" >/dev/null \
  || fail "schéma health.ok invalide"
[ "$(wc -l < "$ok_file")" -eq 1 ] || fail "événement non stocké sur une ligne"
pass "health.ok publié atomiquement, JSON schema 1 valide"

if { command -v systemctl >/dev/null 2>&1 && systemctl show -p LoadState --value nixlab-health.service >/dev/null 2>&1; } \
  && [ "$(systemctl show -p LoadState --value nixlab-health.service)" = "loaded" ]; then
  bash scripts/event.sh trap nixlab-health.service >/dev/null
  trap_file="$(grep -l '"kind":"unit.failed"' "$WORK/events/inbox"/*.json | head -n 1)"
  [ -n "$trap_file" ] || fail "événement trap absent"
  jq -e '.kind == "unit.failed" and .source == "nixlab-health.service"
    and (.result | type == "string") and (.causes | type == "array")' "$trap_file" >/dev/null \
    || fail "schéma trap invalide"
  pass "trap a publié unit.failed avec les champs systemd"
else
  pass "trap ignoré (unité systemd de test absente)"
fi

# --- 2. relais archiveur sous umask restrictif : modes et lisibilité --------
echo "=== 2. relais archiveur : archivage de tous les faits, dead-letter, modes ==="
# Umask restrictif (celui de l'ancien service) : le relais doit produire des
# dossiers AAAA/MM en 2775 et les faits déplacés rester en 0644, lisibles par
# l'assistant monté en lecture seule sous un UID décalé.
( umask 0077; exec bash scripts/event-relay.sh ) > "$WORK/relay.log" 2>&1 &
RELAY_PID=$!
for _ in $(seq 1 50); do grep -q 'relais démarré' "$WORK/relay.log" 2>/dev/null && break; sleep 0.2; done
grep -q 'relais démarré' "$WORK/relay.log" || { cat "$WORK/relay.log" >&2; fail "relais non démarré"; }

wait_until "inbox vidé après démarrage du relais" inbox_empty
archive_root="$WORK/events/archive"
year_dir="$archive_root/$(date -u +%Y)"
month_dir="$year_dir/$(date -u +%m)"
[ -d "$month_dir" ] || fail "dossier d'archive AAAA/MM absent : $month_dir"
grep -q '"kind":"health.ok"' "$month_dir"/*.json || fail "health.ok absent de l'archive"
[ "$(stat -c '%a' "$archive_root")" = "2775" ] || fail "mode de archive/ inattendu : $(stat -c '%a' "$archive_root")"
[ "$(stat -c '%a' "$year_dir")" = "2775" ] || fail "mode du dossier année inattendu : $(stat -c '%a' "$year_dir") (2775 attendu sous umask restrictif)"
[ "$(stat -c '%a' "$month_dir")" = "2775" ] || fail "mode du dossier mois inattendu : $(stat -c '%a' "$month_dir") (2775 attendu sous umask restrictif)"
archived_file="$(find "$month_dir" -maxdepth 1 -type f -name '*.json' | head -n 1)"
[ -n "$archived_file" ] || fail "aucun fait archivé dans $month_dir"
[ "$(stat -c '%a' "$archived_file")" = "644" ] || fail "mode du fait archivé inattendu : $(stat -c '%a' "$archived_file") (0644 attendu)"
# Lecture effective par le propriétaire + bits « other » r/x vérifiés ci-dessus.
[ -r "$archived_file" ] || fail "fait archivé illisible"
pass "relais sous umask 0077 : archive/AAAA/MM en 2775, faits déplacés en 0644 lisibles"

# health.ok et unit.failed sont tous deux archivés sans envoi
: > "$WORK/events/inbox/.keep"
# Publication sous umask restrictif : event.sh doit produire des faits 0644
# (lisibles par l'assistant) que le déplacement du relais conserve tels quels.
( umask 0077; bash scripts/event.sh publish health.ok nixlab-health.service >/dev/null )
( umask 0077; bash scripts/event.sh publish unit.failed nixlab-relay-test.service "cause test" >/dev/null )
wait_until "archivage de health.ok et unit.failed" inbox_empty
grep -q '"kind":"health.ok"' "$month_dir"/*.json || fail "health.ok absent de l'archive"
grep -q '"kind":"unit.failed"' "$month_dir"/*.json || fail "unit.failed absent de l'archive"
while IFS= read -r archived; do
  [ -n "$archived" ] || continue
  [ "$(stat -c '%a' "$archived")" = "644" ] || fail "fait archivé non lisible (0644 attendu) : $archived ($(stat -c '%a' "$archived"))"
done < <(find "$month_dir" -maxdepth 1 -type f -name '*.json')
pass "health.ok et unit.failed archivés sans notification par le relais"

# JSON invalide → dead-letter
printf '{"schema":1,"kind":\n' > "$WORK/events/inbox/zzzz-invalide.json"
wait_until "déplacement en dead-letter" test -f "$WORK/events/dead-letter/zzzz-invalide.json"
pass "événement invalide isolé en dead-letter"

kill "$RELAY_PID" 2>/dev/null || true
wait "$RELAY_PID" 2>/dev/null || true
RELAY_PID=""

echo "TOUS LES TESTS DU JOURNAL D'ÉVÉNEMENTS SONT PASSÉS"
