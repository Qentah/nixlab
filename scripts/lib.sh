# Helpers partagés des scripts d'exploitation NixLab. À sourcer APRÈS lab.env.
# Une sonde, un correctif : tous les scripts en bénéficient (localité).
# Voir AGENTS.md (§ 7, arborescence).

log() { printf '[%s] %s\n' "${LOG_PREFIX:-nixlab}" "$*"; }
log_warn() { printf '[%s] AVERTISSEMENT : %s\n' "${LOG_PREFIX:-nixlab}" "$*" >&2; }
die() { printf '[%s] ERREUR : %s\n' "${LOG_PREFIX:-nixlab}" "$*" >&2; exit 1; }

# Wrapper : toutes les invocations « incus » passent par sudo, car la session
# SSH courante peut ne pas avoir le groupe incus-admin actif après un
# nixos-rebuild switch (groupes fixés au login). L'import/delete exigeaient
# déjà root ; on uniformise pour éviter les « permission denied » sur le socket.
incus() { sudo incus "$@"; }

# Exige une commande dans le PATH.
require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "commande « $1 » introuvable (installer via nix/environment)"
}

# L'instance est-elle joignable ? Sonde : les conteneurs nixlab-base n'ont pas
# /bin/true (le socle est minimal) — d'où « bash -c true » plutôt que test binaire.
instance_ready() { # instance_ready <nom>
  incus exec "$1" -- bash -c true >/dev/null 2>&1
}

# Attend qu'une instance réponde (démarrage ou bascule de configuration).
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

# Exige une adresse IPv4 globale pour une instance, avec un diagnostic commun.
require_instance_ip() { # require_instance_ip <nom>
  local name="$1" ip
  ip="$(incus_instance_ip "$name")"
  [ -n "$ip" ] || die "pas d'adresse IPv4 globale pour $name — instance démarrée ?"
  printf '%s\n' "$ip"
}