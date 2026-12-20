#!/usr/bin/env bash
# Régression locale de l'assistant NixLab (scripts/assistant.sh).
#
# À exécuter depuis la racine du dépôt (bash, jq, python3 ; aucun Nix réel,
# aucun appel à Telegram, OpenCode Go ni DSH) :
#   bash tests/assistant.sh
# `nix`, `curl`, DSH, `npm` et `timeout` sont remplacés par des doublures dans
# un répertoire temporaire ; le dossier d'événements et l'état sont isolés.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"
for tool in jq python3 base64 mktemp; do
  command -v "$tool" >/dev/null 2>&1 || { echo "ECHEC: outil requis introuvable : $tool" >&2; exit 1; }
done

WORK="$(mktemp -d)" || exit 1
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

fail() { echo "ECHEC: $*" >&2; exit 1; }
pass() { echo "OK: $*"; }
sent_count() { find "$WORK/sent" -maxdepth 1 -name 'msg.*.json' 2>/dev/null | wc -l | tr -d ' '; }
sent_text() { jq -r '.text' "$WORK/sent/msg.$(printf '%03d' "$1").json"; }
dsh_calls() { [ -f "$WORK/dsh/args.log" ] && wc -l < "$WORK/dsh/args.log" | tr -d ' ' || echo 0; }

mkdir -p "$WORK/bin" "$WORK/archive/2026/12" "$WORK/sent" "$WORK/dsh" "$WORK/home"

# Doublure hermétique de `nix eval --raw --impure --file scripts/facts.nix` :
# mêmes constantes que modules/common.nix, sans Nix ni évaluation du flake.
cat > "$WORK/bin/nix" <<'FAKE'
#!/usr/bin/env bash
cat <<'FACTS'
BRIDGE="incusbr0"
SUBNET="10.20.10.0/24"
GATEWAY="10.20.10.1"
VAULT_IP="10.20.10.20"
HOST_LAN_IP="10.64.1.127"
VAULT_INSTANCE="vault-01"
ASSISTANT_INSTANCE="assistant-01"
VAULTWARDEN_PORT="8222"
INCUS_UI_PORT="8443"
IMAGE_ALIAS="nixlab-nixos"
VOLUME_NAME="nixlab-vaultwarden"
POOL="nixlab-btrfs"
SNAPSHOT_PREFIX="nixlab-hourly"
FULL_PREFIX="nixlab-vaultwarden-full"
LOCAL_KEEP="168"
MAX_SNAPSHOT_AGE="7200"
MAX_ARCHIVE_AGE="93600"
DISK_WARN_PERCENT="80"
DISK_CRITICAL_PERCENT="90"
TLS_WARN_DAYS="14"
MAX_LIGHT_AGE="2700"
MAX_DEEP_AGE="648000"
MAX_WATCHDOG_AGE="1200"
NOTIFY_COOLDOWN_SECONDS="21600"
EVENTS_DIR="/var/lib/nixlab-events"
EVENT_ARCHIVE_DAYS="30"
ADMIN_USER="admin"
VAULT_PUBLIC_URL="https://vault.nixlab.qenta.fr:443"
INCUS_PUBLIC_URL="https://incus.nixlab.qenta.fr:8443"
FACTS
FAKE

cat > "$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
cfg="" out="" body="" url=""
# Les arguments ne doivent jamais contenir le jeton (config via /dev/fd).
printf '%s\n' "$*" >> "${FAKE_CURL_ARGS_LOG:?}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --config) cfg="$2"; shift 2 ;;
    -o) out="$2"; shift 2 ;;
    --data-binary) body="${2#@}"; shift 2 ;;
    -H|--max-time) shift 2 ;;
    -sS) shift ;;
    *) shift ;;
  esac
done
url="$(sed -n 's/^url = "//; s/"$//p' "$cfg" | head -n 1)"
[ -n "$out" ] || out=/dev/null
if [[ "$url" == *"/getUpdates"* ]]; then
  printf 'getUpdates %s\n' "$(printf '%s' "$url" | sed -E 's/.*getUpdates//')" >> "${FAKE_TG_LOG:?}"
  if [ ! -e "${FAKE_TG_UPDATES_DONE:?}" ] && [ -s "${FAKE_TG_UPDATES_FILE:?}" ]; then
    cp "${FAKE_TG_UPDATES_FILE}" "$out"
    : > "${FAKE_TG_UPDATES_DONE}"
  else
    printf '{"ok":true,"result":[]}' > "$out"
  fi
  exit 0
fi
if [[ "$url" == *"/sendChatAction"* ]]; then
  printf 'sendChatAction %s\n' "$(jq -r '.action' "$body")" >> "${FAKE_TG_LOG:?}"
  printf '{"ok":true,"result":true}' > "$out"
  exit 0
fi
if [[ "$url" == *"/sendMessage"* ]]; then
  # Panne simulée des seules alertes (le texte « Alerte générée » vient de la
  # doublure DSH pour un événement) : les réponses utilisateur passent.
  if [ -e "${FAKE_TG_FAIL_ALERT_FILE:-/nonexistent}" ] && grep -q 'Alerte générée' "$body"; then
    printf '{"ok":false,"description":"panne simulee"}' > "$out"
    exit 0
  fi
  n="$(find "${FAKE_TG_SENT:?}" -maxdepth 1 -name 'msg.*.json' | wc -l | tr -d ' ')"
  cp "$body" "$FAKE_TG_SENT/msg.$(printf '%03d' "$((n + 1))").json"
  printf 'sendMessage %s\n' "$(jq -r '.text' "$body" | head -n 1)" >> "${FAKE_TG_LOG:?}"
  printf '{"ok":true,"result":{"message_id":1}}' > "$out"
  exit 0
fi
printf '{"ok":false,"description":"url inattendue"}' > "$out"
exit 0
FAKE

cat > "$WORK/bin/fake-dsh" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
prompt="$(cat)"
n="$(find "${FAKE_DSH_DIR:?}" -maxdepth 1 -name 'prompt.*' | wc -l | tr -d ' ')"
n=$((n + 1))
printf '%s\n' "$prompt" > "$FAKE_DSH_DIR/prompt.$(printf '%03d' "$n")"
printf '%s\n' "$*" >> "$FAKE_DSH_DIR/args.log"
# Environnement vu par DSH : drapeaux seulement, jamais la valeur des secrets.
token_flag=absent; chat_flag=absent; key_flag=absent; key_ok=no; token_files=0
if [ -n "${TELEGRAM_BOT_TOKEN:-}" ]; then token_flag=present; fi
if [ -n "${TELEGRAM_CHAT_ID:-}" ]; then chat_flag=present; fi
if [ -n "${OPENCODE_GO_API_KEY:-}" ]; then
  key_flag=present
  if [ "${OPENCODE_GO_API_KEY:-}" = "${FAKE_OPENCODE_KEY:?}" ]; then key_ok=yes; fi
fi
# Pendant l'appel DSH, aucun fichier de l'état ne doit contenir le jeton.
if grep -rqs -- "${FAKE_TG_TOKEN_VALUE:?}" "${NIXLAB_ASSISTANT_HOME:?}" "${DSH_HOME:-/nonexistent}" 2>/dev/null; then
  token_files=1
fi
printf 'call=%s token=%s chat=%s key=%s key_ok=%s token_files=%s\n' \
  "$n" "$token_flag" "$chat_flag" "$key_flag" "$key_ok" "$token_files" >> "$FAKE_DSH_DIR/env.log"
printf '%s\n' "${DSH_PERMISSION_MODE:-}" >> "$FAKE_DSH_DIR/permission-mode-env.log"
sid="session-test-0001"
# Récupère l'identifiant de session explicitement demandé, sinon en crée un.
prev=""
for a in "$@"; do
  if [ "$prev" = "--session-id" ]; then sid="$a"; fi
  prev="$a"
done
if [ -f "${FAKE_DSH_FAIL:?}" ] && grep -q 'panne' "$FAKE_DSH_DIR/prompt.$(printf '%03d' "$n")"; then
  echo "panne simulee" >&2
  exit 1
fi
if grep -q 'Événement NixLab' "$FAKE_DSH_DIR/prompt.$(printf '%03d' "$n")"; then
  text="Alerte générée pour l'événement."
elif grep -q 'Quel est' "$FAKE_DSH_DIR/prompt.$(printf '%03d' "$n")"; then
  text="Le lab est OK d'après le journal."
elif grep -q 'Deuxième' "$FAKE_DSH_DIR/prompt.$(printf '%03d' "$n")"; then
  text="Réponse à la deuxième question."
else
  text="Réponse générique de test."
fi
printf '{"type":"session","sessionId":"%s"}\n' "$sid"
printf '{"type":"final","sessionId":"%s","text":"%s"}\n' "$sid" "$text"
FAKE

cat > "$WORK/bin/npm" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${FAKE_NPM_LOG:?}"
{
  if [ -n "${TELEGRAM_BOT_TOKEN:-}" ]; then echo 'TELEGRAM_BOT_TOKEN=present'; else echo 'TELEGRAM_BOT_TOKEN=absent'; fi
  if [ -n "${TELEGRAM_CHAT_ID:-}" ]; then echo 'TELEGRAM_CHAT_ID=present'; else echo 'TELEGRAM_CHAT_ID=absent'; fi
  if [ -n "${OPENCODE_GO_API_KEY:-}" ]; then echo 'OPENCODE_GO_API_KEY=present'; else echo 'OPENCODE_GO_API_KEY=absent'; fi
} > "${FAKE_NPM_ENV_LOG:?}"
prefix=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --prefix) prefix="$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "$prefix" ]; then
  mkdir -p "$prefix/node_modules/@deepseek-ai/dsh" "$prefix/node_modules/.bin"
  printf '{"version":"0.3.0-rc.4"}\n' > "$prefix/node_modules/@deepseek-ai/dsh/package.json"
  ln -sf "${FAKE_DSH_SCRIPT:?}" "$prefix/node_modules/.bin/dsh"
fi
exit 0
FAKE

REAL_TIMEOUT="$(command -v timeout)"
cat > "$WORK/bin/timeout" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$1" >> "${FAKE_TIMEOUT_LOG:?}"
exec "${FAKE_REAL_TIMEOUT:?}" "$@"
FAKE
chmod +x "$WORK/bin/nix" "$WORK/bin/curl" "$WORK/bin/fake-dsh" "$WORK/bin/npm" "$WORK/bin/timeout"

export PATH="$WORK/bin:$PATH"
export FAKE_TIMEOUT_LOG="$WORK/timeout.log"
export FAKE_REAL_TIMEOUT="$REAL_TIMEOUT"
export NIXLAB_EVENT_ARCHIVE="$WORK/archive"
export NIXLAB_ASSISTANT_HOME="$WORK/home"
export NIXLAB_ASSISTANT_WORKSPACE="$WORK/home/workspace"
export NIXLAB_ASSISTANT_STATE_DIR="$WORK/home/state"
export NIXLAB_ASSISTANT_DSH_DIR="$WORK/home/dsh"
export DSH_HOME="$WORK/dsh-home"
export NIXLAB_ASSISTANT_TEMPLATE_DIR="$REPO_DIR/containers/assistant/dsh"
export NIXLAB_ASSISTANT_DSH_BIN="$WORK/bin/fake-dsh"
export FAKE_DSH_SCRIPT="$WORK/bin/fake-dsh"
export NOTIFY_COOLDOWN_SECONDS=21600
export NIXLAB_ASSISTANT_POLL_TIMEOUT=0
export NIXLAB_ASSISTANT_MAX_LOOPS=1
export NIXLAB_ASSISTANT_LOOP_SLEEP=0
export NIXLAB_ASSISTANT_EVENT_BACKOFF_BASE=60
export TELEGRAM_BOT_TOKEN="123456789:TESTTOKENSECRET"
export TELEGRAM_CHAT_ID="987654321"
export OPENCODE_GO_API_KEY="oc_sk_test_secret"
export FAKE_OPENCODE_KEY="$OPENCODE_GO_API_KEY"
export FAKE_TG_TOKEN_VALUE="$TELEGRAM_BOT_TOKEN"
export FAKE_TG_LOG="$WORK/telegram.log"
export FAKE_TG_SENT="$WORK/sent"
export FAKE_TG_UPDATES_FILE="$WORK/updates.json"
export FAKE_TG_UPDATES_DONE="$WORK/updates.done"
export FAKE_TG_FAIL_ALERT_FILE="$WORK/alert.fail"
export FAKE_CURL_ARGS_LOG="$WORK/curl-args.log"
export FAKE_DSH_DIR="$WORK/dsh"
export FAKE_DSH_FAIL="$WORK/dsh.fail"
export FAKE_NPM_LOG="$WORK/npm.log"
export FAKE_NPM_ENV_LOG="$WORK/npm-env.log"
: > "$FAKE_TG_LOG"
: > "$FAKE_CURL_ARGS_LOG"

add_event() { # <id> <kind> <source> [exec_status]
  local id="$1" kind="$2" source="$3" status="${4:-1}"
  jq -n --arg id "$id" --arg kind "$kind" --arg source "$source" --arg status "$status" \
    '{schema:1,id:$id,ts:1797760000,host:"homelab-01",kind:$kind,source:$source,
      result:"exit-code",exec_status:$status,unit_state:"failed",
      unit_file_state:"linked",triggered_by:"",causes:["cause de test"]}' \
    > "$WORK/archive/2026/12/$id.json"
}

run_assistant() { # <logname>
  local log="$WORK/$1.log" rc=0
  rm -f "$FAKE_TG_UPDATES_DONE"
  rm -f "$NIXLAB_ASSISTANT_STATE_DIR/ready"
  NIXLAB_ASSISTANT_MAX_LOOPS=1 bash scripts/assistant.sh > "$log" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || { cat "$log" >&2; fail "assistant.sh a échoué (rc=$rc) — voir $1.log"; }
  case "$(tr -d '[:space:]' < "$NIXLAB_ASSISTANT_STATE_DIR/ready" 2>/dev/null || true)" in
    ''|*[!0-9]*) fail "marqueur de disponibilité assistant absent ou invalide — voir $1.log" ;;
  esac
}

write_updates() { # <json>
  printf '%s' "$1" > "$FAKE_TG_UPDATES_FILE"
}

no_secret_in_workspace() {
  if grep -rqs -e 'TESTTOKENSECRET' -e 'oc_sk_test_secret' "$WORK" "$DSH_HOME"; then
    fail "un secret de test apparaît dans les fichiers de travail ou la configuration"
  fi
}

# --- 1. amorçage : le passé n'est pas rejoué --------------------------------
echo "=== 1. amorçage du curseur (pas de rejeu de l'archive existante) ==="
add_event "20261220T000000Z-nixlab-health.service-aaaa" health.ok nixlab-health.service 0
rm -f "$FAKE_TG_UPDATES_FILE"
run_assistant "run-init"
[ "$(sent_count)" -eq 0 ] || fail "aucun message ne doit être envoyé au premier démarrage"
[ "$(dsh_calls)" -eq 0 ] || fail "DSH ne doit pas être appelé pour le passé"
grep -q '20261220T000000Z-nixlab-health.service-aaaa' "$WORK/home/state/event-cursor" \
  || fail "curseur d'événements non initialisé au dernier fait archivé"
pass "curseur initialisé sans rejeu ni notification du passé"

# --- 2. messages Telegram : filtrage chat, session, priorité évènements ------
echo "=== 2. messages Telegram + événements (avertissement/erreur seulement) ==="
add_event "20261220T000100Z-nixlab-health.service-bbbb" health.ok nixlab-health.service 0
add_event "20261220T000200Z-nixlab-health.service-cccc" unit.failed nixlab-health.service 2
add_event "20261220T000300Z-nixlab-vault-export.service-dddd" unit.failed nixlab-vault-export.service 1
write_updates '{"ok":true,"result":[
 {"update_id":100,"message":{"message_id":1,"chat":{"id":987654321,"type":"private"},"text":"Quel est l état du lab ?"}},
 {"update_id":101,"message":{"message_id":2,"chat":{"id":111222333,"type":"private"},"date":1797760000,"text":"message ignoré autre chat"}},
 {"update_id":102,"message":{"message_id":3,"chat":{"id":987654321,"type":"private"},"text":"Deuxième question"}}
]}'
run_assistant "run-nominal"
[ "$(sent_count)" -eq 4 ] || { cat "$WORK/telegram.log" >&2; fail "4 messages attendus (2 réponses + 2 alertes), reçu $(sent_count)"; }
[ "$(sent_text 1)" = "Le lab est OK d'après le journal." ] || fail "réponse au premier message utilisateur incorrecte"
[ "$(sent_text 2)" = "Réponse à la deuxième question." ] || fail "réponse au deuxième message utilisateur incorrecte"
grep -q "Alerte générée" "$WORK/sent/msg.003.json" || fail "alerte avertissement absente"
grep -q "Alerte générée" "$WORK/sent/msg.004.json" || fail "alerte erreur absente"
grep -q 'message ignoré autre chat' "$FAKE_TG_LOG" && fail "message d'un autre chat traité"
[ "$(grep -c 'sendChatAction typing' "$FAKE_TG_LOG")" -ge 4 ] \
  || fail "indicateur « en train d'écrire » (sendChatAction typing) absent avant les réponses/alertes"
[ "$(cat "$WORK/home/state/telegram-offset")" -eq 103 ] || fail "offset Telegram non avancé à 103"
[ "$(dsh_calls)" -eq 4 ] || fail "4 appels DSH attendus (2 messages + 2 alertes), reçu $(dsh_calls)"
grep -q 'Quel est l état du lab' "$WORK/dsh/prompt.001" || fail "prompt utilisateur non transmis à DSH"
grep -q '"kind": "unit.failed"' "$WORK/dsh/prompt.003" || fail "événement health.ok notifié à tort"
grep -q '"source": "nixlab-health.service"' "$WORK/dsh/prompt.003" \
  || fail "événement d'avertissement absent du prompt DSH"
grep -q '"source": "nixlab-vault-export.service"' "$WORK/dsh/prompt.004" \
  || fail "événement d'erreur absent du prompt DSH"
grep -q '20261220T000300Z-nixlab-vault-export.service-dddd' "$WORK/home/state/event-cursor" \
  || fail "curseur non avancé après événements"
grep -q -- '--session-id session-test-0001' "$WORK/dsh/args.log" || fail "session DSH non reprise sur les appels suivants"
[ "$(sort -u "$FAKE_TIMEOUT_LOG")" = "900" ] \
  || fail "timeout DSH par défaut attendu à 900 s, reçu : $(sort -u "$FAKE_TIMEOUT_LOG" | tr '\n' ' ')"
[ "$(grep -c -- '--permission-mode danger-full-access' "$WORK/dsh/args.log")" -eq "$(dsh_calls)" ] \
  || fail "opérations hors workspace non autorisées par défaut pour tous les appels DSH"
[ "$(sort -u "$WORK/dsh/permission-mode-env.log")" = "danger-full-access" ] \
  || fail "défaut DSH_PERMISSION_MODE différent de danger-full-access pour les nouvelles sessions"
[ -f "$WORK/home/state/cooldowns/nixlab-health.service-code2" ] || fail "cooldown source+code2 absent"
[ -f "$WORK/home/state/cooldowns/nixlab-vault-export.service-code1" ] || fail "cooldown source+code1 absent"
[ -f "$WORK/home/state/cooldowns/nixlab-health.service" ] && fail "l'ancien cooldown par source seule ne doit plus être utilisé"
pass "messages filtrés par chat, session DSH reprise, seuls unit.failed notifiés (health.ok silencieux)"
pass "timeout DSH par défaut de 900 s et accès complet hors workspace"

# --- 3. cooldown par source+gravité : une escalade code 2 → code 1 passe ----
echo "=== 3. cooldown par source+gravité et escalade code 2 → code 1 ==="
add_event "20261220T000400Z-nixlab-health.service-eeee" unit.failed nixlab-health.service 2
add_event "20261220T000500Z-nixlab-health.service-ffff" unit.failed nixlab-health.service 1
add_event "20261220T000600Z-nixlab-schedule-watchdog.service-gggg" watchdog.ok nixlab-schedule-watchdog.service 0
rm -f "$FAKE_TG_UPDATES_FILE"
call_before="$(dsh_calls)"
run_assistant "run-cooldown"
[ "$(sent_count)" -eq 5 ] || fail "seule l'escalade code 1 devait être envoyée (reçu $(sent_count) messages)"
[ "$(dsh_calls)" -eq $((call_before + 1)) ] || fail "DSH doit être appelé pour l'escalade code 1 uniquement"
grep -q 'cooldown' "$WORK/run-cooldown.log" || fail "journal sans trace du cooldown"
grep -q '"exec_status": "1"' "$WORK/dsh/prompt.005" || fail "prompt de l'escalade code 1 absent"
grep -q '20261220T000500Z-nixlab-health.service-ffff' "$WORK/dsh/prompt.005" \
  || fail "l'escalade code 1 de la même source a été masquée par le cooldown du code 2"
[ "$(cat "$WORK/home/state/event-cursor")" = "20261220T000600Z-nixlab-schedule-watchdog.service-gggg.json" ] \
  || fail "curseur non avancé sur les faits silencieux"
[ -f "$WORK/home/state/cooldowns/nixlab-health.service-code1" ] || fail "fichier de cooldown code1 de la source absent"
[ -f "$WORK/home/state/cooldowns/nixlab-health.service-code2" ] || fail "fichier de cooldown code2 de la source absent"
[ -f "$WORK/home/state/cooldowns/nixlab-health.service" ] && fail "l'ancien cooldown par source seule ne doit plus être utilisé"
pass "cooldown par source+gravité appliqué ; escalade code 2 → code 1 notifiée sans attendre 6 h"
pass "watchdog.ok silencieux et archivé dans le curseur"

# --- 4. échec DSH : réponse d'erreur, offset acquitté -----------------------
echo "=== 4. échec DSH sur un message utilisateur ==="
write_updates '{"ok":true,"result":[
 {"update_id":200,"message":{"message_id":4,"chat":{"id":987654321,"type":"private"},"text":"Question en panne"}}
]}'
: > "$FAKE_DSH_FAIL"
run_assistant "run-fail"
[ "$(sent_count)" -eq 6 ] || fail "un message d'erreur Telegram était attendu après échec DSH"
grep -q "Désolé" "$WORK/sent/msg.006.json" || fail "message d'erreur utilisateur absent"
[ "$(cat "$WORK/home/state/telegram-offset")" -eq 201 ] || fail "offset non acquitté après échec DSH"
grep -q 'panne simulee' "$WORK/run-fail.log" || fail "cause de l'échec DSH absente du journal"
rm -f "$FAKE_DSH_FAIL"
pass "échec DSH signalé sans secret et offset Telegram acquitté"

# --- 5. modèles DSH, isolation des secrets pour DSH et curl ------------------
echo "=== 5. modèles DSH installés, secrets absents de DSH/curl/fichiers ==="
grep -q 'id: beam-contributor' "$DSH_HOME/cordis.patch.yml" || fail "modèle beam-contributor absent de la configuration DSH"
grep -q 'provider: opencode-go' "$DSH_HOME/cordis.patch.yml" || fail "provider opencode-go absent"
grep -q 'apiKeyEnv: OPENCODE_GO_API_KEY' "$DSH_HOME/cordis.patch.yml" || fail "référence de clé absente"
grep -q 'reasoningEfforts: false' "$DSH_HOME/cordis.patch.yml" || fail "thinking effort non désactivé (reasoningEfforts: false attendu)"
grep -q 'reasoning: high' "$DSH_HOME/cordis.patch.yml" && fail "reasoning: high ne doit plus être configuré"
grep -q 'OPENCODE_GO_API_KEY\|TELEGRAM_BOT_TOKEN\|oc_sk_' "$DSH_HOME/AGENTS.md" && fail "le rôle ne doit pas contenir de nom de secret"
grep -q 'Assistant NixLab' "$DSH_HOME/AGENTS.md" || fail "instructions de rôle absentes"
[ "$(wc -l < "$WORK/dsh/env.log" | tr -d ' ')" -eq "$(dsh_calls)" ] || fail "environnement DSH non journalisé à chaque appel"
if grep -qvE '^call=[0-9]+ token=absent chat=absent key=present key_ok=yes token_files=0$' "$WORK/dsh/env.log"; then
  cat "$WORK/dsh/env.log" >&2
  fail "DSH a vu TELEGRAM_BOT_TOKEN/TELEGRAM_CHAT_ID, ou une clé OpenCode absente/incorrecte, ou un fichier contenant le jeton"
fi
grep -q 'TESTTOKENSECRET' "$WORK/curl-args.log" && fail "le jeton Telegram apparaît dans les arguments de curl"
if grep -qs 'oc_sk_test_secret\|TESTTOKENSECRET' "$WORK/curl-args.log" "$WORK/telegram.log" "$WORK/npm.log"; then
  fail "un secret de test apparaît dans les journaux"
fi
no_secret_in_workspace
pass "DSH reçoit uniquement OPENCODE_GO_API_KEY ; jeton Telegram hors environnement, argv et fichiers"

# --- 6. npm install : aucun secret dans l'environnement ---------------------
echo "=== 6. npm install sans jeton Telegram ni clé OpenCode Go ==="
rm -f "$FAKE_TG_UPDATES_FILE" "$WORK/npm-env.log"
rc=0
NIXLAB_ASSISTANT_HOME="$WORK/npm-home" \
NIXLAB_ASSISTANT_WORKSPACE="$WORK/npm-home/workspace" \
NIXLAB_ASSISTANT_STATE_DIR="$WORK/npm-home/state" \
NIXLAB_ASSISTANT_DSH_DIR="$WORK/npm-home/dsh" \
DSH_HOME="$WORK/npm-dsh-home" \
NIXLAB_ASSISTANT_DSH_BIN='' \
NIXLAB_ASSISTANT_MAX_LOOPS=1 \
bash scripts/assistant.sh > "$WORK/run-npm.log" 2>&1 || rc=$?
[ "$rc" -eq 0 ] || { cat "$WORK/run-npm.log" >&2; fail "assistant.sh a échoué avec installation npm (rc=$rc)"; }
[ -x "$WORK/npm-home/dsh/node_modules/.bin/dsh" ] || fail "la doublure npm n'a pas installé DSH"
expected_env="$(printf 'TELEGRAM_BOT_TOKEN=absent\nTELEGRAM_CHAT_ID=absent\nOPENCODE_GO_API_KEY=absent')"
[ "$(cat "$WORK/npm-env.log" 2>/dev/null || true)" = "$expected_env" ] \
  || { cat "$WORK/npm-env.log" >&2; fail "npm a hérité d'un secret dans son environnement"; }
grep -q 'TESTTOKENSECRET\|oc_sk_test_secret' "$WORK/npm.log" && fail "un secret apparaît dans les arguments de npm"
no_secret_in_workspace
pass "npm install hérite d'un environnement sans TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID ni OPENCODE_GO_API_KEY"

# --- 7. échec transitoire Telegram : backoff, reprise, messages utilisateur --
echo "=== 7. échec transitoire Telegram : backoff, reprise, messages utilisateur ==="
export NIXLAB_ASSISTANT_EVENT_BACKOFF_BASE=1
add_event "20261220T000700Z-nixlab-vault-snapshot.service-backoff" unit.failed nixlab-vault-snapshot.service 1
: > "$FAKE_TG_FAIL_ALERT_FILE"
write_updates '{"ok":true,"result":[
 {"update_id":300,"message":{"message_id":5,"chat":{"id":987654321,"type":"private"},"text":"Question pendant une panne alerte"}}
]}'
call_before="$(dsh_calls)"
run_assistant "run-event-fail"
[ "$(sent_count)" -eq 7 ] || { cat "$WORK/telegram.log" >&2; fail "la réponse utilisateur devait passer malgré l'échec de l'alerte (reçu $(sent_count) messages)"; }
[ "$(dsh_calls)" -eq $((call_before + 2)) ] || fail "message utilisateur puis alerte : 2 appels DSH attendus"
grep -q 'message Telegram reçu (update 300' "$WORK/run-event-fail.log" || fail "message utilisateur non traité pendant l'échec d'alerte"
grep -q 'échouée (tentative 1)' "$WORK/run-event-fail.log" || fail "échec de l'alerte non journalisé"
[ "$(cat "$WORK/home/state/event-cursor")" = "20261220T000600Z-nixlab-schedule-watchdog.service-gggg.json" ] \
  || fail "le curseur ne doit pas avancer après un échec d'envoi"
attempt_file="$WORK/home/state/event-attempts/20261220T000700Z-nixlab-vault-snapshot.service-backoff.json"
[ -f "$attempt_file" ] || fail "fichier de tentative de l'événement en échec absent"
read -r attempts next_retry < "$attempt_file" || true
[ "$attempts" = "1" ] || fail "tentative attendue à 1, reçu « ${attempts:-} »"
[ "${next_retry:-0}" -gt 0 ] || fail "prochain essai non planifié"
[ ! -f "$WORK/home/state/cooldowns/nixlab-vault-snapshot.service-code1" ] \
  || fail "le cooldown ne doit pas être enregistré après un envoi échoué"
pass "échec d'alerte : curseur conservé sur le fait, backoff planifié, message utilisateur traité"

rm -f "$FAKE_TG_UPDATES_FILE"
call_before="$(dsh_calls)"
run_assistant "run-backoff-skip"
[ "$(sent_count)" -eq 7 ] || fail "aucun nouvel envoi attendu pendant le backoff"
[ "$(dsh_calls)" -eq "$call_before" ] || fail "l'événement ne doit pas être réessayé avant la fin du backoff"
grep -q 'backoff' "$WORK/run-backoff-skip.log" || fail "trace de backoff absente"
read -r attempts_after _ < "$attempt_file" || true
[ "$attempts_after" = "1" ] || fail "la tentative ne doit pas être incrémentée pendant l'attente"
pass "le premier événement en échec attend son backoff (pas de nouvel essai immédiat)"

rm -f "$FAKE_TG_FAIL_ALERT_FILE"
while [ "$(date +%s)" -lt "$next_retry" ]; do sleep 0.2; done
run_assistant "run-backoff-recover"
[ "$(sent_count)" -eq 8 ] || { cat "$WORK/run-event-fail.log" >&2; fail "l'alerte devait être renvoyée après le backoff"; }
[ "$(cat "$WORK/home/state/event-cursor")" = "20261220T000700Z-nixlab-vault-snapshot.service-backoff.json" ] \
  || fail "curseur non avancé après reprise de l'alerte"
[ ! -e "$attempt_file" ] || fail "fichier de tentative non nettoyé après succès"
[ -f "$WORK/home/state/cooldowns/nixlab-vault-snapshot.service-code1" ] \
  || fail "cooldown non enregistré après envoi réussi"
grep -q 'notifié' "$WORK/run-backoff-recover.log" || fail "reprise de l'alerte non journalisée"
pass "reprise après backoff : alerte envoyée, cooldown enregistré, curseur avancé"

# --- 8. pas d'abandon après 3 échecs (réseau/5xx/429) -----------------------
echo "=== 8. pas d'abandon après 3 tentatives : reprise après 4 échecs ==="
export NIXLAB_ASSISTANT_EVENT_BACKOFF_BASE=0
add_event "20261220T000800Z-nixlab-schedule-watchdog.service-retry4" unit.failed nixlab-schedule-watchdog.service 2
: > "$FAKE_TG_FAIL_ALERT_FILE"
rm -f "$FAKE_TG_UPDATES_FILE"
call_before="$(dsh_calls)"
for i in 1 2 3 4; do
  run_assistant "run-retry-$i"
done
[ "$(sent_count)" -eq 8 ] || fail "aucune alerte ne doit aboutir pendant la panne (reçu $(sent_count) messages)"
attempts_dsh=$(( $(dsh_calls) - call_before ))
[ "$attempts_dsh" -eq 4 ] || fail "4 tentatives d'alerte attendues, reçu ${attempts_dsh} appel(s) DSH"
retry_file="$WORK/home/state/event-attempts/20261220T000800Z-nixlab-schedule-watchdog.service-retry4.json"
[ -f "$retry_file" ] || fail "l'événement a été abandonné après 3 échecs (fichier de tentative disparu)"
read -r attempts _ < "$retry_file" || true
[ "$attempts" = "4" ] || fail "4 tentatives attendues, reçu « ${attempts:-} »"
[ "$(cat "$WORK/home/state/event-cursor")" = "20261220T000700Z-nixlab-vault-snapshot.service-backoff.json" ] \
  || fail "le curseur ne doit pas avancer tant que l'événement échoue"
grep -q 'échouée (tentative 4)' "$WORK/run-retry-4.log" || fail "4e échec non journalisé (abandon prématuré ?)"
rm -f "$FAKE_TG_FAIL_ALERT_FILE"
run_assistant "run-retry4-recover"
[ "$(sent_count)" -eq 9 ] || fail "l'alerte devait être notifiée après la 4e tentative échouée"
[ "$(cat "$WORK/home/state/event-cursor")" = "20261220T000800Z-nixlab-schedule-watchdog.service-retry4.json" ] \
  || fail "curseur non avancé après reprise"
[ ! -e "$retry_file" ] || fail "fichier de tentative non nettoyé après reprise"
[ -f "$WORK/home/state/cooldowns/nixlab-schedule-watchdog.service-code2" ] \
  || fail "cooldown non enregistré après reprise"
no_secret_in_workspace
pass "aucun abandon après 3 échecs : reprise réussie et curseur avancé"

echo "TOUS LES TESTS DE L'ASSISTANT SONT PASSÉS"
