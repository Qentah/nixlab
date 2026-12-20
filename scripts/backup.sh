#!/usr/bin/env bash
# Sauvegardes de Vaultwarden :
#   - snapshot froid horaire local du volume Btrfs (service arrêté → sync →
#     snapshot COW → redémarrage systématique, rétention 7 j = 168) ;
#   - export complet quotidien chiffré (age) du dernier snapshot vers les cibles
#     distantes actives déclarées dans /etc/nixlab/backup.conf (blocs [nom]
#     non commentés : réglages rclone + path + day) — chaque archive autonome
#     (pas d'incrémental hors hôte) ;
#   - cible kDrive Infomaniak (type rclone kdrive, ou URL WebDAV
#     *.connect.kdrive.infomaniak.com) :
#     même nom d'archive à chaque passage, versionning assuré par le serveur,
#     aucune purge locale ; les autres cibles gardent archives datées + day ;
#   - restauration locale explicite et drill d'intégrité non destructif.
#
# Sous-commandes :
#   snapshot           snapshot froid horaire
#   list               liste les snapshots locaux du volume Vaultwarden
#   export-daily       archive full chiffrée du dernier snapshot vers les cibles
#                      actives déclarées dans /etc/nixlab/backup.conf
#   check-remote       vérifie la présence de la dernière archive distante et de
#                      sa somme SHA-256 sur chaque cible déclarée (sans téléchargement)
#   drill [snapshot]   vérifie l'intégrité SQLite d'un snapshot (non destructif)
#   restore <snapshot> restaure le volume depuis un snapshot (destructif, explicite)
#   restore-archive <cible|fichier> [clé-privée-SSH|age] [dossier-sortie]
#                      vérifie/restaure une archive full hors site (drill hors site)
#   help
#
# L'état non secret des derniers succès est consigné dans
# /var/lib/nixlab/backup-state.env (écrit atomiquement, lu par deploy.sh verify
# et nixlab-health).
#
# Deux modes d'exécution :
#   - dépôt : `bash scripts/backup.sh <cmd>` (source lab.env + lib.sh) ;
#   - paquet Nix `nixlab-vault-backup` (hosts/homelab-01/backup.nix) : les
#     constantes nixlab.* sont injectées en variables d'environnement
#     (NIXLAB_BACKUP_PACKAGED=1), lib.sh et ce fichier sont sourcés par le wrapper.
#
# Configuration hors site (hors dépôt, jamais Git) :
#   /etc/nixlab/backup.conf (0640 root:wheel) : fichier INI unique. Chaque bloc
#     [nom] non commenté est à la fois un remote rclone et une cible : clés
#     rclone (type, host, user, pass obscurci, …) + path = sous-chemin du
#     remote + day = rétention en archives complètes quotidiennes (facultatif,
#     1 par défaut). Les lignes
#     et blocs commentés (#) sont ignorés. Le fichier source déployé
#     (~/.config/nixlab/backup.conf) contient pass en clair ; deploy.sh host
#     l'obscurcit avec rclone avant installation.
#     Une cible kDrive Infomaniak (type = kdrive ou url WebDAV
#     *.connect.kdrive.infomaniak.com) réutilise toujours
#     ${FULL_PREFIX}-latest.tar.zst.age : son versionning est géré par le
#     serveur, day y est ignoré et aucune purge n'est faite.
#   /etc/nixlab/age-recipient.pub (0644 root) : fichier de destinataires age
#     (clé PUBLIQUE SSH de l'opérateur ou clé age1…), copié par setup.ps1 puis
#     installé par deploy.sh host (jamais dans Git).
#
# Aucun secret n'est journalisé. Aucun rollback automatique : `restore` est une
# action opérateur explicite ; en cas d'échec, l'état est laissé tel quel et
# l'erreur est visible (exit non nul).
set -euo pipefail

LOG_PREFIX="${LOG_PREFIX:-backup}"

# Mode dépôt uniquement : dériver les constantes du flake + helpers partagés.
# En mode empaqueté, le wrapper Nix fournit les variables et source déjà lib.sh.
if [ "${NIXLAB_BACKUP_PACKAGED:-0}" != "1" ]; then
  _backup_scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # shellcheck source=/dev/null
  . "${_backup_scripts_dir}/lab.env"
  # shellcheck source=/dev/null
  . "${_SCRIPTS_DIR}/lib.sh"
  unset _backup_scripts_dir
fi

# Configuration unique (cibles + rclone), destinataire age provisionné et état
# non secret des derniers succès (lu par deploy.sh verify).
_BACKUP_CONF_FILE="${NIXLAB_BACKUP_CONF_FILE:-/etc/nixlab/backup.conf}"
_BACKUP_RECIPIENT_FILE="${NIXLAB_AGE_RECIPIENT_FILE:-/etc/nixlab/age-recipient.pub}"
_BACKUP_STATE_FILE="${NIXLAB_BACKUP_STATE_FILE:-/var/lib/nixlab/backup-state.env}"

# ----------------------------------------------------------------------------
# Helpers locaux
# ----------------------------------------------------------------------------

usage() {
  cat <<'USAGE'
Usage : nixlab-vault-backup <sous-commande>

  snapshot             snapshot froid horaire du volume Vaultwarden (Btrfs COW)
  list                 liste les snapshots locaux du volume
  export-daily         archive full chiffrée du dernier snapshot vers les cibles
                       actives déclarées dans /etc/nixlab/backup.conf (blocs
                       [nom] non commentés : config rclone + path + day
                       facultatif, 1 par défaut ; au moins un) ; kDrive
                       réutilise le même nom sans purge
                       (versionning serveur) ; refuse un snapshot plus vieux
                       que MAX_SNAPSHOT_AGE
  check-remote         vérifie que la dernière archive enregistrée par cible et sa
                       somme SHA-256 sont présentes et lisibles à distance (aucun
                       téléchargement de l'archive ; ne remplace pas un drill)
  drill [snapshot]     vérifie l'intégrité SQLite d'un snapshot sans toucher à la prod
  restore <snapshot>   restaure le volume Vaultwarden depuis un snapshot (destructif)
  restore-archive <cible|fichier> [<clé-privée-SSH|age>] [<dossier-sortie>]
                       télécharge/vérifie (SHA-256), déchiffre age, décompresse zstd,
                       extrait et contrôle l'intégrité SQLite (drill hors site) ;
                       <cible> est un nom déclaré dans backup.conf, <fichier> une
                       archive locale .tar.zst.age accompagnée de son .sha256 ;
                       avec dossier-sortie, y dépose volume.tar (0600) pour import
  help                 affiche cette aide

Variables requises (dérivées de nixlab.* via lab.env ou injectées par le paquet
Nix) : POOL, VOLUME_NAME, VAULT_INSTANCE, VAULT_IP, VAULTWARDEN_PORT,
SNAPSHOT_PREFIX, FULL_PREFIX, LOCAL_KEEP, MAX_SNAPSHOT_AGE, MAX_ARCHIVE_AGE.
Hors site : /etc/nixlab/backup.conf (blocs INI [nom] non commentés : réglages
rclone + path = sous-chemin du remote + day = rétention en archives
quotidiennes (facultatif, 1 par défaut) ; lignes commentées ignorées ; au
moins un bloc actif ; ajout/
suppression/modification libres hors dépôt).
Destinataire de chiffrement : /etc/nixlab/age-recipient.pub (fichier de
destinataires age : clé PUBLIQUE SSH de l'opérateur ou clé age1…, copié par
setup.ps1 puis provisionné par deploy.sh host — jamais dans Git).
La clé PRIVÉE correspondante n'est jamais stockée sur l'hôte : la fournir via
le 2e argument de restore-archive ou la variable NIXLAB_AGE_IDENTITY_FILE.
USAGE
}

# Exige une variable non vide (échec bruyant, jamais de défaut recopié).
require_var() { # require_var <NOM>
  local name="$1"
  if [ -z "${!name:-}" ]; then
    die "variable requise absente : $name"
  fi
}

# Exige un entier positif (rétentions, etc.).
require_positive_int() { # require_positive_int <NOM> <valeur>
  local name="$1" value="$2"
  case "$value" in
    ''|*[!0-9]*) die "$name doit être un entier positif (reçu : « $value »)" ;;
  esac
  [ "$value" -ge 1 ] || die "$name doit être supérieur ou égal à 1 (reçu : $value)"
}

# Enregistre une cible (bloc [nom] actif) : nom, chemin rclone remote:path,
# rétention (day), mode de versionning. Valide nom/unicité/path/day puis
# complète les tableaux.
_register_backup_target() { # <nom> <path> <day> <type> <url>
  local name="$1" path="$2" day="$3" type="$4" url="$5"
  local existing server_versioned=0
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]*$ ]] \
    || die "nom de cible invalide dans $_BACKUP_CONF_FILE (minuscules, chiffres, - ou _) : « $name »"
  [ -n "$path" ] || die "clé path absente ou vide dans le bloc [$name] de $_BACKUP_CONF_FILE"
  require_positive_int "day du bloc [$name]" "${day:-}"
  # kDrive Infomaniak versionne lui-même les remplacements d'un même fichier.
  # Le suffixe -latest reste un nom valide pour check-remote/restore-archive.
  if [ "${type,,}" = "kdrive" ] \
    || [[ "${url,,}" =~ ^https?://[^/?#]+\.connect\.kdrive\.infomaniak\.com(:[0-9]+)?([/?#]|$) ]]; then
    server_versioned=1
  fi
  existing=""
  for existing in "${_BACKUP_TARGET_NAMES[@]}"; do
    [ "$existing" != "$name" ] || die "nom de cible en double dans $_BACKUP_CONF_FILE : « $name »"
    [ "${existing//-/_}" != "${name//-/_}" ] \
      || die "cibles incompatibles dans $_BACKUP_CONF_FILE (même clé d'état après conversion - → _) : « $existing » et « $name »"
  done
  _BACKUP_TARGET_NAMES+=("$name")
  _BACKUP_TARGET_PATHS+=("$name:$path")
  _BACKUP_TARGET_KEEPS+=("$day")
  _BACKUP_TARGET_SERVER_VERSIONED+=("$server_versioned")
}

# Charge /etc/nixlab/backup.conf : chaque bloc [nom] non commenté est une cible
# (remote rclone + path = sous-chemin + day = rétention en archives quotidiennes).
# Les lignes commentées (#) sont ignorées. Remplit les tableaux _BACKUP_TARGET_*.
load_backup_targets() {
  local file="$_BACKUP_CONF_FILE"
  local line current="" path="" day="" day_set=0 type="" url="" key value next_name
  [ -r "$file" ] \
    || die "fichier de sauvegarde illisible ou absent : $file (cf. secrets/backup.conf.example)"
  _BACKUP_TARGET_NAMES=()
  _BACKUP_TARGET_PATHS=()
  _BACKUP_TARGET_KEEPS=()
  _BACKUP_TARGET_SERVER_VERSIONED=()

  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in ''|'#'*) continue ;; esac
    if [[ "$line" =~ ^\[([^]]+)\]$ ]]; then
      next_name="${BASH_REMATCH[1]}"
      if [ -n "$current" ]; then
        [ "$day_set" -eq 1 ] || day=1
        _register_backup_target "$current" "$path" "$day" "$type" "$url"
      fi
      current="$next_name"
      path=""
      day=""
      day_set=0
      type=""
      url=""
      continue
    fi
    [ -n "$current" ] || die "clé/valeur hors bloc [nom] dans $file : $line"
    [[ "$line" =~ ^([A-Za-z0-9_.-]+)[[:space:]]*=[[:space:]]*(.*)$ ]] \
      || die "ligne invalide dans le bloc [$current] de $file : $line"
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"
    case "$key" in
      path) path="$value" ;;
      day) day="$value"; day_set=1 ;;
      type) type="$value" ;;
      url) url="$value" ;;
    esac
  done < "$file"

  if [ -n "$current" ]; then
    [ "$day_set" -eq 1 ] || day=1
    _register_backup_target "$current" "$path" "$day" "$type" "$url"
  fi
  [ "${#_BACKUP_TARGET_NAMES[@]}" -gt 0 ] \
    || die "aucune cible active déclarée dans $file (au moins un bloc [nom] non commenté avec path et day facultatif, 1 par défaut)"
}

# Exécute rclone avec la configuration extraite du fichier fusionné : les blocs
# [nom] deviennent des remotes rclone, les clés propres à NixLab (path, day)
# sont retirées (pass est déjà obscurci dans /etc/nixlab/backup.conf).
rclone_backup() {
  rclone --config <(awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    /^[[:space:]]*\[/ { print; next }
    /^[[:space:]]*(path|day)[[:space:]]*=/ { next }
    { print }
  ' "$_BACKUP_CONF_FILE") "$@"
}

# Convertit un nom de snapshot horodaté « ${SNAPSHOT_PREFIX}-AAAAMMJJTHHMMSSZ »
# en epoch UTC (échec si le nom ne suit pas ce format).
snapshot_epoch() { # snapshot_epoch <nom>
  local name="$1" ts re
  [[ "$name" == "${SNAPSHOT_PREFIX}-"* ]] || return 1
  ts="${name#"${SNAPSHOT_PREFIX}-"}"
  re='^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$'
  [[ "$ts" =~ $re ]] || return 1
  date -u -d "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]} UTC" +%s
}

# Filtre (stdin → stdout) les seuls noms strictement horodatés
# « ${SNAPSHOT_PREFIX}-AAAAMMJJTHHMMSSZ ». Un snapshot manuel préfixé mais non
# horodaté est ignoré par l'export/le drill, la rétention et la purge : il ne
# bloque plus la sélection et ne consomme aucun slot.
_filter_timestamped_snapshots() {
  awk -v p="${SNAPSHOT_PREFIX}-" '
    index($0, p) == 1 {
      rest = substr($0, length(p) + 1)
      if (length(rest) != 16 || substr(rest, 9, 1) != "T" || substr(rest, 16, 1) != "Z") next
      if (substr(rest, 1, 8) !~ /^[0-9]+$/ || substr(rest, 10, 6) !~ /^[0-9]+$/) next
      print
    }'
}

# Met à jour atomiquement une clé du fichier d'état non secret (lu par
# deploy.sh verify). N'échoue jamais la sauvegarde : avertit si l'écriture est
# impossible.
backup_state_set() { # backup_state_set <clé> <valeur>
  local key="$1" value="$2" tmp
  mkdir -p "$(dirname "$_BACKUP_STATE_FILE")" 2>/dev/null || true
  if ! tmp="$(mktemp "${_BACKUP_STATE_FILE}.XXXXXX" 2>/dev/null)"; then
    log_warn "état de sauvegarde non enregistré (mktemp impossible : $_BACKUP_STATE_FILE)"
    return 0
  fi
  if [ -r "$_BACKUP_STATE_FILE" ]; then
    grep -Ev "^${key}=" "$_BACKUP_STATE_FILE" > "$tmp" || true
  fi
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  chmod 0644 "$tmp" 2>/dev/null || true
  if ! mv -f -- "$tmp" "$_BACKUP_STATE_FILE" 2>/dev/null; then
    rm -f -- "$tmp"
    log_warn "état de sauvegarde non enregistré (écriture impossible : $_BACKUP_STATE_FILE)"
  fi
}

# Lit une clé du fichier d'état non secret (vide si absente/illisible).
backup_state_get() { # backup_state_get <clé>
  awk -F= -v k="$1" '$1 == k { print substr($0, index($0, "=") + 1); exit }' \
    "$_BACKUP_STATE_FILE" 2>/dev/null || true
}

# Liste les noms de snapshots du volume (un par ligne, sans préfixe volume).
# Le JSON d'Incus renvoie « <volume>/<snapshot> » (ex. « vault/snap ») : on
# retire ce préfixe pour n'exposer que le nom du snapshot.
list_volume_snapshots() {
  incus storage volume snapshot list "$POOL" "$VOLUME_NAME" --format json \
    | jq -r --arg prefix "${VOLUME_NAME}/" '.[] | .name | ltrimstr($prefix)'
}

# Dernier snapshot strictement horodaté « SNAPSHOT_PREFIX-AAAAMMJJTHHMMSSZ »
# (tri lexicographique UTC) ; les snapshots manuels préfixés mais non horodatés
# sont ignorés.
latest_prefixed_snapshot() {
  local listing
  listing="$(list_volume_snapshots)" || die "impossible de lister les snapshots de $POOL/$VOLUME_NAME"
  local latest
  latest="$(printf '%s\n' "$listing" \
    | _filter_timestamped_snapshots \
    | LC_ALL=C sort \
    | tail -n 1)"
  [ -n "$latest" ] \
    || die "aucun snapshot horodaté « ${SNAPSHOT_PREFIX}-AAAAMMJJTHHMMSSZ » trouvé pour $POOL/$VOLUME_NAME"
  printf '%s\n' "$latest"
}

# Exporte un snapshot de volume custom vers une archive tar non compressée.
# Incus 7 n'a pas d'export direct d'un snapshot (seul le volume entier
# s'exporte) : copie le snapshot dans un volume temporaire, exporte ce volume
# (--volume-only, sans compression) puis supprime le volume temporaire.
export_snapshot_archive() { # export_snapshot_archive <snapshot> <fichier>
  local snap="$1" outfile="$2"
  local tmpvol="nixlab-export-$$-$RANDOM"
  local rc=0

  if ! incus storage volume copy "${POOL}/${VOLUME_NAME}/${snap}" "${POOL}/${tmpvol}"; then
    die "échec de la copie du snapshot $snap vers le volume temporaire $tmpvol"
  fi
  if ! incus storage volume export "$POOL" "$tmpvol" "$outfile" \
      --compression none --volume-only --force; then
    rc=1
  fi
  if ! incus storage volume delete "$POOL" "$tmpvol"; then
    log_warn "échec de suppression du volume temporaire $tmpvol (à supprimer manuellement)"
  fi
  [ "$rc" -eq 0 ] || die "échec de l'export du snapshot $snap vers $outfile"
}

# Attend que le service vaultwarden soit actif dans l'instance.
wait_vaultwarden_active() { # wait_vaultwarden_active <timeout_s>
  local timeout="${1:-60}" waited=0
  log "attente que vaultwarden soit actif dans $VAULT_INSTANCE (max ${timeout}s)…"
  while [ "$waited" -lt "$timeout" ]; do
    if incus exec "$VAULT_INSTANCE" -- systemctl is-active --quiet vaultwarden >/dev/null 2>&1; then
      log "vaultwarden actif"
      return 0
    fi
    sleep 1
    waited=$((waited + 1))
  done
  die "vaultwarden inactif après ${timeout}s dans $VAULT_INSTANCE — vérifier « incus exec $VAULT_INSTANCE -- journalctl -u vaultwarden »"
}

# Redémarrage systématique du service après la fenêtre froide (trap EXIT ou
# appel explicite). Variables GLOBALES : le trap EXIT s'exécute hors portée
# des variables « local ». Ce n'est pas un rollback de données.
_backup_service_stopped=0
restore_service_after_snapshot() {
  if [ "$_backup_service_stopped" = 1 ]; then
    _backup_service_stopped=0
    if incus exec "$VAULT_INSTANCE" -- systemctl start vaultwarden; then
      log "vaultwarden redémarré après la fenêtre froide"
    else
      log_warn "ÉCHEC du redémarrage de vaultwarden dans $VAULT_INSTANCE — intervention manuelle requise"
      exit 1
    fi
  fi
}

# ----------------------------------------------------------------------------
# snapshot : snapshot froid horaire local
# ----------------------------------------------------------------------------

# Rétention locale : conserve au maximum <keep> snapshots horaires ET supprime
# ceux de plus de <keep> heures (7 j = 168 h avec LOCAL_KEEP=168). Seuls les
# snapshots strictement horodatés sont comptés/supprimés ; les snapshots manuels
# (sans le préfixe ou préfixés mais non horodatés) sont préservés.
prune_local_snapshots() { # prune_local_snapshots <keep>
  local keep="$1"
  local max_age=$((keep * 3600))
  local listing now
  listing="$(list_volume_snapshots)" || { log_warn "rétention locale : liste impossible, aucune suppression"; return 1; }
  now="$(date -u +%s)"

  local snapshots=()
  if [ -n "$listing" ]; then
    mapfile -t snapshots < <(printf '%s\n' "$listing" \
      | _filter_timestamped_snapshots \
      | LC_ALL=C sort -r)
  fi

  local count="${#snapshots[@]}"
  local kept=0 deleted=0 i name epoch age remove
  for (( i=0; i<count; i++ )); do
    name="${snapshots[$i]}"
    remove=0
    if [ "$kept" -ge "$keep" ]; then
      remove=1
    elif epoch="$(snapshot_epoch "$name")"; then
      age=$((now - epoch))
      [ "$age" -le "$max_age" ] || remove=1
    fi
    if [ "$remove" = 1 ]; then
      if incus storage volume snapshot delete "$POOL" "$VOLUME_NAME" "$name"; then
        log "snapshot supprimé (rétention) : $name"
        deleted=$((deleted + 1))
      else
        log_warn "échec de suppression du snapshot : $name"
        kept=$((kept + 1))
      fi
    else
      kept=$((kept + 1))
    fi
  done

  log "rétention locale : $kept conservé(s), $deleted supprimé(s) (≤ $keep et ≤ $((max_age / 3600)) h)"
}

cmd_snapshot() {
  require_var POOL
  require_var VOLUME_NAME
  require_var VAULT_INSTANCE
  require_var SNAPSHOT_PREFIX
  require_var LOCAL_KEEP
  require_positive_int LOCAL_KEEP "$LOCAL_KEEP"
  require_cmd incus
  require_cmd jq
  require_cmd awk
  require_cmd date
  require_cmd sort
  require_cmd tail
  require_cmd grep

  local snapname
  snapname="${SNAPSHOT_PREFIX}-$(date -u +%Y%m%dT%H%M%SZ)"

  # Un nom horodaté à la seconde ne doit pas déjà exister (rejeu immédiat).
  local listing
  listing="$(list_volume_snapshots)" || die "impossible de lister les snapshots de $POOL/$VOLUME_NAME"
  if printf '%s\n' "$listing" | grep -Fxq -- "$snapname"; then
    die "le snapshot $snapname existe déjà"
  fi

  _backup_service_stopped=0
  # Trap EXIT : bash l'exécute aussi sur SIGTERM (timeout systemd), donc
  # Vaultwarden est redémarré même si le snapshot est interrompu.
  trap restore_service_after_snapshot EXIT

  if incus exec "$VAULT_INSTANCE" -- systemctl is-active --quiet vaultwarden; then
    _backup_service_stopped=1
    log "arrêt propre de vaultwarden dans $VAULT_INSTANCE (fenêtre froide)…"
    incus exec "$VAULT_INSTANCE" -- systemctl stop vaultwarden
  else
    # Instance injoignable = échec ; service déjà inactif = snapshot quand même.
    instance_ready "$VAULT_INSTANCE" || die "instance $VAULT_INSTANCE injoignable"
    log_warn "vaultwarden déjà inactif dans $VAULT_INSTANCE : snapshot froid sans arrêt"
  fi

  local cold_start=$SECONDS

  # Vider les caches vers le système de fichiers avant le snapshot COW.
  incus exec "$VAULT_INSTANCE" -- sync

  log "création du snapshot froid $snapname (pool $POOL, volume $VOLUME_NAME)…"
  incus storage volume snapshot create "$POOL" "$VOLUME_NAME" "$snapname"

  # Redémarrer immédiatement (avant vérification et purge).
  restore_service_after_snapshot
  trap - EXIT

  wait_vaultwarden_active 60
  local cold_seconds=$((SECONDS - cold_start))
  log "snapshot $snapname créé ; fenêtre froide : ${cold_seconds}s"

  backup_state_set LAST_SNAPSHOT_NAME "$snapname"
  backup_state_set LAST_SNAPSHOT_EPOCH "$(date -u +%s)"

  prune_local_snapshots "$LOCAL_KEEP"
}

# ----------------------------------------------------------------------------
# list
# ----------------------------------------------------------------------------

cmd_list() {
  require_var POOL
  require_var VOLUME_NAME
  require_cmd incus
  incus storage volume snapshot list "$POOL" "$VOLUME_NAME"
}

# ----------------------------------------------------------------------------
# export-daily : archive full chiffrée du dernier snapshot vers LAN + WebDAV
# ----------------------------------------------------------------------------

# Liste les archives complètes d'une cible distante (de la plus récente à la
# plus ancienne) : noms datés classiques et nom stable « -latest » de kDrive.
# Avec dated_only=1, ignore les autres noms (dont « -latest » résiduel).
list_remote_archives() { # list_remote_archives <dest> [dated_only=0|1]
  local dest="$1" dated_only="${2:-0}" listing
  listing="$(rclone_backup lsf --files-only "${dest%/}/")" || return 1
  if [ -n "$listing" ]; then
    printf '%s\n' "$listing" \
      | awk -v p="${FULL_PREFIX}-" -v s=".tar.zst.age" -v dated="$dated_only" '
          index($0, p) == 1 && length($0) > length(p) + length(s) \
            && substr($0, length($0) - length(s) + 1) == s {
            rest = substr($0, length(p) + 1)
            rest = substr(rest, 1, length(rest) - length(s))
            if (dated == "1" && (length(rest) != 8 || rest ~ /[^0-9]/)) next
            print
          }' \
      | LC_ALL=C sort -r
  fi
}

# Purge les archives d'une cible distante (les autres fichiers sont ignorés).
prune_remote_archives() { # prune_remote_archives <label> <dest> <keep>
  local label="$1" dest="$2" keep="$3"
  local listing
  if ! listing="$(list_remote_archives "$dest" 1)"; then
    log_warn "[$label] impossible de lister $dest pour la rétention"
    return 1
  fi

  local archives=()
  if [ -n "$listing" ]; then
    mapfile -t archives < <(printf '%s\n' "$listing")
  fi

  local count="${#archives[@]}"
  if [ "$count" -le "$keep" ]; then
    log "[$label] rétention : $count archive(s) ≤ $keep conservée(s)"
    return 0
  fi

  log "[$label] rétention : suppression de $((count - keep)) archive(s) au-delà de $keep…"
  local i name
  for (( i=keep; i<count; i++ )); do
    name="${archives[$i]}"
    if rclone_backup deletefile -- "${dest%/}/${name}" >/dev/null 2>&1; then
      log "[$label] archive supprimée : $name"
    else
      log_warn "[$label] échec de suppression de l'archive : $name"
    fi
    rclone_backup deletefile -- "${dest%/}/${name}.sha256" >/dev/null 2>&1 || true
  done
}

# Envoie l'archive déjà chiffrée vers une cible rclone, puis purge la rétention
# des cibles sans versionning serveur. Cibles classiques : .part puis renommage.
# Cibles à versionning serveur : copyto direct sur le même nom (kDrive créé une
# version sur Update ; un moveto peut supprimer la destination avant de la
# déplacer, donc perdre l'archive stable et son historique).
upload_archive_to_target() { # upload_archive_to_target <label> <dest> <keep> <tmpdir> <local_archive> <remote_archive> <server_versioned>
  local label="$1" dest="$2" keep="$3" tmpdir="$4" local_archive="$5"
  local remote_archive="$6" server_versioned="$7"
  # Affectations séparées : « local a=… b="${a}…" » évalue ${a} avant affectation
  # (unbound variable sous set -u).
  local base="${dest%/}"
  local final="${base}/${remote_archive}"
  local part="${final}.part"
  local listing

  # Préflight : mkdir distant vérifie connectivité + authentification avant envoi.
  if ! rclone_backup mkdir "$base"; then
    log_warn "[$label] préflight rclone impossible (mkdir $base)"
    return 1
  fi

  if [ "$server_versioned" -eq 1 ]; then
    # Retirer l'ancienne somme avant de remplacer l'archive sous le même nom :
    # si le nouvel envoi échoue, aucun ancien checksum ne peut valider la
    # nouvelle archive auprès de check-remote / restore-archive.
    if ! listing="$(rclone_backup lsf --files-only "${base}/")"; then
      log_warn "[$label] impossible de lister $base avant remplacement"
      return 1
    fi
    if printf '%s\n' "$listing" | grep -Fxq -- "${remote_archive}.sha256"; then
      if ! rclone_backup deletefile -- "${final}.sha256" >/dev/null 2>&1; then
        log_warn "[$label] impossible de retirer l'ancienne somme SHA-256 avant remplacement"
        return 1
      fi
    fi
    log "[$label] envoi de $remote_archive vers $base (rclone, écrasement versionné)…"
    if ! rclone_backup copyto --ignore-times --retries 3 --low-level-retries 5 \
        "$tmpdir/$local_archive" "$final"; then
      log_warn "[$label] échec de l'envoi de $remote_archive"
      return 1
    fi
  else
    log "[$label] envoi de $remote_archive vers $base (rclone)…"
    if ! rclone_backup copyto --retries 3 --low-level-retries 5 \
        "$tmpdir/$local_archive" "$part"; then
      log_warn "[$label] échec de l'envoi de $remote_archive"
      return 1
    fi
    if ! rclone_backup moveto "$part" "$final"; then
      log_warn "[$label] échec du renommage final de $remote_archive"
      return 1
    fi
  fi
  if ! rclone_backup copyto --retries 3 --low-level-retries 5 \
      "$tmpdir/$remote_archive.sha256" "${final}.sha256"; then
    log_warn "[$label] échec de l'envoi de la somme SHA-256 de $remote_archive"
    return 1
  fi

  log "[$label] archive envoyée : $remote_archive"
  if [ "$server_versioned" -eq 1 ]; then
    log "[$label] versionning serveur : même nom réutilisé, aucune purge rclone"
  else
    prune_remote_archives "$label" "$dest" "$keep" || return 1
  fi

  local state_key
  state_key="$(printf '%s' "$label" | tr '[:lower:]-' '[:upper:]_')"
  backup_state_set "LAST_EXPORT_${state_key}_NAME" "$remote_archive"
  backup_state_set "LAST_EXPORT_${state_key}_EPOCH" "$(date -u +%s)"
}

cmd_export_daily() {
  require_var POOL
  require_var VOLUME_NAME
  require_var SNAPSHOT_PREFIX
  require_var FULL_PREFIX
  require_var MAX_SNAPSHOT_AGE
  require_positive_int MAX_SNAPSHOT_AGE "$MAX_SNAPSHOT_AGE"
  load_backup_targets
  [ -s "$_BACKUP_RECIPIENT_FILE" ] && [ -r "$_BACKUP_RECIPIENT_FILE" ] \
    || die "destinataire age absent : provisionner $_BACKUP_RECIPIENT_FILE (clé publique SSH de l'opérateur ou clé age1…)"
  require_cmd incus
  require_cmd jq
  require_cmd rclone
  require_cmd age
  require_cmd zstd
  require_cmd sha256sum
  require_cmd mktemp
  require_cmd grep
  require_cmd awk
  require_cmd date
  require_cmd sort

  local snap
  snap="$(latest_prefixed_snapshot)"

  # Garde de fraîcheur : ne jamais exporter un snapshot périmé (timer HS).
  local snap_epoch now snap_age
  snap_epoch="$(snapshot_epoch "$snap")" \
    || die "nom de snapshot non horodaté : $snap (attendu ${SNAPSHOT_PREFIX}-AAAAMMJJTHHMMSSZ)"
  now="$(date -u +%s)"
  snap_age=$((now - snap_epoch))
  [ "$snap_age" -le "$MAX_SNAPSHOT_AGE" ] \
    || die "dernier snapshot trop ancien (${snap_age}s > ${MAX_SNAPSHOT_AGE}s) : vérifier nixlab-vault-snapshot.timer avant l'export"

  local stamp archive server_archive
  stamp="$(date -u +%Y%m%d)"
  archive="${FULL_PREFIX}-${stamp}.tar.zst.age"
  server_archive="${FULL_PREFIX}-latest.tar.zst.age"

  local tmpdir
  tmpdir="$(mktemp -d "${TMPDIR:-/var/tmp}/nixlab-vault-export.XXXXXX")"
  chmod 700 "$tmpdir"
  # Trap avec chemin déjà développé : fiable même en cas de sortie anticipée.
  trap "rm -rf -- '$tmpdir'" EXIT

  log "export du snapshot $snap vers $archive (archive full autonome)…"
  export_snapshot_archive "$snap" "$tmpdir/volume.tar"

  log "compression zstd…"
  zstd -q -T0 -o "$tmpdir/volume.tar.zst" "$tmpdir/volume.tar"
  rm -f -- "$tmpdir/volume.tar"

  log "chiffrement age (clé publique SSH/age)…"
  age --encrypt --recipients-file "$_BACKUP_RECIPIENT_FILE" \
    --output "$tmpdir/$archive" "$tmpdir/volume.tar.zst"
  rm -f -- "$tmpdir/volume.tar.zst"

  ( cd "$tmpdir" && sha256sum -- "$archive" > "${archive}.sha256" )
  if [ "$server_archive" != "$archive" ]; then
    printf '%s  %s\n' \
      "$(awk '{print $1}' "$tmpdir/$archive.sha256")" "$server_archive" \
      > "$tmpdir/$server_archive.sha256"
  fi

  # Chaque cible déclarée est tentée indépendamment : l'échec de l'une ne doit
  # pas empêcher l'envoi vers les autres. Aucune archive n'est purgée avant
  # upload OK.
  local rc=0 enabled="" idx name path keep remote_archive server_versioned
  for (( idx=0; idx<${#_BACKUP_TARGET_NAMES[@]}; idx++ )); do
    name="${_BACKUP_TARGET_NAMES[$idx]}"
    path="${_BACKUP_TARGET_PATHS[$idx]}"
    keep="${_BACKUP_TARGET_KEEPS[$idx]}"
    server_versioned="${_BACKUP_TARGET_SERVER_VERSIONED[$idx]}"
    if [ "$server_versioned" -eq 1 ]; then
      remote_archive="$server_archive"
    else
      remote_archive="$archive"
    fi
    enabled="${enabled:+$enabled, }$name"
    upload_archive_to_target "$name" "$path" "$keep" "$tmpdir" \
      "$archive" "$remote_archive" "$server_versioned" || rc=1
  done

  [ "$rc" -eq 0 ] \
    || die "au moins un dépôt hors site configuré a échoué (snapshots locaux intacts ; relancer « nixlab-vault-backup export-daily »)"

  log "export quotidien terminé : $archive (cibles : $enabled)"
}

# ----------------------------------------------------------------------------
# check-remote : présence des dernières archives distantes (sans téléchargement)
# ----------------------------------------------------------------------------

# Contrôle non destructif et sans secret : pour chaque cible active, l'archive
# nommée dans LAST_EXPORT_<NOM>_NAME doit exister sur le remote, et son fichier
# .sha256 doit être lisible, bien formé (64 hexadécimaux + nom de l'archive).
# Ne télécharge pas l'archive et ne remplace donc pas un drill de restauration.
cmd_check_remote() {
  require_var FULL_PREFIX
  require_cmd awk
  require_cmd grep
  require_cmd rclone
  require_cmd tr
  load_backup_targets

  local rc=0 idx name path state_key archive base listing sha_line
  for (( idx=0; idx<${#_BACKUP_TARGET_NAMES[@]}; idx++ )); do
    name="${_BACKUP_TARGET_NAMES[$idx]}"
    path="${_BACKUP_TARGET_PATHS[$idx]}"
    state_key="$(printf '%s' "$name" | tr '[:lower:]-' '[:upper:]_')"
    archive="$(backup_state_get "LAST_EXPORT_${state_key}_NAME")"
    if [ -z "$archive" ]; then
      log_warn "[$name] aucune archive enregistrée dans l'état : lancer l'export quotidien avant le contrôle distant"
      rc=1
      continue
    fi
    if [[ ! "$archive" =~ ^[A-Za-z0-9._-]+$ ]] \
      || [[ "$archive" != "${FULL_PREFIX}-"* ]] \
      || [[ "$archive" != *.tar.zst.age ]]; then
      log_warn "[$name] nom d'archive enregistré invalide : « $archive »"
      rc=1
      continue
    fi
    base="${path%/}"
    if ! listing="$(rclone_backup lsf --files-only "${base}/" 2>/dev/null)"; then
      log_warn "[$name] impossible de lister la cible distante : ${base}/"
      rc=1
      continue
    fi
    if ! grep -Fxq -- "$archive" <<< "$listing"; then
      log_warn "[$name] archive distante absente ou inaccessible : ${base}/${archive}"
      rc=1
      continue
    fi
    if ! sha_line="$(rclone_backup cat "${base}/${archive}.sha256" 2>/dev/null)"; then
      log_warn "[$name] somme SHA-256 distante absente ou illisible : ${base}/${archive}.sha256"
      rc=1
      continue
    fi
    if ! printf '%s\n' "$sha_line" | awk -v f="$archive" '
        NF == 2 {
          n = $2
          sub(/^\*/, "", n)
          if (length($1) == 64 && $1 ~ /^[0-9a-f]+$/ && n == f) ok = 1
        }
        END { exit (ok ? 0 : 1) }
      '; then
      log_warn "[$name] somme SHA-256 distante mal formée ou ne correspondant pas à $archive"
      rc=1
      continue
    fi
    log "[$name] OK : archive distante et somme SHA-256 présentes ($archive)"
  done

  [ "$rc" -eq 0 ] \
    || die "vérification des archives distantes en échec sur au moins une cible (voir avertissements ci-dessus)"
  log "check-remote OK : dernière archive et somme SHA-256 présentes sur les ${#_BACKUP_TARGET_NAMES[@]} cible(s)"
}

# ----------------------------------------------------------------------------
# drill : vérification non destructive d'un snapshot (intégrité SQLite)
# ----------------------------------------------------------------------------

# Contrôle l'intégrité d'un volume Vaultwarden extrait (db.sqlite3 + clés RSA).
validate_extracted_volume() { # validate_extracted_volume <dossier_extrait> <label>
  local extract_dir="$1" label="$2" dbfile integrity rsa_count
  dbfile="$(find "$extract_dir" -type f -name db.sqlite3 -print -quit)"
  [ -n "$dbfile" ] || die "$label : db.sqlite3 introuvable"
  [ -s "$dbfile" ] || die "$label : db.sqlite3 vide"
  integrity="$(sqlite3 "$dbfile" 'PRAGMA integrity_check;')"
  [ "$integrity" = "ok" ] || die "$label : intégrité SQLite en échec : $integrity"
  rsa_count="$(find "$extract_dir" -type f -name 'rsa_key*' | wc -l | tr -d ' ')"
  if [ "$rsa_count" -gt 0 ]; then
    log "$label : clés RSA présentes ($rsa_count fichier(s))"
  else
    log_warn "$label : aucune clé RSA trouvée (volume jamais initialisé ?)"
  fi
}

cmd_drill() { # cmd_drill [snapshot]
  local snap="${1:-}"
  require_var POOL
  require_var VOLUME_NAME
  require_var SNAPSHOT_PREFIX
  require_cmd incus
  require_cmd jq
  require_cmd tar
  require_cmd sqlite3
  require_cmd find
  require_cmd mktemp
  require_cmd grep

  if [ -z "$snap" ]; then
    snap="$(latest_prefixed_snapshot)"
  else
    local listing
    listing="$(list_volume_snapshots)" || die "impossible de lister les snapshots de $POOL/$VOLUME_NAME"
    printf '%s\n' "$listing" | grep -Fxq -- "$snap" \
      || die "snapshot inconnu : $snap"
  fi

  local tmpdir
  tmpdir="$(mktemp -d "${TMPDIR:-/var/tmp}/nixlab-vault-drill.XXXXXX")"
  chmod 700 "$tmpdir"
  trap "rm -rf -- '$tmpdir'" EXIT
  mkdir -p "$tmpdir/extract"

  log "drill : export du snapshot $snap (lecture seule)…"
  export_snapshot_archive "$snap" "$tmpdir/export.tar"

  log "drill : extraction de l'archive…"
  tar -xf "$tmpdir/export.tar" -C "$tmpdir/extract"
  validate_extracted_volume "$tmpdir/extract" "drill ($snap)"

  log "drill OK : snapshot $snap intègre (db.sqlite3, PRAGMA integrity_check=ok)"
}

# ----------------------------------------------------------------------------
# restore : restauration locale explicite depuis un snapshot (destructif)
# ----------------------------------------------------------------------------

cmd_restore() { # cmd_restore <snapshot>
  local snap="${1:-}"
  [ -n "$snap" ] || die "usage : nixlab-vault-backup restore <snapshot>"
  require_var POOL
  require_var VOLUME_NAME
  require_var VAULT_INSTANCE
  require_var VAULT_IP
  require_var VAULTWARDEN_PORT
  require_cmd incus
  require_cmd jq
  require_cmd curl
  require_cmd grep

  local listing
  listing="$(list_volume_snapshots)" || die "impossible de lister les snapshots de $POOL/$VOLUME_NAME"
  printf '%s\n' "$listing" | grep -Fxq -- "$snap" \
    || die "snapshot inconnu : $snap"

  log "RESTAURATION destructive : le volume $VOLUME_NAME va être remplacé par le snapshot $snap"
  log "aucun rollback automatique en cas d'échec (action opérateur explicite)."

  local status
  status="$(incus list "$VAULT_INSTANCE" --format json | jq -r '.[0].status // empty')"
  if [ "$status" != "Stopped" ]; then
    log "arrêt de l'instance $VAULT_INSTANCE (état : ${status:-inconnu})…"
    incus stop "$VAULT_INSTANCE"
  else
    log "instance $VAULT_INSTANCE déjà arrêtée"
  fi

  log "restauration du snapshot $snap dans le volume $VOLUME_NAME…"
  incus storage volume snapshot restore "$POOL" "$VOLUME_NAME" "$snap"

  log "redémarrage de l'instance $VAULT_INSTANCE…"
  incus start "$VAULT_INSTANCE"
  wait_instance "$VAULT_INSTANCE"
  wait_vaultwarden_active 120

  log "vérification HTTP locale http://$VAULT_IP:$VAULTWARDEN_PORT/…"
  curl -fsS --max-time 10 "http://$VAULT_IP:$VAULTWARDEN_PORT/" >/dev/null \
    || die "Vaultwarden ne répond pas après restauration sur $VAULT_IP:$VAULTWARDEN_PORT"

  log "restauration terminée depuis le snapshot $snap."
}

# ----------------------------------------------------------------------------
# restore-archive : vérifie/restaure une archive full hors site (non destructif)
# ----------------------------------------------------------------------------

cmd_restore_archive() { # cmd_restore_archive <cible|fichier> [identité_age] [dossier_sortie]
  local source="${1:-}"
  local identity="${2:-${NIXLAB_AGE_IDENTITY_FILE:-}}"
  local outdir="${3:-}"
  [ -n "$source" ] \
    || die "usage : nixlab-vault-backup restore-archive <cible|fichier> [<clé-privée-SSH|age>] [<dossier-sortie>]"
  [ -n "$identity" ] \
    || die "identité requise : 2e argument ou NIXLAB_AGE_IDENTITY_FILE (clé privée SSH de l'opérateur ou clé age escrowée, jamais sur l'hôte en permanence)"
  [ -r "$identity" ] || die "fichier de clé privée (SSH ou age) illisible : $identity"

  require_var FULL_PREFIX
  require_cmd age
  require_cmd zstd
  require_cmd sha256sum
  require_cmd tar
  require_cmd sqlite3
  require_cmd find
  require_cmd mktemp

  local tmpdir
  tmpdir="$(mktemp -d "${TMPDIR:-/var/tmp}/nixlab-vault-restore.XXXXXX")"
  chmod 700 "$tmpdir"
  trap "rm -rf -- '$tmpdir'" EXIT

  local archive_path checksum_dir checksum_file
  if [ -f "$source" ]; then
    [ -r "$source" ] || die "archive illisible : $source"
    archive_path="$source"
    checksum_dir="$(dirname "$source")"
    checksum_file="$(basename "$source").sha256"
    [ -r "$checksum_dir/$checksum_file" ] || die "somme SHA-256 absente : $checksum_dir/$checksum_file"
  else
    load_backup_targets
    local idx found=0 target_versioned=0 dated_only=0 remote_path base name listing
    for (( idx=0; idx<${#_BACKUP_TARGET_NAMES[@]}; idx++ )); do
      if [ "${_BACKUP_TARGET_NAMES[$idx]}" = "$source" ]; then
        remote_path="${_BACKUP_TARGET_PATHS[$idx]}"
        target_versioned="${_BACKUP_TARGET_SERVER_VERSIONED[$idx]}"
        found=1
        break
      fi
    done
    [ "$found" -eq 1 ] \
      || die "cible inconnue : $source (cibles déclarées dans $_BACKUP_CONF_FILE : ${_BACKUP_TARGET_NAMES[*]})"
    base="${remote_path%/}"
    require_cmd rclone
    require_cmd grep
    require_cmd awk
    log "récupération de la dernière archive $source depuis $base…"
    dated_only=$((1 - target_versioned))
    listing="$(list_remote_archives "$base" "$dated_only")" \
      || die "impossible de lister les archives sur $base"
    name="$(printf '%s\n' "$listing" | head -n 1)"
    [ -n "$name" ] || die "aucune archive ${FULL_PREFIX}-*.tar.zst.age sur $base"
    if ! rclone_backup copyto "$base/$name" "$tmpdir/$name"; then
      die "téléchargement impossible : $base/$name"
    fi
    if ! rclone_backup copyto "$base/$name.sha256" "$tmpdir/$name.sha256"; then
      die "téléchargement impossible de la somme SHA-256 : $base/$name.sha256"
    fi
    archive_path="$tmpdir/$name"
    checksum_dir="$tmpdir"
    checksum_file="$name.sha256"
  fi

  log "vérification de la somme SHA-256…"
  if ! ( cd "$checksum_dir" && sha256sum -c "$checksum_file" ); then
    die "somme SHA-256 invalide pour $(basename "$archive_path")"
  fi

  log "déchiffrement age + décompression zstd…"
  if ! age --decrypt --identity "$identity" "$archive_path" \
      | zstd -d -q -o "$tmpdir/volume.tar"; then
    die "échec du déchiffrement age ou de la décompression zstd (clé privée SSH/age correcte ?)"
  fi

  log "extraction et vérification de l'intégrité…"
  mkdir -p "$tmpdir/extract"
  tar -xf "$tmpdir/volume.tar" -C "$tmpdir/extract"
  validate_extracted_volume "$tmpdir/extract" "restore-archive ($(basename "$archive_path"))"

  if [ -n "$outdir" ]; then
    require_cmd install
    mkdir -p "$outdir"
    install -m 0600 "$tmpdir/volume.tar" "$outdir/volume.tar" \
      || die "impossible d'écrire $outdir/volume.tar"
    log "volume.tar prêt : $outdir/volume.tar (importer via incus storage volume import $POOL ... )"
  fi

  log "restore-archive OK : $(basename "$archive_path") intègre."
}

# ----------------------------------------------------------------------------
# Dispatch
# ----------------------------------------------------------------------------

nixlab_backup_main() {
  local cmd="${1:-help}"
  case "$cmd" in
    snapshot)
      [ "$#" -eq 1 ] || die "arguments inattendus pour snapshot"
      cmd_snapshot
      ;;
    list)
      [ "$#" -eq 1 ] || die "arguments inattendus pour list"
      cmd_list
      ;;
    export-daily)
      [ "$#" -eq 1 ] || die "arguments inattendus pour export-daily"
      cmd_export_daily
      ;;
    check-remote)
      [ "$#" -eq 1 ] || die "arguments inattendus pour check-remote"
      cmd_check_remote
      ;;
    drill)
      [ "$#" -le 2 ] || die "trop d'arguments pour drill (drill [snapshot])"
      cmd_drill "${2:-}"
      ;;
    restore)
      [ "$#" -eq 2 ] || die "usage : nixlab-vault-backup restore <snapshot>"
      cmd_restore "$2"
      ;;
    restore-archive)
      [ "$#" -ge 2 ] && [ "$#" -le 4 ] \
        || die "usage : nixlab-vault-backup restore-archive <cible|fichier> [<clé-privée-SSH|age>] [<dossier-sortie>]"
      cmd_restore_archive "${2:-}" "${3:-}" "${4:-}"
      ;;
    help|-h|--help)
      usage
      ;;
    *)
      usage
      die "sous-commande inconnue : $cmd"
      ;;
  esac
}

# Exécution directe depuis le dépôt (hors wrapper Nix) : lancer le dispatch.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  nixlab_backup_main "$@"
fi
