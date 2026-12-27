#Requires -Version 7.0

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$config = Join-Path $repo '.ssh\config'
$alias = 'nixlab-lite'

# Fichiers suivis + tout secrets/, y compris les fichiers ignorés (sans .git).
$tracked = @(& git -C $repo -c core.quotepath=false ls-files)
if ($LASTEXITCODE -ne 0) { throw 'git ls-files a échoué.' }
$files = $tracked + @(
    Get-ChildItem (Join-Path $repo 'secrets') -Recurse -File -Force |
        ForEach-Object { [IO.Path]::GetRelativePath($repo, $_.FullName).Replace('\', '/') }
) | Where-Object { $_ } | Sort-Object -Unique

$archive = [IO.Path]::GetTempFileName()
try {
    $files | & tar -cf $archive -C $repo -T -
    if ($LASTEXITCODE -ne 0) { throw "Échec de l'archive (code $LASTEXITCODE)." }

    $remote = @'
set -euo pipefail
dest="$HOME/nixlab"
tmp="$(mktemp -d)"
backup="$(mktemp -d)"
trap 'rm -rf "$tmp" "$backup"' EXIT
tr -d '\r\n' | base64 -d | tar -xf - -C "$tmp"
find "$tmp/secrets" -type d -exec chmod 700 {} +
find "$tmp/secrets" -type f -exec chmod 600 {} +
chmod 755 "$tmp/scripts/"*.sh "$tmp/tests/"*.sh "$tmp"
if [ -d "$dest/.git" ]; then cp -a "$dest/.git" "$backup/.git"; fi
rm -rf -- "$dest"
mv "$tmp" "$dest"
if [ -d "$backup/.git" ]; then mv "$backup/.git" "$dest/.git"; fi
'@
    $payload = [Convert]::ToBase64String([IO.File]::ReadAllBytes($archive))
    $payload | & ssh -F $config -o BatchMode=yes -o ConnectTimeout=10 $alias $remote
    if ($LASTEXITCODE -ne 0) { throw "Échec du transfert vers '$alias' (code $LASTEXITCODE)." }
} finally {
    Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
}

Write-Host "Repo transféré vers ${alias}:~/nixlab (fichiers suivis + secrets, .git existant conservé)."
