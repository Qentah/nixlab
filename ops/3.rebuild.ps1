#Requires -Version 7.0

$ErrorActionPreference = 'Stop'
$config = Join-Path (Split-Path -Parent $PSScriptRoot) '.ssh\config'

# -t alloue un terminal pour la demande de mot de passe sudo.
ssh -t -F $config -o BatchMode=yes -o ConnectTimeout=10 nixlab-lite 'bash "$HOME/nixlab/scripts/rebuild.sh"'
if ($LASTEXITCODE -ne 0) { throw "Échec du rebuild NixOS (code $LASTEXITCODE)." }
Write-Host 'Rebuild NixOS terminé.'
