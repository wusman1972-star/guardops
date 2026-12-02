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
    try {
        $headers = @{
            apikey             = $env:SBKEY
            Authorization      = "Bearer $env:SBKEY"
            'Accept-Profile'   = 'guardops'
        }
        $url = "$($env:SBURL)/rest/v1/board_item?id=eq.$BoardId&select=proof_only"
        $r = Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 10
        if ($r -and $r.Count -gt 0) { $proofOnly = [bool]$r[0].proof_only }
    } catch {
        Add-Content -LiteralPath $LogPath -Value "PRE-REVIEW COMMIT: proof_only query failed: $_" -Encoding UTF8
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
