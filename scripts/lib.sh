# Helpers partagés des scripts d'exploitation NixLab. À sourcer APRÈS lab.env
# (qui fournit AGE_KEYFILE, VOLUME_NAME, etc.). Une sonde, un correctif :
# tous les scripts en bénéficient (localité). Voir GLOSSARY.md.

log() { printf '[%s] %s\n' "${LOG_PREFIX:-nixlab}" "$*"; }
log_warn() { printf '[%s] AVERTISSEMENT : %s\n' "${LOG_PREFIX:-nixlab}" "$*" >&2; }
die() { printf '[%s] ERREUR : %s\n' "${LOG_PREFIX:-nixlab}" "$*" >&2; exit 1; }

# Exige une commande dans le PATH.
require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "commande « $1 » introuvable (installer via nix/environment)"
}

# L'instance est-elle joignable ? Sonde : les conteneurs nixlab-base n'ont pas
# /bin/true (le socle est minimal) — d'où « bash -c true » plutôt que test binaire.
instance_ready() { # instance_ready <nom>
  incus exec "$1" -- bash -c true >/dev/null 2>&1
}

# Attend qu'une instance réponde (démarrage, restauration, bascule de config).
wait_instance() { # wait_instance <nom> [timeout_s]
  local name="$1" timeout="${2:-120}" waited=0
  log "attente que $name réponde (max ${timeout}s)…"
  while [ "$waited" -lt "$timeout" ]; do
    if instance_ready "$name"; then
      log "$name répond"
      return 0
    fi
    sleep 3
    waited=$((waited + 3))
  done
  die "$name ne répond pas après ${timeout}s — voir « incus info $name » et « incus console $name »"
}

# Première adresse IPv4 globale d'une instance (peu importe la version d'Incus :
# recherche récursive des .addresses dans le JSON de « incus list »). Vide sinon.
incus_instance_ip() { # incus_instance_ip <nom>
  incus list "$1" --format json 2>/dev/null \
    | jq -r '
        [ .. | objects | .addresses? // empty | .[]?
          | select(.family? == "inet" and (.scope? // "global") == "global")
          | .address ]
        | .[0] // empty' 2>/dev/null || true
}

# Localise le volume Incus (driver « dir ») sur l'hôte. Remplit les globales
# VOL_PARENT (répertoire du volume lui-même) et VOLPATH (répertoire parent où
# poser l archive de backup). Meurt si le volume est introuvable.
volume_path() {
  # Les volumes custom Incus sont stockés sous custom/<pool>_<volume>
  # (ex. custom/default_nixlab-vaultwarden) : on cherche donc un répertoire
  # dont le nom se termine par le nom du volume, dans un dossier custom/.
  VOL_PARENT="$(sudo find /var/lib/incus/storage-pools -path '*/custom/*' -type d -name "*${VOLUME_NAME}" 2>/dev/null | head -1)"
  [ -n "$VOL_PARENT" ] || die "volume $VOLUME_NAME introuvable dans les storage-pools"
  VOLPATH="$(dirname "$VOL_PARENT")"
}

# Clé publique age (ligne « # public key: … » du fichier de clé). Affiche
# simplement la valeur (vide si absente) ; l appelant décide de mourir ou non.
age_pub() { # age_pub
  sed -n 's/^# public key: //p' "$AGE_KEYFILE" 2>/dev/null | head -1
}