param(
    [string]$BoardId,
    [string]$LogPath,
    [string]$RepoPath
)
Set-Location $RepoPath
$codeSource = Join-Path (Split-Path $RepoPath -Parent) 'Code.bat'
$codeDest   = Join-Path $RepoPath 'buildline\Code.bat'
if (Test-Path $codeSource) {
    Copy-Item -LiteralPath $codeSource -Destination $codeDest -Force
} else {
    Add-Content -LiteralPath $LogPath -Value "PRE-REVIEW COMMIT: Code.bat not found at $codeSource, skipping mirror" -Encoding UTF8
}
git add -A 2>&1 | ForEach-Object { Add-Content -LiteralPath $LogPath -Value $_ -Encoding UTF8 }
$staged = (git diff --cached --name-only)
if ($staged) {
    $msg = 'board ' + $BoardId + ' job commit'
    $out = git commit -m $msg 2>&1
    $out | ForEach-Object { Add-Content -LiteralPath $LogPath -Value $_ -Encoding UTF8; Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { exit 1 }
    $summary = 'PRE-REVIEW COMMIT OK: ' + ($staged -join ', ')
    Add-Content -LiteralPath $LogPath -Value $summary -Encoding UTF8
    Write-Host $summary
} else {
    $flagPath = Join-Path $RepoPath 'tools\proof_only_job.flag'
    $proofOnly = $false
    $dbUrl = $env:LOCK_DB_URL
    if ($dbUrl) {
        $q = "SELECT proof_only FROM guardops.board_item WHERE id = $BoardId"
        try {
            $raw = & 'C:\Users\T480\scoop\apps\postgresql\current\bin\psql.exe' $dbUrl -t -A -c $q 2>&1
            if ($LASTEXITCODE -eq 0) {
                $proofOnly = ($raw | Where-Object { $_ -match '^t$' }).Count -gt 0
            }
        } catch {}
    }
    if ($proofOnly) {
        Set-Content -LiteralPath $flagPath -Value '1' -Encoding ASCII
        $msg = 'PRE-REVIEW COMMIT: proof-only board ' + $BoardId + ' - nothing staged, carrying on'
        Add-Content -LiteralPath $LogPath -Value $msg -Encoding UTF8
        Write-Host $msg
        exit 0
    } else {
        if (Test-Path $flagPath) { Remove-Item -LiteralPath $flagPath -Force }
        Add-Content -LiteralPath $LogPath -Value 'PRE-REVIEW COMMIT: job staged no file - nothing to commit, carrying on' -Encoding UTF8
        Write-Host 'PRE-REVIEW COMMIT: job staged no file - nothing to commit, carrying on'
        exit 2
    }
}
