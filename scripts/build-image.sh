#!/usr/bin/env bash
# Construit l image NixOS de base (conteneur nixlab-base) et l importe dans
# Incus sous l alias « nixlab-nixos ».
#
# Mécanique :
#   1. nix build .#nixosConfigurations.nixlab-base.config.system.build.tarball
#      -> dossier « tarball/ » contenant nixos-lxc-image-x86_64-linux.tar.xz
#      (archive racine + /sbin/init pointant vers le toplevel embarqué)
#   2. On monte un répertoire « décomposé » au format attendu par Incus 7 :
#      rootfs/ (archive NixOS extraite en root pour préserver propriétaires et
#      liens symboliques), templates/, metadata.yaml, puis
#      « incus image import <dir> --alias nixlab-nixos ».
#      IMPORTANT : rootfs doit être un repertoire contenant la racine du
#      conteneur, pas un fichier. Le démon Incus determine le type d image en
#      cherchant les entrees tar preficees par « rootfs/ » ; un simple fichier
#      « rootfs » ne produit pas cette entree et l import echoue avec
#      « Invalid instance type ».
#   3. L archive embarque déjà « /nix-path-registration » à sa racine : au
#      premier boot, register-nix-paths.service exécute
#      « nix-store --load-db < /nix-path-registration » dans le conteneur, ce
#      qui valide la clôture complète sans transfert de NAR depuis l hôte.
set -euo pipefail

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lab.env"

LOG_PREFIX="build-image"
# Helpers partagés (log, die, require_cmd…) : scripts/lib.sh.
. "${_SCRIPTS_DIR}/lib.sh"

require_cmd nix
require_cmd incus
require_cmd jq
require_cmd sha256sum
require_cmd tar

[ -r "$NIXLAB_AUTHORIZED_KEYS_FILE" ] || die "fichier de clés publiques absent : lancer scripts/bootstrap-host.sh après scripts/provision-ssh.sh"
export NIXLAB_CONTAINER_SSH_PUBLIC_KEY_FILE="$NIXLAB_AUTHORIZED_KEYS_FILE"

cd "$REPO_DIR"

# L archive construite est l identité immuable de l image. La consulter avant
# toute extraction évite les écritures disque coûteuses si l image est déjà à jour.
log "évaluation + construction de l image de base (peut prendre plusieurs minutes)…"
nix build --impure --print-build-logs ".#nixosConfigurations.nixlab-base.config.system.build.tarball"

TARBALL_DIR="$(readlink -f result)"
# L'archive se trouve dans le sous-dossier « tarball/ » du résultat.
TARBALL="$(find "$TARBALL_DIR" -name '*.tar.xz' | head -1)"
[ -n "$TARBALL" ] || die "aucune archive tar.xz trouvée dans $TARBALL_DIR"
log "archive construite : $TARBALL"
TARBALL_SHA256="$(sha256sum "$TARBALL" | cut -d' ' -f1)"

# L'identité de l'archive suffit à décider si le rootfs doit être préparé.
# On interroge Incus avant l'extraction, qui est l'opération coûteuse.
IMAGE_FORMAT_VERSION=2
IMAGE_METADATA="$(incus image info "$IMAGE_ALIAS" --format json 2>/dev/null || true)"
IMAGE_FINGERPRINT="$(printf '%s' "$IMAGE_METADATA" | jq -r '.fingerprint // empty' 2>/dev/null || true)"
IMAGE_TARBALL_SHA256="$(printf '%s' "$IMAGE_METADATA" | jq -r '.properties["nixlab.tarball-sha256"] // empty' 2>/dev/null || true)"
IMAGE_STORED_FORMAT_VERSION="$(printf '%s' "$IMAGE_METADATA" | jq -r '.properties["nixlab.image-format-version"] // empty' 2>/dev/null || true)"
if [ -n "$IMAGE_FINGERPRINT" ] && [ -n "$IMAGE_TARBALL_SHA256" ]; then
  if [ "$IMAGE_TARBALL_SHA256" = "$TARBALL_SHA256" ] \
    && [ "$IMAGE_STORED_FORMAT_VERSION" = "$IMAGE_FORMAT_VERSION" ]; then
    log "l image $IMAGE_ALIAS est déjà identique (SHA-256 $IMAGE_TARBALL_SHA256, format $IMAGE_FORMAT_VERSION) : extraction et import ignorés"
    incus image list
    log "terminé. Instance à créer ensuite : scripts/deploy.sh instances"
    exit 0
  fi
fi

# L archive embarque le fichier d enregistrement des chemins du store.
# (lecture directe sans pipe : grep -q ferme tot trop tôt et tar meurt en
# SIGPIPE, ce qui rend la vérification dans un pipeline non fiable)
mkdir -p "$REPO_DIR/.cache"
tar tf "$TARBALL" > "$REPO_DIR/.cache/tarlist.txt"
grep -qx "nix-path-registration" "$REPO_DIR/.cache/tarlist.txt" \
  || die "l archive ne contient pas nix-path-registration"
rm -f "$REPO_DIR/.cache/tarlist.txt"

# --- Montage du répertoire « décomposé » attendu par Incus ---
# Format Incus 7.x : un répertoire contenant
#   rootfs/        <- repertoire (PAS un fichier !) contenant la racine du
#                     conteneur : l archive NixOS doit y etre extraite.
#                     Le démon Incus detecte le type d image en cherchant les
#                     entrees tar preficees par « rootfs/ » ; un simple fichier
#                     « rootfs » ne produit pas cette entree -> « Invalid
#                     instance type ».
#   templates/     <- repertoire de templates (vide acceptable)
#   metadata.yaml  <- metadata d image
WORK="$REPO_DIR/.cache/image"
# Les chemins du Nix store extraits sont en lecture seule (répertoires 0555) :
# rm -rf échoue même pour le propriétaire (bit d'écriture absent sur les
# répertoires) — d'où le repli sudo, qui couvre aussi une extraction
# précédente menée en root. Sans ce repli, set -e tue le script au
# nettoyage d'un rootfs déjà extrait (seconde exécution).
rm -rf "$WORK" 2>/dev/null || sudo rm -rf "$WORK"
mkdir -p "$WORK/templates"
sudo mkdir -p "$WORK/rootfs"
sudo chown root:root "$WORK/rootfs"

log "extrait l archive dans rootfs/ et prepare l import…"
sudo tar --numeric-owner -xJf "$TARBALL" -C "$WORK/rootfs"
[ "$(sudo stat -c '%u' "$WORK/rootfs")" = 0 ] \
  || die "rootfs doit appartenir à root pour préserver les permissions système"
sudo test -L "$WORK/rootfs/var/run" \
  || die "l image extraite ne contient pas le lien /var/run vers /run"
cat > "$WORK/metadata.yaml" <<YAML
architecture: x86_64
creation_date: 1733011200
properties:
  description: "Image NixOS de base du lab NixLab (container nixlab-base)"
  "os": "NixOS"
  "nixlab.tarball-sha256": "$TARBALL_SHA256"
  "nixlab.image-format-version": "$IMAGE_FORMAT_VERSION"
YAML

# --- Remplacement de l alias Incus ---
# NOTE : l import depuis un REPERTOIRE exige root côté Incus (contrôle euid
# interne, pas contournable par un groupe d'administration) : d'où le sudo.
# L'import en lecture seule (list) reste en utilisateur courant.
if [ -n "$IMAGE_FINGERPRINT" ]; then
  log "suppression de l ancienne image $IMAGE_ALIAS ($IMAGE_FINGERPRINT)…"
  sudo incus image delete "$IMAGE_FINGERPRINT"
fi

log "import dans Incus (alias $IMAGE_ALIAS)…"
sudo incus image import "$WORK" --alias "$IMAGE_ALIAS"

log "images disponibles :"
incus image list

log "terminé. Instance à créer ensuite : scripts/deploy.sh instances"
