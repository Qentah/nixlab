#!/usr/bin/env bash
# Lance les tests hermétiques de NixLab : aucun Nix, Incus, réseau ni envoi réel.
#
# Prérequis : bash, jq, python3 et outils usuels (coreutils, curl, openssl…).
# Tous les tests du dépôt sont hermétiques (doublures locales) et lancés localement.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TESTS=(
  tests/backup-kdrive.sh
  tests/backup-snapshot.sh
  tests/cleanup.sh
  tests/health.sh
  tests/events-journal.sh
  tests/assistant.sh
)

for test in "${TESTS[@]}"; do
  [ -f "$test" ] || { echo "ECHEC : test hermétique introuvable : $test" >&2; exit 1; }
  echo "=== $test ==="
  bash "$test"
done

echo "OK : ${#TESTS[@]} test(s) hermétique(s) réussi(s)."
