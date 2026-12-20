#!/usr/bin/env bash
# Régression locale du journal d'événements, du relais et du service d'envoi.
#
# À exécuter sur l'hôte NixLab depuis la racine du dépôt (nix + jq requis,
# aucun envoi Telegram réel, aucun systemd démarré) :
#   bash tests/events-journal.sh
# Les binaires `socat` et `curl` sont remplacés par des doublures locales ;
# le dossier d'événements, l'état du relais et le secret Telegram sont dans
# un répertoire temporaire supprimé en sortie.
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
  local desc="$1" i
  shift
  for i in $(seq 1 100); do
    if "$@"; then return 0; fi
    sleep 0.2
  done
  fail "$desc (délai dépassé)"
}

mkdir -p "$WORK/bin" "$WORK/events/inbox"
cat > "$WORK/bin/socat" <<'FAKE'
#!/usr/bin/env bash
cat >> "${FAKE_SOCAT_LOG:?}"
printf '\n' >> "${FAKE_SOCAT_LOG}"
mode="$(cat "${FAKE_SOCAT_MODE_FILE:?}" 2>/dev/null || echo ok)"
if [ "$mode" = "err" ]; then printf 'ERR\n'; else printf 'OK\n'; fi
exit 0
FAKE
cat > "$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
out=""
args=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --output) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s\n' "${args[*]}" >> "${FAKE_CURL_LOG:?}"
if [ "${FAKE_CURL_MODE:-ok}" = "fail" ]; then
  printf '{"ok":false,"description":"refus de test"}' > "$out"
  printf '400'
  exit 0
fi
printf '{"ok":true,"result":{"message_id":1}}' > "$out"
printf '200'
exit 0
FAKE
chmod +x "$WORK/bin/socat" "$WORK/bin/curl"
printf 'TELEGRAM_BOT_TOKEN=123456789:TESTTOKENSECRET\nTELEGRAM_CHAT_ID=987654321\n' > "$WORK/telegram.env"
chmod 0600 "$WORK/telegram.env"

export NIXLAB_SSH_HOST="${NIXLAB_SSH_HOST:-10.64.1.127}"
export PATH="$WORK/bin:/run/current-system/sw/bin:$PATH"
export NIXLAB_EVENTS_DIR="$WORK/events"
export NIXLAB_EVENT_RELAY_STATE_FILE="$WORK/relay-state.env"
export NIXLAB_NOTIFY_SOCKET="$WORK/notify.sock"
export NIXLAB_EVENT_RELAY_POLL_SECONDS=1
export NIXLAB_EVENT_RELAY_RETRY_SECONDS=1
export NOTIFY_COOLDOWN_SECONDS=21600
export EVENT_ARCHIVE_DAYS=30
export FAKE_SOCAT_LOG="$WORK/socat.log"
export FAKE_SOCAT_MODE_FILE="$WORK/socat.mode"
echo ok > "$FAKE_SOCAT_MODE_FILE"
: > "$FAKE_SOCAT_LOG"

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

# --- 2. relais : archive silencieuse, cooldown, retry, dead-letter ---------
echo "=== 2. relais : politique, cooldown, nouvel essai, dead-letter ==="
bash scripts/event-relay.sh > "$WORK/relay.log" 2>&1 &
RELAY_PID=$!
for _ in $(seq 1 50); do grep -q 'relais démarré' "$WORK/relay.log" 2>/dev/null && break; sleep 0.2; done
grep -q 'relais démarré' "$WORK/relay.log" || { cat "$WORK/relay.log" >&2; fail "relais non démarré"; }

# Tous les faits déjà présents (health.ok, trap unit.failed) sont traités :
# le trap éventuel déclenche un envoi (socat), health.ok reste silencieux.
wait_until "inbox vidé après démarrage du relais" test -z "$(find "$WORK/events/inbox" -name '*.json' -print -quit)"
socat_count="$(wc -l < "$FAKE_SOCAT_LOG")"
if [ "$socat_count" -ge 1 ]; then
  grep -q '"kind":"unit.failed"' "$FAKE_SOCAT_LOG" || fail "socat n'a pas reçu l'événement unit.failed"
  pass "unit.failed transmis au service de notification"
fi
silent_before="$(wc -l < "$FAKE_SOCAT_LOG")"

# health.ok silencieux
: > "$WORK/events/inbox/.keep"
bash scripts/event.sh publish health.ok nixlab-health.service >/dev/null
sleep 2.2
[ "$(wc -l < "$FAKE_SOCAT_LOG")" -eq "$silent_before" ] || fail "health.ok ne doit pas réveiller le service d'envoi"
pass "health.ok archivé sans notification"

# unit.failed d'une source jamais notifiée : un seul envoi puis cooldown
bash scripts/event.sh publish unit.failed nixlab-relay-test.service >/dev/null
wait_until "archivage de unit.failed" test -z "$(find "$WORK/events/inbox" -name '*.json' -print -quit)"
after_first="$(wc -l < "$FAKE_SOCAT_LOG")"
[ "$after_first" -eq $((silent_before + 1)) ] || fail "envoi unique attendu (reçu $after_first)"
bash scripts/event.sh publish unit.failed nixlab-relay-test.service >/dev/null
sleep 2.2
[ "$(wc -l < "$FAKE_SOCAT_LOG")" -eq "$after_first" ] || fail "cooldown non respecté (envoi supplémentaire)"
grep -q 'dernière notification\|déjà notifiée\|déjà envoyée' "$WORK/relay.log" || grep -q 'cooldown' "$WORK/relay.log" \
  || fail "journal du relais sans trace de cooldown"
pass "cooldown par source appliqué (deuxième unit.failed ignoré)"

# envoi en échec : l'événement reste dans inbox, puis repart quand OK revient
echo err > "$FAKE_SOCAT_MODE_FILE"
bash scripts/event.sh publish unit.failed nixlab-relay-fault.service >/dev/null
sleep 0.8
[ "$(find "$WORK/events/inbox" -name '*.json' | wc -l)" -ge 1 ] \
  || { echo err > "$FAKE_SOCAT_MODE_FILE"; fail "un échec d'envoi doit conserver l'événement dans inbox"; }
echo ok > "$FAKE_SOCAT_MODE_FILE"
wait_until "archivage après retour en succès" test -z "$(find "$WORK/events/inbox" -name '*.json' -print -quit)"
grep -q '"source":"nixlab-relay-fault.service"' "$WORK/events/archive"/*/*/*.json \
  || fail "événement fautif absent de l'archive"
pass "échec d'envoi conservé puis renvoyé avec succès"

# JSON invalide → dead-letter
printf '{"schema":1,"kind":\n' > "$WORK/events/inbox/zzzz-invalide.json"
wait_until "déplacement en dead-letter" test -f "$WORK/events/dead-letter/zzzz-invalide.json"
pass "événement invalide isolé en dead-letter"

# --- 3. service d'envoi (notify) avec fausse configuration Telegram --------
echo "=== 3. nixlab-notify : rendu, protocole, échappement, jeton hors argv ==="
kill "$RELAY_PID" 2>/dev/null || true
wait "$RELAY_PID" 2>/dev/null || true
RELAY_PID=""
export NIXLAB_TELEGRAM_ENV_FILE="$WORK/telegram.env"
export FAKE_CURL_LOG="$WORK/curl.log"
: > "$FAKE_CURL_LOG"
export FAKE_CURL_MODE=ok

cat > "$WORK/warn.json" <<'JSON'
{"schema":1,"id":"test-warn","ts":1797760000,"host":"homelab-01","kind":"unit.failed","source":"nixlab-health-deep.service","result":"exit-code","exec_status":"2","unit_state":"failed","unit_file_state":"linked","triggered_by":"nixlab-health-deep.timer","causes":["capacité hôte : 81% utilisé","test <&> échappé"]}
JSON
cat > "$WORK/timer.json" <<'JSON'
{"schema":1,"id":"test-timer","ts":1797760001,"host":"homelab-01","kind":"unit.failed","source":"nixlab-health.timer","result":"exit-code","exec_status":"1","unit_state":"failed","unit_file_state":"linked","triggered_by":"","causes":["minuterie inactive"]}
JSON

out="$(bash scripts/notify.sh < "$WORK/warn.json" 2>"$WORK/notify1.err")" || fail "notify a échoué sur un avertissement valide"
[ "$out" = "OK" ] || fail "protocole stdout attendu OK, reçu « $out »"
grep -q 'Avertissement (code 2)' "$FAKE_CURL_LOG" || fail "libellé avertissement code 2 absent"
grep -q 'Planification : <code>nixlab-health-deep.timer</code>' "$FAKE_CURL_LOG" || fail "minuterie déclencheuse absente"
grep -q 'test &lt;&amp;&gt; échappé' "$FAKE_CURL_LOG" || fail "échappement HTML absent"
grep -q 'TESTTOKENSECRET' "$FAKE_CURL_LOG" && fail "le jeton Telegram apparaît dans les arguments de curl"
pass "avertissement deep rendu (HTML échappé, planification, jeton hors argv)"

out="$(bash scripts/notify.sh < "$WORK/timer.json" 2>/dev/null)" || fail "notify a échoué sur une minuterie"
[ "$out" = "OK" ] || fail "protocole stdout attendu OK pour minuterie"
grep -q 'Minuterie en échec' "$FAKE_CURL_LOG" || fail "note de minuterie en échec absente"
pass "minuterie en échec rendue avec sa note"

set +e
out="$(printf '{"schema":1,"kind":"health.ok","source":"x"}' | bash scripts/notify.sh 2>/dev/null)"
rc=$?
set -e
[ "$rc" -eq 1 ] && [ "$out" = "ERR" ] || fail "événement non notifiable : ERR/1 attendu (reçu rc=$rc out=$out)"
pass "événement non notifiable refusé sans envoi"

set +e
out="$(FAKE_CURL_MODE=fail bash scripts/notify.sh < "$WORK/warn.json" 2>"$WORK/notify-fail.err")"
rc=$?
set -e
[ "$rc" -eq 1 ] && [ "$out" = "ERR" ] || fail "refus Telegram : ERR/1 attendu (reçu rc=$rc out=$out)"
pass "refus Telegram propagé au relais (ERR, code 1)"

out="$(bash scripts/notify.sh --test 2>/dev/null)" || fail "notify --test a échoué"
printf '%s\n' "$out" | grep -q 'message de test Telegram envoyé' || fail "notify --test n'a pas journalisé son succès"
pass "notify --test opérationnel sans état"

echo "TOUS LES TESTS DU JOURNAL D'ÉVÉNEMENTS SONT PASSÉS"
