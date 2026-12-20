#!/usr/bin/env bash
# Régression kDrive : une cible Infomaniak réutilise le même nom (versionning
# serveur) sans purge ; les autres cibles gardent archives datées et rétention.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMPROOT="$(mktemp -d)"
trap 'rm -rf -- "$TMPROOT"' EXIT
TMPDIR="$TMPROOT"
REMOTE_ROOT="$TMPROOT/remotes"
CALLS="$TMPROOT/rclone.calls"
mkdir -p "$REMOTE_ROOT/kdrive" "$REMOTE_ROOT/kdrive-webdav" "$REMOTE_ROOT/lan" "$REMOTE_ROOT/webdav"

export NIXLAB_BACKUP_PACKAGED=1
export NIXLAB_BACKUP_CONF_FILE="$TMPROOT/backup.conf"
export NIXLAB_AGE_RECIPIENT_FILE="$TMPROOT/age-recipient.pub"
export NIXLAB_BACKUP_STATE_FILE="$TMPROOT/backup-state.env"
export POOL="nixlab-btrfs"
export VOLUME_NAME="nixlab-vaultwarden"
export SNAPSHOT_PREFIX="nixlab-hourly"
export FULL_PREFIX="nixlab-vaultwarden-full"
export MAX_SNAPSHOT_AGE=7200

cat > "$NIXLAB_BACKUP_CONF_FILE" <<'EOF'
[kdrive]
type = kdrive
drive_id = 12345
token = {"access_token":"test"}
path = kdrive/vaultwarden

[kdrive-webdav]
type = webdav
url = https://12345.connect.kdrive.infomaniak.com
vendor = other
path = kdrive-webdav/vaultwarden

[lan]
type = smb
host = nas.invalid
path = lan/vaultwarden

[webdav]
type = webdav
url = https://kdrive.infomaniak.com.evil.invalid
path = webdav/vaultwarden
EOF
printf 'age1test\n' > "$NIXLAB_AGE_RECIPIENT_FILE"

# Remplaçants des dépendances externes : le test exécute le vrai script et
# simule le stockage rclone dans un dossier local.
incus() { :; }
jq() { :; }
rclone() { :; }
age() {
  local out="" prev="" arg
  for arg in "$@"; do
    [ "$prev" != "--output" ] || out="$arg"
    prev="$arg"
  done
  cp -- "${!#}" "$out"
}
zstd() {
  local out="" prev="" arg
  for arg in "$@"; do
    [ "$prev" != "-o" ] || out="$arg"
    prev="$arg"
  done
  cp -- "${!#}" "$out"
}

# shellcheck source=../scripts/lib.sh
. "$ROOT/scripts/lib.sh"
# shellcheck source=../scripts/backup.sh
. "$ROOT/scripts/backup.sh"

latest_prefixed_snapshot() { printf 'nixlab-hourly-%s\n' "$(date -u +%Y%m%dT%H%M%SZ)"; }
export_snapshot_archive() { printf 'volume de test\n' > "$2"; }

rclone_backup() {
  printf '%s\n' "$*" >> "$CALLS"
  local cmd="$1" dest label name
  shift
  case "$cmd" in
    mkdir)
      mkdir -p "$REMOTE_ROOT/${1%%:*}"
      ;;
    copyto)
      dest="${!#}"
      label="${dest%%:*}"
      name="${dest##*/}"
      if [ "${FAIL_CHECKSUM_COPY:-0}" = 1 ] \
        && [ "$label" = kdrive ] && [ "$name" = "$STABLE.sha256" ]; then
        return 1
      fi
      cp -- "${@: -2:1}" "$REMOTE_ROOT/$label/$name"
      ;;
    moveto)
      dest="${!#}"
      local src_path="${@: -2:1}"
      label="${dest%%:*}"
      name="${dest##*/}"
      mv -- "$REMOTE_ROOT/${src_path%%:*}/${src_path##*/}" "$REMOTE_ROOT/$label/$name"
      ;;
    lsf)
      label="${2%%:*}"
      for name in "$REMOTE_ROOT/$label"/*; do
        [ -f "$name" ] && printf '%s\n' "${name##*/}"
      done | LC_ALL=C sort
      ;;
    deletefile)
      dest="${!#}"
      label="${dest%%:*}"
      rm -f -- "$REMOTE_ROOT/$label/${dest##*/}"
      ;;
    cat)
      dest="${!#}"
      label="${dest%%:*}"
      cat -- "$REMOTE_ROOT/$label/${dest##*/}"
      ;;
    *)
      printf 'commande rclone inattendue : %s\n' "$cmd" >&2
      return 1
      ;;
  esac
}

fail() { printf 'ÉCHEC : %s\n' "$1" >&2; exit 1; }
assert_file() { [ -f "$1" ] || fail "fichier absent : $1"; }
assert_absent() { [ ! -e "$1" ] || fail "fichier encore présent : $1"; }
assert_equals() { [ "$1" = "$2" ] || fail "$3 (attendu « $2 », obtenu « $1 »)"; }

STABLE="nixlab-vaultwarden-full-latest.tar.zst.age"
OLD="nixlab-vaultwarden-full-20200101.tar.zst.age"
printf 'ancienne archive kDrive\n' > "$REMOTE_ROOT/kdrive/$OLD"
printf 'ancienne somme kDrive\n' > "$REMOTE_ROOT/kdrive/$OLD.sha256"
printf 'ancienne archive kDrive WebDAV\n' > "$REMOTE_ROOT/kdrive-webdav/$OLD"
printf 'ancienne somme kDrive WebDAV\n' > "$REMOTE_ROOT/kdrive-webdav/$OLD.sha256"
printf 'ancienne archive LAN\n' > "$REMOTE_ROOT/lan/$OLD"
printf 'ancienne somme LAN\n' > "$REMOTE_ROOT/lan/$OLD.sha256"
# Un ancien fichier stable résiduel ne doit ni consommer la rétention LAN ni
# être choisi à la place de l'archive datée lors d'une restauration classique.
printf 'stable résiduel LAN\n' > "$REMOTE_ROOT/lan/$STABLE"
printf 'somme stable résiduelle LAN\n' > "$REMOTE_ROOT/lan/$STABLE.sha256"

cmd_export_daily

TODAY_ARCHIVE="nixlab-vaultwarden-full-$(date -u +%Y%m%d).tar.zst.age"
assert_file "$REMOTE_ROOT/kdrive/$STABLE"
assert_file "$REMOTE_ROOT/kdrive/$STABLE.sha256"
assert_file "$REMOTE_ROOT/kdrive/$OLD"
assert_file "$REMOTE_ROOT/kdrive/$OLD.sha256"
assert_file "$REMOTE_ROOT/kdrive-webdav/$STABLE"
assert_file "$REMOTE_ROOT/kdrive-webdav/$STABLE.sha256"
assert_file "$REMOTE_ROOT/kdrive-webdav/$OLD"
assert_file "$REMOTE_ROOT/kdrive-webdav/$OLD.sha256"
assert_absent "$REMOTE_ROOT/kdrive/$TODAY_ARCHIVE"
assert_absent "$REMOTE_ROOT/kdrive-webdav/$TODAY_ARCHIVE"
if grep -Eq '^moveto kdrive(-webdav)?:' "$CALLS"; then
  fail "kDrive doit être écrasé directement, sans moveto"
fi
if grep -Eq '^deletefile -- kdrive(-webdav)?:.*\.tar\.zst\.age$' "$CALLS"; then
  fail "kDrive ne doit jamais être purgé par le script"
fi
assert_file "$REMOTE_ROOT/lan/$TODAY_ARCHIVE"
assert_absent "$REMOTE_ROOT/lan/$OLD"
assert_absent "$REMOTE_ROOT/lan/$OLD.sha256"
assert_file "$REMOTE_ROOT/lan/$STABLE"
assert_file "$REMOTE_ROOT/webdav/$TODAY_ARCHIVE"
assert_absent "$REMOTE_ROOT/webdav/$STABLE"
assert_equals "$(backup_state_get LAST_EXPORT_KDRIVE_NAME)" "$STABLE" \
  "nom d'archive kDrive enregistré"
( cd "$REMOTE_ROOT/kdrive" && sha256sum -c "$STABLE.sha256" >/dev/null )
( cd "$REMOTE_ROOT/kdrive-webdav" && sha256sum -c "$STABLE.sha256" >/dev/null )

assert_equals "$(list_remote_archives 'kdrive:kdrive/vaultwarden' | head -n 1)" "$STABLE" \
  "nom stable trouvé par le listing/restauration"
assert_equals "$(list_remote_archives 'lan:lan/vaultwarden' 1 | head -n 1)" "$TODAY_ARCHIVE" \
  "listing daté d'une cible classique ignorant le fichier stable résiduel"
cmd_check_remote

# Un second passage réécrit exactement le même fichier distant.
cmd_export_daily
assert_equals "$(awk '$1 == "copyto" && $NF == "kdrive:kdrive/vaultwarden/'"$STABLE"'" { n++ } END { print n + 0 }' "$CALLS")" "2" \
  "second écrasement direct du même nom kDrive"
assert_equals "$(backup_state_get LAST_EXPORT_KDRIVE_NAME)" "$STABLE" \
  "nom d'archive kDrive stable après le second passage"
if grep -Eq '^deletefile -- kdrive(-webdav)?:.*\.tar\.zst\.age$' "$CALLS"; then
  fail "kDrive ne doit jamais être purgé, même après plusieurs passages"
fi

# Un échec d'envoi de la nouvelle somme ne doit jamais laisser l'ancienne
# somme (celle de l'archive précédente, même nom) comme preuve valide.
if ( FAIL_CHECKSUM_COPY=1 cmd_export_daily ); then
  fail "l'échec d'envoi du checksum aurait dû faire échouer l'export"
fi
assert_file "$REMOTE_ROOT/kdrive/$STABLE"
assert_absent "$REMOTE_ROOT/kdrive/$STABLE.sha256"
if ( cmd_check_remote ) > "$TMPROOT/check-failure.out" 2>&1; then
  fail "check-remote doit signaler l'absence du nouveau checksum"
fi

# Absent = 1 par défaut, mais une valeur explicitement vide reste invalide.
cat > "$TMPROOT/backup-invalid.conf" <<'EOF'
[invalide]
type = smb
path = invalide
day =
EOF
if ( _BACKUP_CONF_FILE="$TMPROOT/backup-invalid.conf"; load_backup_targets ) \
    > "$TMPROOT/invalid-day.out" 2>&1; then
  fail "un day explicitement vide doit être refusé"
fi

printf 'OK : backup kDrive stable, versionné côté serveur et jamais purgé.\n'
