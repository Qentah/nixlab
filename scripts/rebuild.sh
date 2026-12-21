#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT

# Copie sans secrets ni .git : Nix ne doit pas les copier dans le store.
tar -C "$repo" --exclude='./secrets' --exclude='./secrets/*' --exclude='./.git' --exclude='./.git/*' -cf - . | tar -C "$build" -xf -

sudo nixos-rebuild switch --flake "$build#nixlab"
