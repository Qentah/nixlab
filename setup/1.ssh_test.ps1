#Requires -Version 7.0

$ErrorActionPreference = 'Stop'
$config = Join-Path (Split-Path -Parent $PSScriptRoot) '.ssh\config'

# SSH vérifie lui-même la config, la clé, ses permissions et le serveur.
ssh -F $config -o BatchMode=yes -o IdentitiesOnly=yes -o PasswordAuthentication=no -o PreferredAuthentications=publickey -o ConnectTimeout=10 nixlab-lite true
if ($LASTEXITCODE -ne 0) { throw "Échec de la connexion SSH par clé vers nixlab-lite (code $LASTEXITCODE)." }
Write-Host 'Connexion SSH par clé vers nixlab-lite : OK.'
