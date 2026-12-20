#!/usr/bin/env bash
# Lance les tests hermétiques de NixLab : aucun Nix, Incus, réseau ni envoi réel.
#
# Les tests non hermétiques (tests/assistant.sh, tests/events-journal.sh) exigent
# l'hôte/Nix et restent hors CI. N'ajouter ici que des tests hermétiques.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TESTS=(
  tests/backup-kdrive.sh
)

for test in "${TESTS[@]}"; do
  [ -f "$test" ] || { echo "ECHEC : test hermétique introuvable : $test" >&2; exit 1; }
  echo "=== $test ==="
  bash "$test"
done

echo "OK : ${#TESTS[@]} test(s) hermétique(s) réussi(s)."
