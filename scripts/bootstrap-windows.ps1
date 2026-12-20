[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$repoDir = Split-Path -Parent $PSScriptRoot
$confPath = Join-Path $repoDir '.ssh\connections.conf'

function Show-Result([string]$Message, [bool]$Success) {
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $icon = if ($Success) { [System.Windows.Forms.MessageBoxIcon]::Information } else { [System.Windows.Forms.MessageBoxIcon]::Error }
        $title = if ($Success) { 'NixLab — configuration terminée' } else { 'NixLab — échec de configuration' }
        [void][System.Windows.Forms.MessageBox]::Show($Message, $title, [System.Windows.Forms.MessageBoxButtons]::OK, $icon)
    } catch {
        if ($Success) { Write-Host $Message -ForegroundColor Green } else { Write-Host $Message -ForegroundColor Red }
    }
}

function Read-Config([string]$Path) {
    $settings = @{}
    foreach ($rawLine in Get-Content -LiteralPath $Path) {
        $line = $rawLine.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        if ($line -notmatch '^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') { continue }
        $name, $value = $Matches[1], $Matches[2].Trim()
        if ($value.Length -ge 2 -and (($value.StartsWith('"') -and $value.EndsWith('"')) -or ($value.StartsWith("'") -and $value.EndsWith("'")))) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $settings[$name] = $value
    }

    foreach ($pass in 1..3) {
        foreach ($name in @($settings.Keys)) {
            $value = [string]$settings[$name]
            $value = [regex]::Replace($value, '\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)', {
                param($match)
                $variable = if ($match.Groups[1].Success) { $match.Groups[1].Value } else { $match.Groups[2].Value }
                if ($variable -eq 'HOME') { return $HOME }
                if ($variable -eq 'REPO_DIR') { return $repoDir }
                if ($variable -eq 'USERPROFILE') { return $env:USERPROFILE }
                if ($settings.ContainsKey($variable)) { return [string]$settings[$variable] }
                return $match.Value
            })
            $settings[$name] = $value
        }
    }
    return $settings
}

function Invoke-Ssh([string[]]$Arguments) {
    & ssh @Arguments
    if ($LASTEXITCODE -ne 0) { throw "ssh a échoué (code $LASTEXITCODE)." }
}

try {
    if (-not (Test-Path -LiteralPath $confPath -PathType Leaf)) {
        throw "Configuration absente : $confPath`nCopiez .ssh/connections.conf.example en .ssh/connections.conf et renseignez l'hôte."
    }
    $cfg = Read-Config $confPath
    foreach ($required in 'NIXLAB_SSH_HOST', 'NIXLAB_REMOTE_REPO_DIR', 'NIXLAB_GIT_REMOTE_URL') {
        if ([string]::IsNullOrWhiteSpace([string]$cfg[$required]) -or $cfg[$required] -match 'REMPLACER-PAR') {
            throw "Valeur manquante ou à remplacer dans connections.conf : $required"
        }
    }

    Get-Command ssh -ErrorAction Stop | Out-Null
    $sshKeygen = Get-Command ssh-keygen -ErrorAction Stop
    $sshHost = [string]$cfg.NIXLAB_SSH_HOST
    $sshUser = if ($cfg.NIXLAB_SSH_USER) { [string]$cfg.NIXLAB_SSH_USER } else { 'admin' }
    $sshPort = if ($cfg.NIXLAB_SSH_PORT) { [string]$cfg.NIXLAB_SSH_PORT } else { '22' }
    $remoteRepo = [string]$cfg.NIXLAB_REMOTE_REPO_DIR
    $remoteUrl = [string]$cfg.NIXLAB_GIT_REMOTE_URL
    $identity = if ($cfg.NIXLAB_SSH_IDENTITY_FILE) { [string]$cfg.NIXLAB_SSH_IDENTITY_FILE } else { Join-Path $HOME '.ssh\nixlab_ed25519' }
    $publicKey = if ($cfg.NIXLAB_SSH_PUBLIC_KEY_FILE) { [string]$cfg.NIXLAB_SSH_PUBLIC_KEY_FILE } else { "$identity.pub" }

    $target = "${sshUser}@${sshHost}"
    $sshBase = @('-p', $sshPort, '-o', 'ConnectTimeout=10', '-o', 'StrictHostKeyChecking=ask')
    $remoteRepoQ = "'" + $remoteRepo.Replace("'", "'\''") + "'"
    $remoteUrlQ = "'" + $remoteUrl.Replace("'", "'\''") + "'"

    $sshDir = Split-Path -Parent $identity
    if (-not (Test-Path -LiteralPath $identity -PathType Leaf) -and (Test-Path -LiteralPath $identity)) {
        throw "Le chemin de la clé existe mais n'est pas un fichier : $identity"
    }
    if (-not (Test-Path -LiteralPath $sshDir)) { New-Item -ItemType Directory -Path $sshDir -Force | Out-Null }
    if (-not (Test-Path -LiteralPath $identity -PathType Leaf)) {
        & $sshKeygen.Source -t ed25519 -a 64 -f $identity -N "" -C "nixlab-$env:USERNAME@$env:COMPUTERNAME"
        if ($LASTEXITCODE -ne 0) { throw "ssh-keygen a échoué (code $LASTEXITCODE)." }
    }
    if (-not (Test-Path -LiteralPath $identity -PathType Leaf) -or -not (Test-Path -LiteralPath $publicKey -PathType Leaf)) {
        throw "La paire de clés est incomplète. Clé privée : $identity ; clé publique attendue : $publicKey"
    }
    $keyLine = (Get-Content -LiteralPath $publicKey -Raw).Trim()
    if (-not $keyLine.StartsWith('ssh-ed25519 ')) { throw 'Le fichier de clé publique ne contient pas une clé Ed25519 valide.' }
    $keyLineQ = "'" + $keyLine.Replace("'", "'\''") + "'"

    # Une seule session interactive pour valider l'hôte et saisir le mot de passe.
    # Le dépôt et la clé publique sont provisionnés dans cette même session.
    # Chemin du clone : le résultat de dirname est entre guillemets pour supporter
    # les espaces. Ajout de la clé : si authorized_keys existe sans saut de ligne
    # final, en insérer un avant la clé (sinon concaténation avec la dernière
    # ligne), sans changer le test de doublon grep -Fxq ni les permissions 700/600.
    $remoteSetup = "set -eu; export PATH='/run/current-system/sw/bin':`$PATH; nixlab_git() { if command -v git >/dev/null 2>&1; then command git `"`$@`"; elif command -v nix >/dev/null 2>&1; then nix --extra-experimental-features 'nix-command flakes' shell nixpkgs#git -c git `"`$@`"; else echo 'Git et Nix sont introuvables sur NixLab.' >&2; return 127; fi; }; if [ ! -d $remoteRepoQ/.git ]; then if [ -e $remoteRepoQ ]; then echo 'Le chemin distant existe mais ne contient pas un clone Git' >&2; exit 20; fi; mkdir -p `"`$(dirname $remoteRepoQ)`"; nixlab_git clone $remoteUrlQ $remoteRepoQ; fi; actual=`$(nixlab_git -C $remoteRepoQ remote get-url origin); if [ `"`$actual`" != $remoteUrlQ ]; then echo 'URL origin différente de NIXLAB_GIT_REMOTE_URL' >&2; exit 21; fi; umask 077; mkdir -p ~/.ssh; touch ~/.ssh/authorized_keys; chmod 700 ~/.ssh; if ! grep -Fxq $keyLineQ ~/.ssh/authorized_keys; then if [ -s ~/.ssh/authorized_keys ] && [ -n `"`$(tail -c 1 ~/.ssh/authorized_keys)`" ]; then printf '\n' >> ~/.ssh/authorized_keys; fi; printf '%s\n' $keyLineQ >> ~/.ssh/authorized_keys; fi; chmod 600 ~/.ssh/authorized_keys; printf 'Clone prêt et clé publique autorisée : %s\n' `$actual"
    Invoke-Ssh @($sshBase + @($target, $remoteSetup))

    # Vérification stricte non-interactive : aucune demande de mot de passe ou de confirmation d'hôte.
    $keySshBase = @('-i', $identity, '-p', $sshPort, '-o', 'BatchMode=yes', '-o', 'PasswordAuthentication=no', '-o', 'KbdInteractiveAuthentication=no', '-o', 'PreferredAuthentications=publickey', '-o', 'StrictHostKeyChecking=yes', '-o', 'ConnectTimeout=10')
    $verify = @($keySshBase + @($target, "export PATH='/run/current-system/sw/bin':`$PATH; printf 'NIXLAB_KEY_AUTH_OK '; hostname; whoami; if command -v git >/dev/null 2>&1; then git -C $remoteRepoQ rev-parse --show-toplevel; else nix --extra-experimental-features 'nix-command flakes' shell nixpkgs#git -c git -C $remoteRepoQ rev-parse --show-toplevel; fi"))
    Invoke-Ssh $verify

    # Installe/actualise un alias SSH standard pour les connexions futures.
    # ~/.ssh/config peut contenir des commentaires non ASCII : le lire et
    # l'écrire en UTF-8 sans BOM (jamais en ASCII), après sauvegarde du fichier
    # existant. La regex retire le bloc « Host nixlab » existant, y compris
    # « Host nixlab autre-alias ».
    $sshConfig = Join-Path $HOME '.ssh\config'
    $configText = if (Test-Path -LiteralPath $sshConfig) { Get-Content -LiteralPath $sshConfig -Raw } else { '' }
    $configText = [regex]::Replace($configText, '(?ms)^Host[ \t]+nixlab(?:[ \t][^\r\n]*)?(?:\r?\n|\z).*?(?=^Host[ \t]|^Match[ \t]|\z)', '')
    $entry = "`nHost nixlab`n  HostName $sshHost`n  User $sshUser`n  Port $sshPort`n  IdentityFile `"$($identity.Replace('\', '/'))`"`n  IdentitiesOnly yes`n  BatchMode yes`n  PasswordAuthentication no`n  StrictHostKeyChecking yes`n"
    if (Test-Path -LiteralPath $sshConfig -PathType Leaf) {
        $sshConfigBackup = "$sshConfig.bak-nixlab-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        Copy-Item -LiteralPath $sshConfig -Destination $sshConfigBackup -Force
        Write-Host "Sauvegarde de ~/.ssh/config : $sshConfigBackup"
    }
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    [System.IO.File]::WriteAllText($sshConfig, $configText.TrimEnd() + $entry, $utf8NoBom)
    $aliasCheck = @('-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10', 'nixlab', "printf 'NIXLAB_ALIAS_OK\n'")
    Invoke-Ssh $aliasCheck

    $markerPath = Join-Path $repoDir '.ssh\bootstrap-success'
    $markerContent = "Bootstrap Windows réussi.`nConnexion SSH par clé et alias « nixlab » vérifiés.`nVérifié le : $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK')`n"
    [System.IO.File]::WriteAllText($markerPath, $markerContent, [System.Text.UTF8Encoding]::new($false))

    $success = "Configuration terminée.`n`nConnexion vérifiée par clé SSH, sans mot de passe.`nClone distant : $remoteRepo`nConnexion future : ssh nixlab`n`nLa clé privée est conservée localement : $identity"
    Write-Host $success -ForegroundColor Green
    Show-Result $success $true
    exit 0
} catch {
    $message = "Configuration interrompue : $($_.Exception.Message)`n`nAucun déploiement NixOS/Incus n'a été exécuté."
    Write-Host $message -ForegroundColor Red
    Show-Result $message $false
    exit 1
}
