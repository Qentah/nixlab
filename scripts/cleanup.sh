#!/usr/bin/env bash
# Nettoyage NixLab : supprime les générations NixOS obsolètes, le store Nix
# inaccessible, les caches de build, les liens result et les images Incus
# temporaires. Conserve TOUJOURS la génération NixOS courante ET la précédente
# (hôte et vault-01) pour permettre un rollback manuel.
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

Nettoie les éléments temporaires du lab NixLab sur l'hôte et dans vault-01 :
  - générations NixOS obsolètes (la courante et la précédente sont conservées),
    puis mise à jour du menu GRUB (hôte) ;
  - store Nix inaccessible (nix store gc) de l'hôte et de vault-01 ;
  - cache de build du dépôt (.cache), liens result/result-* du dépôt,
    cache d'évaluation Nix de l'opérateur (~/.cache/nix), /tmp/nixlab-* ;
  - images Incus sans alias ET non référencées par une instance.

Sont toujours conservés : secrets et configurations, volume Vaultwarden,
snapshots et sauvegardes, instances Incus, images Incus avec alias ou utilisées,
etc. Le script n'effectue aucun rollback automatique.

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

PROFILES_DIR="/nix/var/nix/profiles"
SYSTEM_PROFILE="$PROFILES_DIR/system"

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

# --- Plan : générations de vault-01 -----------------------------------------
VAULT_STATUS="$(incus list "$VAULT_INSTANCE" --format json 2>/dev/null | jq -r '.[0].status // empty' 2>/dev/null || true)"
VAULT_AVAILABLE=0
VAULT_NEEDS_SYNC=0
VAULT_CURRENT=""
VAULT_PREVIOUS=""
VAULT_DELETE=()
if [ "$VAULT_STATUS" = "Running" ]; then
  VAULT_RUNTIME="$(incus exec "$VAULT_INSTANCE" -- readlink -f /run/current-system 2>/dev/null || true)"
  VAULT_PROFILE_TARGET="$(incus exec "$VAULT_INSTANCE" -- readlink -f /nix/var/nix/profiles/system 2>/dev/null || true)"
  if [ -z "$VAULT_RUNTIME" ]; then
    log_warn "impossible de lire /run/current-system dans $VAULT_INSTANCE : profil et store du conteneur non nettoyés"
  else
    VAULT_AVAILABLE=1
    if [ "$VAULT_RUNTIME" != "$VAULT_PROFILE_TARGET" ]; then
      VAULT_NEEDS_SYNC=1
      log "$VAULT_INSTANCE : la configuration courante n'est pas dans le profil NixOS ; elle y sera enregistrée avant purge pour préserver le rollback…"
      if [ "$DRY_RUN" -eq 0 ]; then
        incus exec "$VAULT_INSTANCE" -- nix-env --profile "$PROFILES_DIR/system" --set "$VAULT_RUNTIME"
      fi
    fi
    VAULT_CURRENT_LINK="$(incus exec "$VAULT_INSTANCE" -- readlink "$SYSTEM_PROFILE" 2>/dev/null || true)"
    VAULT_CURRENT="$(current_generation "$VAULT_CURRENT_LINK" || true)"
    [ -n "$VAULT_CURRENT" ] || die "génération courante illisible dans $VAULT_INSTANCE ($VAULT_CURRENT_LINK)"
    mapfile -t VAULT_GENS < <(
      incus exec "$VAULT_INSTANCE" -- ls "$PROFILES_DIR" 2>/dev/null \
        | sed -n 's/^system-\([0-9][0-9]*\)-link$/\1/p' | sort -n
    )
    if [ "$VAULT_NEEDS_SYNC" -eq 1 ] && [ "$DRY_RUN" -eq 1 ]; then
      # Le profil n'a pas été muté en dry-run : la prochaine génération sera
      # N+1 (courante) et N (précédente) sera conservée.
      VAULT_PREVIOUS="$VAULT_CURRENT"
      VAULT_CURRENT=$((VAULT_CURRENT + 1))
      for g in "${VAULT_GENS[@]}"; do
        if [ "$g" -lt "$VAULT_CURRENT" ] && [ "$g" -ne "$VAULT_PREVIOUS" ]; then VAULT_DELETE+=("$g"); fi
      done
    else
      plan_generation_prune "$VAULT_CURRENT" "${VAULT_GENS[@]}"
      VAULT_PREVIOUS="$PREVIOUS_KEPT"
      VAULT_DELETE=("${GENERATIONS_TO_DELETE[@]}")
    fi
    log "générations NixOS $VAULT_INSTANCE : courante=$VAULT_CURRENT, précédente conservée=${VAULT_PREVIOUS:-aucune}, à supprimer=${VAULT_DELETE[*]:-aucune}"
    if [ -z "$VAULT_PREVIOUS" ]; then
      log_warn "aucune génération précédente dans $VAULT_INSTANCE : rollback conteneur indisponible"
    fi
  fi
else
  log_warn "instance $VAULT_INSTANCE absente ou non démarrée (${VAULT_STATUS:-absente}) : profil et store du conteneur non nettoyés"
fi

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

if [ "$VAULT_AVAILABLE" -eq 1 ] && [ "${#VAULT_DELETE[@]}" -gt 0 ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    log "[dry-run] supprimerait les générations NixOS $VAULT_INSTANCE : ${VAULT_DELETE[*]}"
  else
    incus exec "$VAULT_INSTANCE" -- nix-env --profile "$PROFILES_DIR/system" --delete-generations "${VAULT_DELETE[@]}"
    log "générations NixOS $VAULT_INSTANCE supprimées : ${VAULT_DELETE[*]}"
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
  log "[dry-run] lancerait nix store gc sur l'hôte (et sur $VAULT_INSTANCE si disponible)"
else
  log "nettoyage du store Nix de l'hôte (nix store gc)…"
  sudo nix store gc 2>&1 | tail -n 3
  if [ "$VAULT_AVAILABLE" -eq 1 ]; then
    log "nettoyage du store Nix de $VAULT_INSTANCE (nix store gc)…"
    incus exec "$VAULT_INSTANCE" -- nix store gc 2>&1 | tail -n 3
  fi
fi

log "nettoyage terminé — conservation NixOS : hôte=$HOST_CURRENT${HOST_PREVIOUS:+,$HOST_PREVIOUS} ; $VAULT_INSTANCE=${VAULT_CURRENT:-?}${VAULT_PREVIOUS:+,$VAULT_PREVIOUS}"
