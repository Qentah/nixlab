#Requires -Version 7.0

$ErrorActionPreference = 'Stop'
$config = Join-Path (Split-Path -Parent $PSScriptRoot) '.ssh\config'

# Copie temporaire sans secrets : sinon Nix copierait tout ~/nixlab, secrets compris, dans le store.
$remote = @'
set -euo pipefail
build="$(mktemp -d)"
trap 'rm -rf "$build"' EXIT
tar -C ~/nixlab --exclude='./secrets' --exclude='./secrets/*' -cf - . | tar -C "$build" -xf -
sudo nixos-rebuild switch --flake "$build#nixlab"
'@

# -t alloue un terminal pour la demande de mot de passe sudo.
ssh -t -F $config -o BatchMode=yes -o ConnectTimeout=10 nixlab-lite $remote
if ($LASTEXITCODE -ne 0) { throw "Échec du rebuild NixOS (code $LASTEXITCODE)." }
Write-Host 'Rebuild NixOS terminé.'
