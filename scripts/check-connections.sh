#!/usr/bin/env bash
# Vérifie la présence du fichier local de paramètres SSH du lab.
#
# `.ssh/connections.conf` est ignoré par Git et détient les vraies valeurs
# de cette machine. `.ssh/connections.conf.example` n'est qu'un gabarit.
#
# Usage : scripts/check-connections.sh
# Code de sortie : 0 si le fichier existe, 1 sinon (avec consigne).
set -euo pipefail

# Répertoire du repo (dossier parent de scripts/), sans dépendre de lab.env
# (qui exige Nix, indisponible sur le poste de développement Windows).
_SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${REPO_DIR:-$(dirname "$_SCRIPTS_DIR")}"

CONF="$REPO_DIR/.ssh/connections.conf"
EXAMPLE="$REPO_DIR/.ssh/connections.conf.example"

if [ -f "$CONF" ]; then
  echo "check-connections: fichier de connexion présent : $CONF"
  exit 0
fi

echo "check-connections: ERREUR — $CONF est absent." >&2
echo "Ce fichier est local et ignoré par Git ; il détient les vraies valeurs" >&2
echo "SSH de cette machine (hôte, utilisateur, mot de passe, port)." >&2
echo "Crée-le à partir du gabarit :" >&2
echo "  cp \"$EXAMPLE\" \"$CONF\"" >&2
echo "puis adapte les valeurs (voir README.md, section « Accès SSH rapide »)." >&2
echo "Ne jamais committer $CONF." >&2
exit 1
