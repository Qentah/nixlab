#!/usr/bin/env bash
# Régression sauvegardes (hermétique, sans Nix, Incus réel ni réseau) :
#   - sélection (export/drill) et rétention ne retiennent que les snapshots
#     strictement horodatés « SNAPSHOT_PREFIX-AAAAMMJJTHHMMSSZ » ; un snapshot
#     manuel préfixé mais non horodaté ne bloque plus l'export et ne consomme
#     aucun slot de rétention ;
#   - un SIGTERM pendant la fenêtre froide redémarre Vaultwarden (trap EXIT) ;
#   - l'aide et les erreurs de restore-archive documentent <cible|fichier>.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMPROOT"' EXIT

CALLS="$TMPROOT/calls.log"
OUT="$TMPROOT/out.log"
ERR="$TMPROOT/err.log"
: > "$CALLS"

export NIXLAB_BACKUP_PACKAGED=1
export NIXLAB_BACKUP_CONF_FILE="$TMPROOT/backup.conf"
export NIXLAB_AGE_RECIPIENT_FILE="$TMPROOT/age-recipient.pub"
export NIXLAB_BACKUP_STATE_FILE="$TMPROOT/backup-state.env"
export LOG_PREFIX="backup"
export POOL="nixlab-btrfs"
export VOLUME_NAME="nixlab-vaultwarden"
export VAULT_INSTANCE="vault-01"
export VAULT_IP="10.20.10.20"
export VAULTWARDEN_PORT="8222"
export SNAPSHOT_PREFIX="nixlab-hourly"
export FULL_PREFIX="nixlab-vaultwarden-full"
export LOCAL_KEEP="168"
export MAX_SNAPSHOT_AGE="7200"
export MAX_ARCHIVE_AGE="93600"

# shellcheck source=../scripts/lib.sh
. "$ROOT/scripts/lib.sh"
# shellcheck source=../scripts/backup.sh
. "$ROOT/scripts/backup.sh"

fail() { printf 'ECHEC backup-snapshot: %s\n' "$*" >&2; exit 1; }

# Liste JSON façon Incus : [{"name":"<volume>/<snapshot>"}, …].
print_snapshot_listing() {
  local names="$1" name first=1
  printf '['
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [ "$first" -eq 1 ] || printf ','
    first=0
    printf '{"name":"%s/%s"}' "$VOLUME_NAME" "$name"
  done <<< "$names"
  printf ']\n'
}

# Doublure incus : liste les snapshots de TEST_SNAPSHOTS, journalise les appels
# (dont stop/start de vaultwarden) et simule un « sync » lent pour le test SIGTERM.
incus() {
  { printf 'incus'; printf ' %q' "$@"; printf '\n'; } >> "$CALLS"
  case "${1:-}" in
    storage)
      case "${4:-}" in
        list) print_snapshot_listing "${TEST_SNAPSHOTS:-}" ;;
        create|delete) return 0 ;;
      esac
      ;;
    exec)
      shift 2
      [ "${1:-}" = -- ] && shift
      case "$*" in
        "systemctl is-active --quiet vaultwarden") return 0 ;;
        "systemctl stop vaultwarden") sleep 0.1 ;;
        "systemctl start vaultwarden") : ;;
        sync) sleep "${TEST_SYNC_SLEEP:-1}" ;;
        *) return 0 ;;
      esac
      ;;
    *) return 0 ;;
  esac
  return 0
}

ts() { date -u -d "@$1" +%Y%m%dT%H%M%SZ; }
now="$(date -u +%s)"
SNAP_OLD="${SNAPSHOT_PREFIX}-$(ts $((now - 200 * 3600)))"
SNAP_R1="${SNAPSHOT_PREFIX}-$(ts $((now - 2700)))"
SNAP_R2="${SNAPSHOT_PREFIX}-$(ts $((now - 1800)))"
SNAP_R3="${SNAPSHOT_PREFIX}-$(ts $((now - 900)))"
SNAP_MANUAL="${SNAPSHOT_PREFIX}-manual"
SNAP_ZZZ="${SNAPSHOT_PREFIX}-zzz-manuel"
SNAP_OTHER="manuel-sans-prefixe"
ALL_SNAPSHOTS="$(printf '%s\n' "$SNAP_MANUAL" "$SNAP_ZZZ" "$SNAP_OLD" "$SNAP_R1" "$SNAP_R2" "$SNAP_R3" "$SNAP_OTHER")"

# --- 1. Sélection du dernier snapshot strictement horodaté -------------------
TEST_SNAPSHOTS="$ALL_SNAPSHOTS"
latest="$(latest_prefixed_snapshot)"
[ "$latest" = "$SNAP_R3" ] \
  || fail "latest_prefixed_snapshot doit choisir le dernier snapshot horodaté ($SNAP_R3), obtenu « $latest »"

TEST_SNAPSHOTS="$(printf '%s\n' "$SNAP_MANUAL" "$SNAP_ZZZ" "$SNAP_OTHER")"
if ( latest_prefixed_snapshot ) >"$OUT" 2>"$ERR"; then
  fail "sans snapshot horodaté, latest_prefixed_snapshot doit échouer"
fi
grep -Fq "aucun snapshot horodaté" "$ERR" \
  || { cat "$ERR" >&2; fail "l'absence de snapshot horodaté doit être explicite"; }

# --- 2. Rétention : seuls les horodatés comptent (et sont supprimés) --------
: > "$CALLS"
TEST_SNAPSHOTS="$ALL_SNAPSHOTS"
if ! prune_local_snapshots 10 >"$OUT" 2>"$ERR"; then
  cat "$OUT" "$ERR" >&2
  fail "prune_local_snapshots 10 a échoué"
fi
grep -Fq "rétention locale : 3 conservé(s), 1 supprimé(s)" "$OUT" \
  || { cat "$OUT" >&2; fail "seuls les 3 snapshots horodatés récents doivent être comptés (le manuel préfixé ne consomme pas de slot)"; }
grep -Fq "incus storage volume snapshot delete $POOL $VOLUME_NAME $SNAP_OLD" "$CALLS" \
  || fail "le snapshot horodaté trop vieux doit être supprimé par la rétention"
for manual in "$SNAP_MANUAL" "$SNAP_ZZZ" "$SNAP_OTHER"; do
  if grep -Fq -- "$manual" "$CALLS"; then
    cat "$CALLS" >&2
    fail "un snapshot manuel ne doit jamais être supprimé par la rétention ($manual)"
  fi
done

: > "$CALLS"
TEST_SNAPSHOTS="$ALL_SNAPSHOTS"
if ! prune_local_snapshots 2 >"$OUT" 2>"$ERR"; then
  cat "$OUT" "$ERR" >&2
  fail "prune_local_snapshots 2 a échoué"
fi
grep -Fq "rétention locale : 2 conservé(s), 2 supprimé(s)" "$OUT" \
  || { cat "$OUT" >&2; fail "avec keep=2, seuls les 2 horodatés les plus récents doivent rester"; }
grep -Fq "incus storage volume snapshot delete $POOL $VOLUME_NAME $SNAP_R1" "$CALLS" \
  || fail "le 3e snapshot horodaté doit être supprimé quand keep=2"
grep -Fq "incus storage volume snapshot delete $POOL $VOLUME_NAME $SNAP_OLD" "$CALLS" \
  || fail "le snapshot horodaté périmé doit être supprimé quand keep=2"
for kept in "$SNAP_R3" "$SNAP_R2"; do
  if grep -Fq "delete $POOL $VOLUME_NAME $kept" "$CALLS"; then
    cat "$CALLS" >&2
    fail "les snapshots horodatés les plus récents doivent être conservés ($kept)"
  fi
done
for manual in "$SNAP_MANUAL" "$SNAP_ZZZ" "$SNAP_OTHER"; do
  if grep -Fq -- "$manual" "$CALLS"; then
    cat "$CALLS" >&2
    fail "un snapshot manuel ne doit jamais être supprimé par la rétention ($manual)"
  fi
done

# --- 3. SIGTERM pendant la fenêtre froide : Vaultwarden est redémarré --------
: > "$CALLS"
TEST_SNAPSHOTS=""
TEST_SYNC_SLEEP=1
( cmd_snapshot ) >"$OUT" 2>"$ERR" &
snap_pid=$!
waited=0
while ! grep -Fq "systemctl stop vaultwarden" "$CALLS" && [ "$waited" -lt 100 ]; do
  sleep 0.1
  waited=$((waited + 1))
done
if ! grep -Fq "systemctl stop vaultwarden" "$CALLS"; then
  kill "$snap_pid" 2>/dev/null || true
  cat "$OUT" "$ERR" >&2
  fail "le snapshot de test n'a pas arrêté vaultwarden"
fi
kill -0 "$snap_pid" 2>/dev/null \
  || { cat "$OUT" "$ERR" >&2; fail "le snapshot de test s'est terminé avant l'envoi de SIGTERM"; }
kill -TERM "$snap_pid"
wait "$snap_pid" || true
if ! grep -Fq "systemctl start vaultwarden" "$CALLS"; then
  cat "$OUT" "$ERR" >&2
  fail "SIGTERM pendant la fenêtre froide doit redémarrer vaultwarden (trap EXIT)"
fi
stop_line="$(grep -Fn "systemctl stop vaultwarden" "$CALLS" | cut -d: -f1 | head -1)"
start_line="$(grep -Fn "systemctl start vaultwarden" "$CALLS" | cut -d: -f1 | head -1)"
[ "$start_line" -gt "$stop_line" ] \
  || fail "vaultwarden doit être redémarré après son arrêt (stop ligne $stop_line, start ligne $start_line)"

# --- 4. Aide restore-archive ------------------------------------------------
usage >"$OUT" 2>"$ERR" || { cat "$ERR" >&2; fail "usage a échoué"; }
grep -Fq "restore-archive <cible|fichier>" "$OUT" \
  || { cat "$OUT" >&2; fail "l'aide restore-archive doit documenter <cible|fichier>"; }
grep -Fq "NIXLAB_AGE_IDENTITY_FILE" "$OUT" \
  || fail "l'aide doit documenter NIXLAB_AGE_IDENTITY_FILE"
if grep -Fq "lan|webdav" "$OUT"; then
  fail "l'aide ne doit plus mentionner les anciennes cibles lan|webdav"
fi
if ( nixlab_backup_main restore-archive ) >"$OUT" 2>"$ERR"; then
  fail "restore-archive sans argument doit échouer"
fi
grep -Fq "restore-archive <cible|fichier>" "$ERR" \
  || { cat "$ERR" >&2; fail "le message d'usage de restore-archive doit utiliser <cible|fichier>"; }
if grep -Fq "lan|webdav" "$ERR"; then
  cat "$ERR" >&2
  fail "le message d'erreur restore-archive ne doit plus mentionner lan|webdav"
fi

printf 'OK backup-snapshot : filtrage horodaté, rétention, trap SIGTERM et aide restore-archive validés (hermétique)\n'
