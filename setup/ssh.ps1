#Requires -Version 7.0

$ErrorActionPreference = 'Stop'
$sshDir = Join-Path (Split-Path -Parent $PSScriptRoot) '.ssh'
$config = Join-Path $sshDir 'config'

if (-not (Test-Path -LiteralPath $config -PathType Leaf)) { throw "Configuration SSH absente : $config" }

# Vérifications préalables : aucun appel SSH avant qu'elles soient toutes passées.
$aliases = @(Select-String -LiteralPath $config -Pattern '^\s*Host(?:\s*=\s*|\s+)(.+)$' | ForEach-Object {
    $_.Matches[0].Groups[1].Value -split '\s+'
})
$pwAliases = @($aliases | Where-Object { $_ -match 'pw' })
if ($pwAliases.Count -ne 1) { throw "Attendu exactement un Host contenant 'pw' dans $config." }
$alias = $pwAliases[0]

$publicKeys = @(Get-ChildItem -LiteralPath $sshDir -File -Filter '*.pub')
if ($publicKeys.Count -ne 1) { throw "Attendu exactement un fichier .pub dans $sshDir." }
$publicKey = [IO.File]::ReadAllText($publicKeys[0].FullName).Trim()
if ($publicKey -notmatch '^(?:ssh-|ecdsa-|sk-)\S+\s+[A-Za-z0-9+/=]+(?:\s+[^\r\n]*)?$') {
    throw "Clé publique invalide dans $($publicKeys[0].FullName)."
}

$ssh = (Get-Command ssh -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$keyBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($publicKey))
$remoteScript = @'
set -eu
umask 077
install -d -m 700 "$HOME/.ssh"
f="$HOME/.ssh/authorized_keys"
touch "$f"
chmod 600 "$f"
k="$(printf '%s' '__KEY_B64__' | base64 -d)"
grep -Fqx -- "$k" "$f" || printf '\n%s\n' "$k" >> "$f"
'@.Replace('__KEY_B64__', $keyBase64)

# L'alias contient « pw » : forcer le mot de passe ; OpenSSH le demande lui-même.
Write-Host "Connexion à '$alias' avec mot de passe ; ajout de $($publicKeys[0].Name)."
& $ssh -F $config -o BatchMode=no -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive $alias $remoteScript
if ($LASTEXITCODE -ne 0) {
    throw "Échec SSH ($LASTEXITCODE). Le serveur doit autoriser temporairement le mot de passe."
}
Write-Host "Clé publique installée dans ~/.ssh/authorized_keys pour '$alias'."
