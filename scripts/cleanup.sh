#!/usr/bin/env bash
# Nettoyage NixLab : supprime les générations NixOS obsolètes, le store Nix
# inaccessible, les caches de build, les liens result et les images Incus
# temporaires. Conserve TOUJOURS la génération NixOS courante ET la précédente
# (hôte, vault-01 et assistant-01) pour permettre un rollback manuel.
#
# Usage : scripts/cleanup.sh [--dry-run]
#   --dry-run, -n : affiche le plan sans rien modifier
#   --help, -h    : affiche cette aide
#
# À exécuter sur l'hôte (comme deploy.sh) ; les opérations privilégiées passent
# par sudo. Ne touche ni aux secrets, ni aux sauvegardes, ni aux volumes, ni
# aux instances Incus.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage : scripts/cleanup.sh [--dry-run]

Nettoie les éléments temporaires du lab NixLab sur l'hôte et dans les conteneurs
NixOS (vault-01, assistant-01) :
  - générations NixOS obsolètes (la courante et la précédente sont conservées),
    puis mise à jour du menu GRUB (hôte) et GC du store Nix de chaque conteneur ;
  - cache npm régénérable de assistant-01 (.npm/_cacache, .npm/_logs) ;
  - cache de build du dépôt (.cache), liens result/result-* du dépôt,
    cache d'évaluation Nix de l'opérateur (~/.cache/nix), /tmp/nixlab-* ;
  - images Incus sans alias ET non référencées par une instance.

Sont toujours conservés : secrets et configurations, volume Vaultwarden,
snapshots et sauvegardes, instances Incus, images Incus avec alias ou utilisées,
installation DSH et état/workspace de l'assistant, etc. Le script n'effectue
aucun rollback automatique.

Options :
  -n, --dry-run   affiche le plan sans aucune modification
  -h, --help      affiche cette aide
EOF
}

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run|-n) DRY_RUN=1 ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

LOG_PREFIX="cleanup"
. "${_SCRIPTS_DIR}/lib.sh"

require_cmd nix
require_cmd jq
require_cmd incus
require_cmd sudo

# Surcharge de test uniquement (hors hôte) : permet de simuler un profil dans
# un dossier temporaire sans dépendre de /nix.
PROFILES_DIR="${NIXLAB_PROFILES_DIR:-/nix/var/nix/profiles}"
SYSTEM_PROFILE="$PROFILES_DIR/system"
ASSISTANT_NPM_CACHE_ROOT="/var/lib/nixlab-assistant/.npm"

# --- Aides générations -------------------------------------------------------
# Renseigne PREVIOUS_KEPT et GENERATIONS_TO_DELETE : garde la génération
# courante et la précédente (plus grand numéro strictement inférieur à la
# courante) ; purge les numéros plus anciens. En état normal, la courante est
# la plus récente : il ne reste donc que courante + précédente. Par sécurité,
# une génération plus récente que la courante (cas d'un rollback) n'est jamais
# supprimée par ce nettoyage.
plan_generation_prune() { # plan_generation_prune <courante> <numéros...>
  local current="$1" g prev=""
  shift
  for g in "$@"; do
    if [ "$g" -lt "$current" ]; then
      if [ -z "$prev" ] || [ "$g" -gt "$prev" ]; then prev="$g"; fi
    fi
  done
  PREVIOUS_KEPT="$prev"
  GENERATIONS_TO_DELETE=()
  for g in "$@"; do
    if [ "$g" -ge "$current" ]; then continue; fi
    if [ -n "$prev" ] && [ "$g" -eq "$prev" ]; then continue; fi
    GENERATIONS_TO_DELETE+=("$g")
  done
}

# Numéros de générations d'un dossier de profils (system-N-link), triés.
local_generations() { # local_generations <dossier-profils>
  local d="$1" link name
  for link in "$d"/system-*-link; do
    [ -L "$link" ] || continue
    name="${link##*/}"
    name="${name#system-}"
    name="${name%-link}"
    if [[ "$name" =~ ^[0-9]+$ ]]; then printf '%s\n' "$name"; fi
  done | sort -n
}

# Transforme une cible de lien « system-N-link » (ou son chemin) en numéro N.
current_generation() { # current_generation <cible-lien-system>
  local target="$1" name
  name="${target##*/}"
  name="${name#system-}"
  name="${name%-link}"
  [[ "$name" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$name"
}

# Supprime un ensemble de chemins (fichiers, caches, liens) ; compte rendu
# unique et respect du mode dry-run.
remove_paths() { # remove_paths <description> <chemins...>
  local desc="$1" p
  local -a existing=()
  shift
  for p in "$@"; do
    if [ -e "$p" ] || [ -L "$p" ]; then existing+=("$p"); fi
  done
  if [ "${#existing[@]}" -eq 0 ]; then return 0; fi
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[dry-run] supprimerait $desc : ${existing[*]}"
  else
    sudo rm -rf -- "${existing[@]}"
    log "supprimé : $desc"
  fi
}

# Purge uniquement les caches npm régénérables de l'assistant : ni dsh/, ni
# son workspace (profil Chromium/Pinchtab inclus) ne sont touchés.
cleanup_assistant_npm_cache() { # cleanup_assistant_npm_cache <instance>
  local inst="$1" path
  for path in "$ASSISTANT_NPM_CACHE_ROOT/_cacache" "$ASSISTANT_NPM_CACHE_ROOT/_logs"; do
    if incus exec "$inst" -- test -e "$path" >/dev/null 2>&1; then
      if [ "$DRY_RUN" -eq 1 ]; then
        log "[dry-run] supprimerait le cache npm régénérable $inst:$path"
      else
        incus exec "$inst" -- rm -rf -- "$path"
        log "supprimé : cache npm régénérable $inst:$path"
      fi
    fi
  done
}

# Élague un conteneur NixOS puis lance son GC. En cas de profil désynchronisé,
# la configuration courante est d'abord enregistrée comme nouvelle génération.
cleanup_container() { # cleanup_container <instance>
  local inst="$1" status runtime profile_target current_link current needs_sync=0 previous=""
  local -a gens=() to_delete=()
  status="$(incus list "$inst" --format json 2>/dev/null | jq -r '.[0].status // empty' 2>/dev/null || true)"
  if [ "$status" != "Running" ]; then
    log_warn "instance $inst absente ou non démarrée (${status:-absente}) : profil et store du conteneur non nettoyés"
    return 0
  fi
  runtime="$(incus exec "$inst" -- readlink -f /run/current-system 2>/dev/null || true)"
  if [ -z "$runtime" ]; then
    log_warn "impossible de lire /run/current-system dans $inst : profil et store du conteneur non nettoyés"
    return 0
  fi
  profile_target="$(incus exec "$inst" -- readlink -f "$SYSTEM_PROFILE" 2>/dev/null || true)"
  if [ "$runtime" != "$profile_target" ]; then
    needs_sync=1
    log "$inst : la configuration courante n'est pas dans le profil NixOS ; elle y sera enregistrée avant purge pour préserver le rollback…"
    if [ "$DRY_RUN" -eq 0 ]; then
      incus exec "$inst" -- nix-env --profile "$SYSTEM_PROFILE" --set "$runtime"
      needs_sync=0
    fi
  fi
  current_link="$(incus exec "$inst" -- readlink "$SYSTEM_PROFILE" 2>/dev/null || true)"
  current="$(current_generation "$current_link" || true)"
  [ -n "$current" ] || die "génération courante illisible dans $inst ($current_link)"
  mapfile -t gens < <(
    incus exec "$inst" -- ls "$PROFILES_DIR" 2>/dev/null \
      | sed -n 's/^system-\([0-9][0-9]*\)-link$/\1/p' | sort -n
  )
  if [ "$needs_sync" -eq 1 ] && [ "$DRY_RUN" -eq 1 ]; then
    # Le profil n'a pas été muté en dry-run : la prochaine génération sera
    # N+1 (courante) et N (précédente) sera conservée.
    previous="$current"
    current=$((current + 1))
    for g in "${gens[@]}"; do
      if [ "$g" -lt "$current" ] && [ "$g" -ne "$previous" ]; then to_delete+=("$g"); fi
    done
  else
    plan_generation_prune "$current" "${gens[@]}"
    previous="$PREVIOUS_KEPT"
    to_delete=("${GENERATIONS_TO_DELETE[@]}")
  fi
  log "générations NixOS $inst : courante=$current, précédente conservée=${previous:-aucune}, à supprimer=${to_delete[*]:-aucune}"
  if [ -z "$previous" ]; then
    log_warn "aucune génération précédente dans $inst : rollback conteneur indisponible"
  fi
  if [ "${#to_delete[@]}" -gt 0 ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      log "[dry-run] supprimerait les générations NixOS $inst : ${to_delete[*]}"
    else
      incus exec "$inst" -- nix-env --profile "$SYSTEM_PROFILE" --delete-generations "${to_delete[@]}"
      log "générations NixOS $inst supprimées : ${to_delete[*]}"
      # Noms de liens explicites : « $current-link » se lit à tort comme la
      # variable current_link ; on dérive le nom du numéro de génération.
      incus exec "$inst" -- test -L "$PROFILES_DIR/system-${current}-link" \
        || die "génération courante $inst absente après purge (rollback menacé)"
      if [ -n "$previous" ]; then
        incus exec "$inst" -- test -L "$PROFILES_DIR/system-${previous}-link" \
          || die "génération précédente $inst absente après purge (rollback menacé)"
      fi
    fi
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[dry-run] lancerait nix store gc dans $inst"
  else
    log "nettoyage du store Nix de $inst (nix store gc)…"
    incus exec "$inst" -- nix store gc 2>&1 | tail -n 3
  fi
  if [ "$inst" = "$ASSISTANT_INSTANCE" ]; then
    cleanup_assistant_npm_cache "$inst"
  fi
  CLEANED_GENERATIONS+=" ; $inst=$current${previous:+,$previous}"
}

if [ "$DRY_RUN" -eq 1 ]; then log "mode dry-run : aucune modification ne sera effectuée"; fi

# --- Plan : générations de l'hôte -------------------------------------------
[ -L "$SYSTEM_PROFILE" ] || die "profil système introuvable : $SYSTEM_PROFILE"
HOST_CURRENT="$(current_generation "$(readlink "$SYSTEM_PROFILE")")" \
  || die "génération courante illisible : $(readlink "$SYSTEM_PROFILE")"
mapfile -t HOST_GENS < <(local_generations "$PROFILES_DIR")
plan_generation_prune "$HOST_CURRENT" "${HOST_GENS[@]}"
HOST_PREVIOUS="$PREVIOUS_KEPT"
HOST_DELETE=("${GENERATIONS_TO_DELETE[@]}")
log "générations NixOS hôte : courante=$HOST_CURRENT, précédente conservée=${HOST_PREVIOUS:-aucune}, à supprimer=${HOST_DELETE[*]:-aucune}"
if [ -z "$HOST_PREVIOUS" ]; then
  log_warn "aucune génération hôte antérieure à la courante : rollback hôte indisponible"
fi
CLEANED_GENERATIONS="hôte=$HOST_CURRENT${HOST_PREVIOUS:+,$HOST_PREVIOUS}"

# --- Plan : images Incus temporaires ----------------------------------------
# Une image est conservée si elle porte au moins un alias OU si une instance
# (arrêtée ou non) la référence comme image de base. Seules les images sans
# alias et non utilisées sont supprimées.
USED_IMAGES="$(incus list --format json | jq -r '.[].config["volatile.base_image"] // empty' | sort -u)"
mapfile -t STALE_IMAGES < <(
  incus image list --format json | jq -r --arg used "$USED_IMAGES" '
    ($used | split("\n") | map(select(length > 0))) as $u
    | .[]
    | select((.aliases | length) == 0)
    | select(.fingerprint as $f | ($u | index($f)) == null)
    | .fingerprint'
)
log "images Incus temporaires (sans alias, non utilisées) : ${STALE_IMAGES[*]:-aucune}"

# --- Nettoyage des conteneurs NixOS -----------------------------------------
for instance in "$VAULT_INSTANCE" "$ASSISTANT_INSTANCE"; do
  cleanup_container "$instance"
done

# --- Application -------------------------------------------------------------
if [ "${#HOST_DELETE[@]}" -gt 0 ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[dry-run] supprimerait les générations NixOS hôte : ${HOST_DELETE[*]}"
  else
    sudo nix-env --profile "$SYSTEM_PROFILE" --delete-generations "${HOST_DELETE[@]}"
    log "générations NixOS hôte supprimées : ${HOST_DELETE[*]}"
    [ -L "$PROFILES_DIR/system-$HOST_CURRENT-link" ] || die "génération courante hôte absente après purge (rollback menacé)"
    if [ -n "$HOST_PREVIOUS" ]; then
      [ -L "$PROFILES_DIR/system-$HOST_PREVIOUS-link" ] || die "génération précédente hôte absente après purge (rollback menacé)"
    fi
  fi
  # GRUB référence les générations du profil : régénérer le menu après purge
  # (le mode boot ne touche pas aux services en cours).
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[dry-run] mettrait à jour le menu GRUB (switch-to-configuration boot)"
  else
    log "mise à jour du menu GRUB…"
    sudo /run/current-system/bin/switch-to-configuration boot
  fi
fi

for fingerprint in "${STALE_IMAGES[@]}"; do
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[dry-run] supprimerait l'image Incus temporaire $fingerprint (sans alias, non utilisée)"
  else
    log "suppression de l'image Incus temporaire $fingerprint (sans alias, non utilisée)…"
    incus image delete "$fingerprint"
  fi
done

# --- Temporaires : liens result, caches, /tmp nixlab -------------------------
RESULT_PATHS=()
for p in "$REPO_DIR"/result "$REPO_DIR"/result-*; do
  if [ -L "$p" ]; then RESULT_PATHS+=("$p"); fi
done
if [ "${#RESULT_PATHS[@]}" -gt 0 ]; then remove_paths "liens result du dépôt" "${RESULT_PATHS[@]}"; fi
remove_paths "cache de build du dépôt (.cache)" "$REPO_DIR/.cache"
remove_paths "cache d'évaluation Nix de l'opérateur (~/.cache/nix)" "$HOME/.cache/nix"

TMP_PATHS=()
for p in /tmp/nixlab-*; do
  if [ -e "$p" ] || [ -L "$p" ]; then TMP_PATHS+=("$p"); fi
done
if [ "${#TMP_PATHS[@]}" -gt 0 ]; then remove_paths "fichiers temporaires /tmp/nixlab-*" "${TMP_PATHS[@]}"; fi

# --- Collecte des orphelins du store Nix -------------------------------------
if [ "$DRY_RUN" -eq 1 ]; then
  log "[dry-run] lancerait nix store gc sur l'hôte"
else
  log "nettoyage du store Nix de l'hôte (nix store gc)…"
  sudo nix store gc 2>&1 | tail -n 3
fi

log "nettoyage terminé — conservation NixOS : $CLEANED_GENERATIONS"
