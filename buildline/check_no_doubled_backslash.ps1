param(
    [string]$BoardId,
    [string]$LogPath,
    [string]$RepoPath,
    [string[]]$TestFiles
)

$ts = { (Get-Date).ToString('MM/dd/yyyy HH:mm:ss') }

function Stamp { param($msg)
    Add-Content -LiteralPath $LogPath -Value $msg -Encoding UTF8
}

try {
    Set-Location $RepoPath

    $holdFile = Join-Path $RepoPath 'tools\held_backslash.txt'

    if ($TestFiles -and $TestFiles.Count -gt 0) {
        $files = $TestFiles
    } else {
        $raw = & git diff --name-only origin/master HEAD -- migrations/ 2>&1
        if ($LASTEXITCODE -ne 0) {
            $reason = 'board-' + $BoardId + ' held: git diff failed: ' + ($raw -join ' ')
            $reason | Set-Content -LiteralPath $holdFile -Encoding UTF8
            Stamp ('===== BACKSLASH CHECK ERROR board ' + $BoardId + ' ' + (& $ts) + ' - git diff failed: ' + ($raw -join ' ') + ' =====')
            exit 0
        }
        $files = @($raw | Where-Object { $_.Trim() -ne '' })
    }

    $scanFailed   = $false
    $scanComplete = $false
    $heldFiles    = @()

    foreach ($f in $files) {
        $rel  = $f.Trim()
        $full = if ([System.IO.Path]::IsPathRooted($rel)) { $rel } else { Join-Path $RepoPath $rel }
        if (-not (Test-Path -LiteralPath $full)) {
            $reason = 'board-' + $BoardId + ' held: file not found: ' + $rel
            $reason | Set-Content -LiteralPath $holdFile -Encoding UTF8
            Stamp ('===== BACKSLASH CHECK SKIPPED board ' + $BoardId + ' ' + (& $ts) + ' - file not found: ' + $rel + ' =====')
            $scanFailed = $true
            continue
        }

        try {
            $content = [System.IO.File]::ReadAllText($full)
            $hits = ([regex]::Matches($content, '\\\\')).Count

            if ($hits -eq 0) {
                Stamp ('===== BACKSLASH CHECK CLEAN board ' + $BoardId + ' ' + (& $ts) + ' - ' + $rel + ' zero doubled backslashes =====')
            } else {
                $marker = '========== BACKSLASH HOLD board ' + $BoardId + ' ' + (& $ts) + ' - ' + $rel + ' has ' + $hits + ' doubled backslash(es) =========='
                Stamp $marker
                Write-Host $marker
                $heldFiles += $rel + ' (' + $hits + ')'
            }
        } catch {
            $reason = 'board-' + $BoardId + ' held: cannot read ' + $rel + ': ' + $_
            $reason | Set-Content -LiteralPath $holdFile -Encoding UTF8
            Stamp ('===== BACKSLASH CHECK ERROR board ' + $BoardId + ' ' + (& $ts) + ' - cannot read ' + $rel + ': ' + $_ + ' =====')
            $scanFailed = $true
        }
    }

    $scanComplete = $true

    if ($scanComplete -and -not $scanFailed -and $heldFiles.Count -eq 0) {
        if (Test-Path -LiteralPath $holdFile) {
            Remove-Item -LiteralPath $holdFile -Force
            Stamp ('===== BACKSLASH HOLD CLEARED board ' + $BoardId + ' ' + (& $ts) + ' - held_backslash.txt deleted, zero doubled backslashes found =====')
            Write-Host ('HOLD CLEARED - held_backslash.txt deleted')
        }
        exit 0
    }

    if ($heldFiles.Count -gt 0) {
        "board-$BoardId hold: $($heldFiles -join ', ')" | Set-Content -LiteralPath $holdFile -Encoding UTF8
        Stamp ('===== BACKSLASH HOLD SET board ' + $BoardId + ' ' + (& $ts) + ' - merge held - ' + ($heldFiles -join ', ') + ' =====')

        # File a hole via guardops.hole_log using psql
        $title  = 'DOUBLED BACKSLASH board ' + $BoardId + ' - ' + $heldFiles.Count + ' file(s) held'
        $what   = 'Board ' + $BoardId + ' held by doubled-backslash check. Files: ' + ($heldFiles -join ', ') + '. Root: migration written from a tool-result body, backslashes doubled on write. Fix by correcting each file and open a new board.'
        $safeT  = $title -replace "'", "''"
        $safeW  = $what  -replace "'", "''"
        $srcRef = 'bs_check_board_' + $BoardId
        $sql    = "SELECT guardops.hole_log('$safeT','$safeW','OPEN',null,$BoardId,'B',null,'$srcRef',null);"

        try {
            $raw      = & 'C:\Users\T480\scoop\apps\postgresql\current\bin\psql.exe' $env:LOCK_DB_URL -t -A -c $sql 2>&1
            $psqlExit = $LASTEXITCODE
            $holeId   = ($raw -join '').Trim()
            if ($psqlExit -ne 0 -or $holeId -eq '' -or $holeId -match '^ERROR') {
                Stamp ('===== BACKSLASH HOLE FAILED board ' + $BoardId + ' ' + (& $ts) + ' - psql exit ' + $psqlExit + ': ' + $holeId + ' =====')
                Write-Host ('Doubled-backslash hold set - hole filing failed: ' + $holeId)
            } else {
                Stamp ('===== BACKSLASH HOLE FILED board ' + $BoardId + ' ' + (& $ts) + ' - hole ' + $holeId + ' =====')
                Write-Host ('Doubled-backslash hold set - hole ' + $holeId + ' filed')
            }
        } catch {
            Stamp ('===== BACKSLASH HOLE FAILED board ' + $BoardId + ' ' + (& $ts) + ' - ' + $_ + ' =====')
            Write-Host ('Doubled-backslash hold set - hole filing failed: ' + $_)
        }
    } else {
        # scanFailed with zero doubled backslashes - marker already overwritten per-file above
        Stamp ('===== BACKSLASH HOLD KEPT board ' + $BoardId + ' ' + (& $ts) + ' - hold kept, scan incomplete =====')
    }

} catch {
    if ($LogPath) {
        Add-Content -LiteralPath $LogPath -Value ('===== BACKSLASH CHECK FAULT board ' + $BoardId + ' ' + (Get-Date).ToString('MM/dd/yyyy HH:mm:ss') + ' - ' + $_ + ' =====') -Encoding UTF8
    }
}
