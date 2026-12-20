[CmdletBinding()]
param(
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$repoDir = Split-Path -Parent $PSScriptRoot
$connectionsPath = Join-Path $repoDir '.ssh\connections.conf'
$caddyEnvPath = Join-Path $repoDir 'secrets\caddy.env'
$backupConfPath = Join-Path $repoDir 'secrets\backup.conf'
$tailscaleKeyPath = Join-Path $repoDir 'secrets\tailscale.authkey'
$telegramEnvPath = Join-Path $repoDir 'secrets\telegram.env'
$opencodeKeyPath = Join-Path $repoDir 'secrets\opencode-go.key'
$bootstrapPath = Join-Path $PSScriptRoot 'bootstrap-windows.ps1'

function Read-ConnectionConfig([string]$Path) {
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
            $settings[$name] = [regex]::Replace([string]$settings[$name], '\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)', {
                param($match)
                $variable = if ($match.Groups[1].Success) { $match.Groups[1].Value } else { $match.Groups[2].Value }
                if ($variable -eq 'HOME') { return $HOME }
                if ($variable -eq 'REPO_DIR') { return $repoDir }
                if ($variable -eq 'USERPROFILE') { return $env:USERPROFILE }
                if ($settings.ContainsKey($variable)) { return [string]$settings[$variable] }
                return $match.Value
            })
        }
    }

    return $settings
}

function Quote-Shell([string]$Value) {
    $replacement = "'" + [char]34 + "'" + [char]34 + "'"
    return "'" + $Value.Replace("'", $replacement) + "'"
}

function Invoke-Native([string]$Executable, [string[]]$Arguments, [string]$Failure) {
    & $Executable @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Failure (code $LASTEXITCODE)." }
}

$plan = @'
Cette opération va :
  1. configurer et vérifier l'accès SSH Windows ;
  2. transférer la clé publique opérateur, le secret Caddy, telegram.env et opencode-go.key (requis) ainsi que, s'ils existent, backup.conf et tailscale.authkey vers des emplacements privés hors du clone ;
  3. vérifier et mettre à jour le clone distant sans écraser ses changements ;
  4. exécuter bootstrap-host.sh puis deploy.sh all.
Le dépôt local doit être propre, publié et synchronisé. Aucun secret ne sera affiché.
'@

try {
    # WhatIf : afficher le plan sans exiger les secrets ni exécuter de commande
    # distante (aucune validation de fichier n'est faite dans ce mode).
    if ($WhatIf) {
        Write-Host "Plan (aucune commande SSH ne sera exécutée) :`n$plan"
        return
    }
    if ($PSVersionTable.PSVersion.Major -lt 7) { throw 'PowerShell 7 ou une version ultérieure est requis.' }
    if (-not (Test-Path -LiteralPath $connectionsPath -PathType Leaf)) {
        throw "Configuration absente : $connectionsPath. Copiez .ssh/connections.conf.example puis renseignez-la."
    }
    if (-not (Test-Path -LiteralPath $caddyEnvPath -PathType Leaf) -or (Get-Item -LiteralPath $caddyEnvPath).Length -eq 0) {
        throw "Le secret Caddy local est absent ou vide : $caddyEnvPath. Le déploiement complet nécessite le vrai token DNS-01."
    }
    $caddyEnv = Get-Content -LiteralPath $caddyEnvPath -Raw
    if ($caddyEnv -notmatch '(?m)^INFOMANIAK_API_TOKEN=\S+' -or $caddyEnv -match '(?i)remplacer-par') {
        throw "Le fichier $caddyEnvPath ne contient pas de token Infomaniak valide. Aucun secret n’a été affiché."
    }

    # Sauvegarde hors site : fichier unique optionnel (blocs INI [nom] : remote
    # rclone + path = sous-chemin + day = rétention facultative, 1 par défaut).
    # pass reste en clair ici et sera obscurci par rclone lors de deploy.sh host.
    $backupFiles = @()
    if (Test-Path -LiteralPath $backupConfPath -PathType Leaf) {
        if ((Get-Item -LiteralPath $backupConfPath).Length -eq 0) {
            throw "secrets\backup.conf est vide. Aucun secret n’a été affiché."
        }
        $backupConfRaw = Get-Content -LiteralPath $backupConfPath -Raw
        if ($backupConfRaw -match '(?m)^(?!\s*#).*remplacer-par') {
            throw "secrets\backup.conf contient encore une valeur d'exemple (remplacer-par…) hors commentaire. Aucun secret n’a été affiché."
        }
        $blocks = [ordered]@{}
        $current = $null
        foreach ($rawLine in Get-Content -LiteralPath $backupConfPath) {
            $line = $rawLine.Trim()
            if (-not $line -or $line.StartsWith('#')) { continue }
            if ($line -match '^\[([^\]]+)\]$') {
                $name = $Matches[1]
                if ($name -notmatch '^[a-z0-9][a-z0-9_-]*$') {
                    throw "secrets\backup.conf : nom de bloc invalide « $name » (minuscules, chiffres, - ou _)."
                }
                $stateName = $name.Replace('-', '_')
                if ($blocks.Contains($stateName)) {
                    throw "secrets\backup.conf : bloc en double ou collision de clé d'état : « $name »."
                }
                $current = @{ Name = $name; Path = $null; Day = '1'; Type = $null }
                $blocks[$stateName] = $current
                continue
            }
            if ($null -eq $current) {
                throw "secrets\backup.conf : clé hors bloc [nom] : $line"
            }
            if ($line -notmatch '^([A-Za-z0-9_.-]+)\s*=\s*(.*)$') {
                throw "secrets\backup.conf : ligne invalide dans le bloc [$($current.Name)] : $line"
            }
            $key = $Matches[1]; $value = $Matches[2].Trim()
            switch ($key) {
                'path' { $current.Path = $value }
                'day' { $current.Day = $value }
                'type' { $current.Type = $value }
            }
        }
        if ($blocks.Count -eq 0) {
            throw "secrets\backup.conf ne déclare aucune cible active (au moins un bloc [nom] non commenté avec path et type ; day facultatif, 1 par défaut)."
        }
        foreach ($block in $blocks.Values) {
            if (-not $block.Path) { throw "secrets\backup.conf : bloc [$($block.Name)] sans clé path." }
            if ($block.Day -notmatch '^[0-9]+$' -or [int]$block.Day -lt 1) {
                throw "secrets\backup.conf : bloc [$($block.Name)] : day doit être un entier ≥ 1 (reçu : $($block.Day))."
            }
            if (-not $block.Type) { throw "secrets\backup.conf : bloc [$($block.Name)] sans clé type." }
        }
        $backupFiles += @{ Local = $backupConfPath; StageFile = 'backup.conf' }
    }

    # Tailscale (optionnel) : une seule ligne de clé brute, les lignes de
    # commentaire (#) du gabarit sont ignorées. Une clé pré-autorisée (et
    # réutilisable pour pouvoir réenregistrer l'hôte) est recommandée ; le
    # fichier réel est ignoré par Git et jamais affiché.
    $tailscaleKeyPresent = $false
    if (Test-Path -LiteralPath $tailscaleKeyPath -PathType Leaf) {
        if ((Get-Item -LiteralPath $tailscaleKeyPath).Length -eq 0) {
            throw "secrets\tailscale.authkey est vide. Aucun secret n’a été affiché."
        }
        $tailscaleKeyLines = @(Get-Content -LiteralPath $tailscaleKeyPath |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -and -not $_.StartsWith('#') })
        if ($tailscaleKeyLines.Count -ne 1) {
            throw "secrets\tailscale.authkey doit contenir une seule ligne de clé (les lignes commençant par # sont ignorées). Aucun secret n’a été affiché."
        }
        $tailscaleKey = $tailscaleKeyLines[0]
        if ($tailscaleKey -cnotmatch '^tskey-auth-[A-Za-z0-9_-]+$' -or $tailscaleKey -match '(?i)remplacer-par') {
            throw "secrets\tailscale.authkey n’est pas une clé d’authentification Tailscale valide (ligne tskey-auth-… attendue, sans placeholder). Aucun secret n’a été affiché."
        }
        $tailscaleKeyPresent = $true
    }

    # Telegram (requis pour l'assistant) : deux lignes NOM=valeur sans
    # placeholder, jeton BotFather et chat_id numérique. Le fichier réel est
    # ignoré par Git et n'est jamais affiché ; deploy.sh revalide sa structure
    # et ses permissions au déploiement.
    if (-not (Test-Path -LiteralPath $telegramEnvPath -PathType Leaf)) {
        throw "Le secret Telegram est absent : $telegramEnvPath (requis pour l'assistant). Copiez secrets\telegram.env.example vers secrets\telegram.env puis renseignez-le."
    }
    if ((Get-Item -LiteralPath $telegramEnvPath).Length -eq 0) {
        throw "secrets\telegram.env est vide. Aucun secret n’a été affiché."
    }
    $telegramRaw = (Get-Content -LiteralPath $telegramEnvPath -Raw) -replace "`r", ''
    $telegramLines = @($telegramRaw -split "`n" | Where-Object { $_ -ne '' -and -not $_.StartsWith('#') })
    $telegramTokenLines = @($telegramLines | Where-Object { $_ -match '^TELEGRAM_BOT_TOKEN=' })
    $telegramChatLines = @($telegramLines | Where-Object { $_ -match '^TELEGRAM_CHAT_ID=' })
    if ($telegramLines.Count -ne 2 -or $telegramTokenLines.Count -ne 1 -or $telegramChatLines.Count -ne 1 -or
        $telegramTokenLines[0] -cnotmatch '^TELEGRAM_BOT_TOKEN=[0-9]+:[A-Za-z0-9_-]+$' -or
        $telegramChatLines[0] -cnotmatch '^TELEGRAM_CHAT_ID=-?[0-9]+$') {
        throw "secrets\telegram.env invalide : attendu exactement TELEGRAM_BOT_TOKEN=<id>:<secret> et TELEGRAM_CHAT_ID=<entier>, sans placeholder. Aucun secret n’a été affiché."
    }

    # OpenCode Go (requis pour l'assistant) : une seule ligne de clé, sans
    # placeholder ni espace. Le fichier réel est ignoré par Git et jamais
    # affiché ; deploy.sh revalide sa structure au déploiement.
    if (-not (Test-Path -LiteralPath $opencodeKeyPath -PathType Leaf)) {
        throw "La clé OpenCode Go est absente : $opencodeKeyPath (requise pour l'assistant). Copiez secrets\opencode-go.key.example vers secrets\opencode-go.key puis renseignez la clé."
    }
    if ((Get-Item -LiteralPath $opencodeKeyPath).Length -eq 0) {
        throw "secrets\opencode-go.key est vide. Aucun secret n’a été affiché."
    }
    $opencodeRaw = (Get-Content -LiteralPath $opencodeKeyPath -Raw) -replace "`r", ''
    $opencodeLines = @($opencodeRaw -split "`n" | Where-Object { $_ -ne '' })
    if ($opencodeLines.Count -ne 1 -or
        $opencodeLines[0] -cnotmatch '^[A-Za-z0-9._-]{16,}$' -or
        $opencodeLines[0] -match '(?i)remplacer-par') {
        throw "secrets\opencode-go.key invalide : attendu une seule ligne de clé (sans placeholder ni espace). Aucun secret n’a été affiché."
    }

    $cfg = Read-ConnectionConfig $connectionsPath
    foreach ($required in 'NIXLAB_SSH_HOST', 'NIXLAB_REMOTE_REPO_DIR', 'NIXLAB_GIT_REMOTE_URL') {
        if ([string]::IsNullOrWhiteSpace([string]$cfg[$required]) -or $cfg[$required] -match 'REMPLACER-PAR') {
            throw "Valeur manquante ou à remplacer dans connections.conf : $required"
        }
    }

    $ssh = (Get-Command ssh -ErrorAction Stop).Source
    $scp = (Get-Command scp -ErrorAction Stop).Source
    $git = (Get-Command git -ErrorAction Stop).Source
    $sshHost = [string]$cfg.NIXLAB_SSH_HOST
    $sshUser = if ($cfg.NIXLAB_SSH_USER) { [string]$cfg.NIXLAB_SSH_USER } else { 'admin' }
    $sshPort = if ($cfg.NIXLAB_SSH_PORT) { [string]$cfg.NIXLAB_SSH_PORT } else { '22' }
    $remoteRepo = [string]$cfg.NIXLAB_REMOTE_REPO_DIR
    $identity = if ($cfg.NIXLAB_SSH_IDENTITY_FILE) { [string]$cfg.NIXLAB_SSH_IDENTITY_FILE } else { Join-Path $HOME '.ssh\nixlab_ed25519' }
    $publicKey = if ($cfg.NIXLAB_SSH_PUBLIC_KEY_FILE) { [string]$cfg.NIXLAB_SSH_PUBLIC_KEY_FILE } else { "$identity.pub" }
    $operatorKeyRemote = if ($cfg.NIXLAB_OPERATOR_PUBLIC_KEY_FILE) { [string]$cfg.NIXLAB_OPERATOR_PUBLIC_KEY_FILE } else { "$remoteRepo/.ssh/operator_authorized_keys.pub" }
    $target = "${sshUser}@${sshHost}"
    $branch = (& $git -C $repoDir branch --show-current).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $branch) { throw 'Impossible de déterminer la branche Git locale.' }
    $status = @(& $git -C $repoDir status --porcelain)
    if ($LASTEXITCODE -ne 0) { throw "Impossible de vérifier l’état Git local." }
    if ($status.Count -gt 0) { throw 'Le dépôt local contient des changements non commités. Committez-les avant le setup.' }
    $upstream = (& $git -C $repoDir rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>$null)
    if ($LASTEXITCODE -ne 0 -or -not $upstream) { throw 'La branche locale doit suivre une branche distante avant le setup.' }
    Invoke-Native $git @('-C', $repoDir, 'fetch', '--quiet', 'origin', $branch) 'Échec de la mise à jour des références Git distantes'
    $countsOutput = @(& $git -C $repoDir rev-list --left-right --count "$branch...$upstream")
    if ($LASTEXITCODE -ne 0) { throw 'Impossible de comparer la branche locale à son upstream.' }
    $counts = ($countsOutput -join ' ').Trim() -split '\s+'
    if ($counts.Count -ne 2 -or [int]$counts[0] -ne 0 -or [int]$counts[1] -ne 0) {
        throw "La branche locale doit être publiée et à jour avec son upstream (écart détecté : $($counts -join ' '))."
    }
    $expectedCommit = (& $git -C $repoDir rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Impossible de lire le commit local.' }
    if (-not (Test-Path -LiteralPath $identity -PathType Leaf) -or -not (Test-Path -LiteralPath $publicKey -PathType Leaf)) {
        throw "Clé SSH dédiée absente : lancez d’abord bootstrap-windows.ps1."
    }

    $confirmation = Read-Host "Pour confirmer la préparation de l’hôte et le déploiement complet, saisissez DEPLOY"
    if ($confirmation -cne 'DEPLOY') {
        Write-Host "Opération annulée ; aucune commande distante n’a été exécutée." -ForegroundColor Yellow
        return
    }

    $pwsh = (Get-Command pwsh -ErrorAction Stop).Source
    Invoke-Native $pwsh @('-NoProfile', '-File', $bootstrapPath) 'Échec du bootstrap Windows SSH'

    $remoteRepoQ = Quote-Shell $remoteRepo
    $operatorKeyQ = Quote-Shell $operatorKeyRemote
    $stageDir = '.nixlab-setup'
    $stageConfig = "$stageDir/connections.conf"
    $stagePublicKey = "$stageDir/operator.pub"
    $stageCaddy = "$stageDir/caddy.env"
    $stageBackupConf = "$stageDir/backup.conf"
    $stageTailscaleKey = "$stageDir/tailscale.authkey"
    $stageTelegramEnv = "$stageDir/telegram.env"
    $stageOpencodeKey = "$stageDir/opencode-go.key"
    $sshBase = @('-i', $identity, '-p', $sshPort, '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10')
    $scpBase = @('-i', $identity, '-P', $sshPort, '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10')

    $remotePreflight = @(
        'set -euo pipefail',
        "repo=$(Quote-Shell $remoteRepo)",
        "expected=$(Quote-Shell $expectedCommit)",
        "branch=$(Quote-Shell $branch)",
        'test -d "$repo/.git" || { echo "Clone Git distant absent." >&2; exit 20; }',
        'actual_branch=$(git -C "$repo" branch --show-current)',
        '[ "$actual_branch" = "$branch" ] || { echo "Branche distante incorrecte." >&2; exit 21; }',
        '[ -z "$(git -C "$repo" status --porcelain)" ] || { echo "Clone distant modifié, arrêt sans écrasement." >&2; exit 22; }',
        'git -C "$repo" pull --ff-only',
        '[ "$(git -C "$repo" rev-parse HEAD)" = "$expected" ] || { echo "Commit distant différent du commit local publié." >&2; exit 23; }'
    ) -join "`n"
    $gitShellPrefix = "nix --extra-experimental-features 'nix-command flakes' shell nixpkgs#git -c bash -c "
    $remoteCommand = $gitShellPrefix + (Quote-Shell $remotePreflight)
    Invoke-Native -Executable $ssh -Arguments (@($sshBase) + @($target, $remoteCommand)) -Failure 'Échec de la vérification et mise à jour du clone distant'

    $createStage = "set -eu; umask 077; mkdir -p ~/$stageDir; chmod 700 ~/$stageDir"
    $stageBackupExtra = if ($backupFiles.Count -gt 0) { " ~/$stageBackupConf" } else { '' }
    $stageTailscaleExtra = if ($tailscaleKeyPresent) { " ~/$stageTailscaleKey" } else { '' }
    $stageTelegramExtra = " ~/$stageTelegramEnv"
    $stageOpencodeExtra = " ~/$stageOpencodeKey"
    $cleanupRemote = "rm -f ~/$stageConfig ~/$stagePublicKey ~/$stageCaddy$stageBackupExtra$stageTailscaleExtra$stageTelegramExtra$stageOpencodeExtra; rmdir ~/$stageDir 2>/dev/null || true"
    Invoke-Native -Executable $ssh -Arguments (@($sshBase) + @($target, $createStage)) -Failure 'Échec de la création du répertoire temporaire distant'
    try {
        Invoke-Native -Executable $scp -Arguments (@($scpBase) + @($connectionsPath, "${target}:$stageConfig")) -Failure 'Échec du transfert de la configuration SSH'
        Invoke-Native -Executable $scp -Arguments (@($scpBase) + @($publicKey, "${target}:$stagePublicKey")) -Failure 'Échec du transfert de la clé publique opérateur'
        Invoke-Native -Executable $scp -Arguments (@($scpBase) + @($caddyEnvPath, "${target}:$stageCaddy")) -Failure 'Échec du transfert du secret Caddy'

        foreach ($file in $backupFiles) {
            Invoke-Native -Executable $scp -Arguments (@($scpBase) + @($file.Local, "${target}:$stageDir/$($file.StageFile)")) -Failure "Échec du transfert de $($file.StageFile)"
        }
        if ($tailscaleKeyPresent) {
            Invoke-Native -Executable $scp -Arguments (@($scpBase) + @($tailscaleKeyPath, "${target}:$stageTailscaleKey")) -Failure 'Échec du transfert de la clé Tailscale'
        }
        Invoke-Native -Executable $scp -Arguments (@($scpBase) + @($telegramEnvPath, "${target}:$stageTelegramEnv")) -Failure 'Échec du transfert de la configuration Telegram'
        Invoke-Native -Executable $scp -Arguments (@($scpBase) + @($opencodeKeyPath, "${target}:$stageOpencodeKey")) -Failure 'Échec du transfert de la clé OpenCode Go'

        $backupInstall = ''
        if ($backupFiles.Count -gt 0) {
            $backupInstall = "; install -m 600 ~/$stageBackupConf ~/.config/nixlab/backup.conf"
        }
        $tailscaleInstall = if ($tailscaleKeyPresent) { "; install -m 600 ~/$stageTailscaleKey ~/.config/nixlab/tailscale.authkey" } else { '' }
        $telegramInstall = "; install -m 600 ~/$stageTelegramEnv ~/.config/nixlab/telegram.env"
        $opencodeInstall = "; install -m 600 ~/$stageOpencodeKey ~/.config/nixlab/opencode-go.key"
        # Normaliser en LF TOUS les fichiers texte dans le répertoire de dépôt
        # privé (0700, umask 077) avant leur installation : connections.conf est
        # sourcé par Bash via lab.env, caddy.env est lu par systemd
        # (EnvironmentFile), la clé publique opérateur et backup.conf sont aussi
        # des fichiers texte. sed agit sur les octets sans modifier les
        # permissions ; les install qui suivent gardent les modes 600/644.
        $normalizeStage = "sed -i 's/\r`$//' ~/$stageConfig ~/$stagePublicKey ~/$stageCaddy$stageBackupExtra$stageTailscaleExtra$stageTelegramExtra$stageOpencodeExtra"
        # Le résultat de dirname est entre guillemets (substitution de commande
        # protégée) pour qu'un chemin contenant des espaces reste un seul argument.
        $prepareRemote = "set -eu; umask 077; $normalizeStage; mkdir -p $remoteRepoQ/.ssh `"`$(dirname $operatorKeyQ)`" ~/.config/nixlab; chmod 700 $remoteRepoQ/.ssh ~/.config/nixlab; install -m 600 ~/$stageConfig $remoteRepoQ/.ssh/connections.conf; install -m 644 ~/$stagePublicKey $operatorKeyQ; install -m 644 ~/$stagePublicKey ~/.config/nixlab/backup-recipient.pub; install -m 600 ~/$stageCaddy ~/.config/nixlab/caddy.env$backupInstall$tailscaleInstall$telegramInstall$opencodeInstall; rm -f ~/$stageConfig ~/$stagePublicKey ~/$stageCaddy$stageBackupExtra$stageTailscaleExtra$stageTelegramExtra$stageOpencodeExtra; rmdir ~/$stageDir"
        Invoke-Native -Executable $ssh -Arguments (@($sshBase) + @($target, $prepareRemote)) -Failure 'Échec de la préparation des fichiers distants'
    } finally {
        & $ssh @($sshBase + @($target, $cleanupRemote)) 2>$null
    }

    $remoteScript = @'
set -euo pipefail
repo=__REMOTE_REPO__
cd "$repo"
printf '\n=== Préparation de l’hôte ===\n'
./scripts/bootstrap-host.sh
printf '\n=== Déploiement complet ===\n'
./scripts/deploy.sh all
'@
    $remoteScript = $remoteScript.Replace('__REMOTE_REPO__', $remoteRepoQ)
    Invoke-Native -Executable $ssh -Arguments (@('-t') + $sshBase + @($target, ($gitShellPrefix + (Quote-Shell $remoteScript)))) -Failure 'Échec du setup ou du déploiement distant'

    $markerPath = Join-Path $repoDir '.ssh\setup-success'
    $markerContent = "Setup et déploiement complets réussis.`nCommit : $expectedCommit`nHôte : $sshHost`nVérifié le : $(Get-Date -Format 'yyyy-MM-ddTHH:mm:ssK')`n"
    [System.IO.File]::WriteAllText($markerPath, $markerContent, [System.Text.UTF8Encoding]::new($false))
    Write-Host 'Setup et déploiement terminés avec succès.' -ForegroundColor Green
} catch {
    Write-Error "Setup interrompu : $($_.Exception.Message)"
    exit 1
}
