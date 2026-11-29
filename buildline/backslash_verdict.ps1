param(
    [string]$RepoPath,
    [string]$BoardId,
    [string]$LogPath
)

function Stamp { param($msg)
    if ($LogPath) { Add-Content -LiteralPath $LogPath -Value $msg -Encoding UTF8 }
}

$ts = { (Get-Date).ToString('MM/dd/yyyy HH:mm:ss') }

try {
    Set-Location -LiteralPath $RepoPath
    $top = (& git rev-parse --show-toplevel 2>&1 | Out-String).Trim()
    $topN  = ($top -replace '/','\').TrimEnd('\')
    $wantN = ($RepoPath -replace '/','\').TrimEnd('\')
    if ($LASTEXITCODE -ne 0 -or $top -eq '' -or $topN -ne $wantN) {
        Stamp ('===== BACKSLASH VERDICT board ' + $BoardId + ' ' + (& $ts) + ' - wrong or missing git repository - wanted ' + $RepoPath + ' got ' + $top + ' =====')
        Write-Output 'HELD'
        exit 0
    }

    $raw = & git diff --name-only --diff-filter=d origin/master HEAD -- migrations/ 2>&1
    if ($LASTEXITCODE -ne 0) {
        Stamp ('===== BACKSLASH VERDICT board ' + $BoardId + ' ' + (& $ts) + ' - git diff failed: ' + ($raw -join ' ') + ' =====')
        Write-Output 'HELD'
        exit 0
    }

    $files = @($raw | Where-Object { $_.Trim() -ne '' })

    if ($files.Count -eq 0) {
        Stamp ('===== BACKSLASH VERDICT board ' + $BoardId + ' ' + (& $ts) + ' - no files in diff - CLEAN =====')
        Write-Output 'CLEAN'
        exit 0
    }

    $heldFiles = @()

    foreach ($f in $files) {
        $rel = $f.Trim()
        $content = & git show "HEAD:$rel" 2>&1
        if ($LASTEXITCODE -ne 0) {
            Stamp ('===== BACKSLASH VERDICT board ' + $BoardId + ' ' + (& $ts) + ' - git show failed for ' + $rel + ': ' + ($content -join ' ') + ' =====')
            Write-Output 'HELD'
            exit 0
        }
        $text = $content -join "`n"
        $hits = ([regex]::Matches($text, '\\\\')).Count
        Stamp ('===== BACKSLASH VERDICT board ' + $BoardId + ' ' + (& $ts) + ' - ' + $rel + ' doubled-backslash count: ' + $hits + ' =====')
        if ($hits -gt 0) {
            $heldFiles += $rel + ' (' + $hits + ')'
        }
    }

    if ($heldFiles.Count -eq 0) {
        Write-Output 'CLEAN'
    } else {
        Stamp ('===== BACKSLASH VERDICT board ' + $BoardId + ' ' + (& $ts) + ' - HELD - ' + ($heldFiles -join ', ') + ' =====')
        Write-Output 'HELD'
    }

} catch {
    if ($LogPath) {
        Add-Content -LiteralPath $LogPath -Value ('===== BACKSLASH VERDICT FAULT board ' + $BoardId + ' ' + (Get-Date).ToString('MM/dd/yyyy HH:mm:ss') + ' - ' + $_ + ' =====') -Encoding UTF8
    }
    Write-Output 'HELD'
}
