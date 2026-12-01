param(
    [string]$BoardId,
    [string]$LogPath,
    [string]$RepoPath
)

function Log([string]$msg) {
    Add-Content -LiteralPath $LogPath -Value $msg -Encoding UTF8
    Write-Host $msg
}

$psql    = 'C:\Users\T480\scoop\apps\postgresql\current\bin\psql.exe'
$dbUrl   = $env:LOCK_DB_URL
$outFile = Join-Path $RepoPath "tools\press_$BoardId.txt"

# Read board detail from the floor
$detail = $null
try {
    $q   = "SELECT detail FROM guardops.board_item WHERE id = $BoardId"
    $raw = & $psql $dbUrl -t -A -c $q 2>&1
    if ($LASTEXITCODE -eq 0) {
        $detail = ($raw -join "`n").Trim()
    }
} catch {
    Log("press_it board ${BoardId}: psql fault reading detail: $_")
}

if (-not $detail) {
    Log("press_it board ${BoardId}: could not read board detail - no calls to run, carrying on")
    exit 0
}

# Find PRESS IT ... END PRESS block
$lines     = $detail -split "`n"
$inBlock   = $false
$callLines = @()
foreach ($line in $lines) {
    $t = $line.Trim()
    if ($t -eq 'PRESS IT')  { $inBlock = $true;  continue }
    if ($t -eq 'END PRESS') { $inBlock = $false; continue }
    if ($inBlock -and $t -ne '') { $callLines += $t }
}

if ($callLines.Count -eq 0) {
    Log("press_it board ${BoardId}: no calls named, carrying on")
    exit 0
}

# Run each call
$resultLines = @("PRESS RESULT board $BoardId", "")

foreach ($rawLine in $callLines) {
    # Substitute $VAR from environment - never from board text
    $cl = [regex]::Replace($rawLine, '\$(\w+)', {
        param($m)
        $v = [System.Environment]::GetEnvironmentVariable($m.Groups[1].Value)
        if ($null -ne $v -and $v -ne '') { $v } else { $m.Value }
    })

    if ($cl -match '^SQL\s+(\S+)\s*\|\s*(.+?)\s*\|\s*expect:\s*(.+)$') {
        $ref    = $Matches[1].Trim()
        $stmt   = $Matches[2].Trim()
        $expect = $Matches[3].Trim()

        $answer     = ''
        $callFailed = $false
        try {
            $out    = & $psql $dbUrl -t -A -q -c "SET lock_timeout='15s'; SET statement_timeout='15s';" -c $stmt 2>&1
            $joined = ($out -join ' ').Trim()
            if ($LASTEXITCODE -ne 0) {
                if ($joined -match 'timeout') {
                    $answer = 'TIMED OUT'
                } else {
                    $answer     = "ERROR: $joined"
                    $callFailed = $true
                }
            } else {
                $answer = $joined
            }
        } catch {
            $answer     = "ERROR: $_"
            $callFailed = $true
        }

        $esc     = [System.Management.Automation.WildcardPattern]::Escape($expect)
        $verdict = if ($callFailed) { 'NO MATCH' } elseif ($answer -like "*$esc*") { 'MATCH' } else { 'NO MATCH' }
        $resultLines += "SQL $ref | $stmt | expect: $expect"
        $resultLines += "ANSWER: $answer"
        $resultLines += $verdict
        $resultLines += ''
        Log("press_it board $BoardId SQL $ref | $verdict | expect: [$expect] got: [$answer]")

    } elseif ($cl -match '^HTTP\s+(\S+)\s+(\S+)\s*\|\s*expect:\s*(.+)$') {
        $method = $Matches[1].Trim()
        $url    = $Matches[2].Trim()
        $expect = $Matches[3].Trim()

        $answer     = ''
        $callFailed = $false
        try {
            $resp   = Invoke-WebRequest -Method $method -Uri $url -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
            $answer = "$($resp.StatusCode) $($resp.Content)"
        } catch {
            $answer     = "ERROR: $_"
            $callFailed = $true
        }

        $esc     = [System.Management.Automation.WildcardPattern]::Escape($expect)
        $verdict = if ($callFailed) { 'NO MATCH' } elseif ($answer -like "*$esc*") { 'MATCH' } else { 'NO MATCH' }
        $resultLines += "HTTP $method $url | expect: $expect"
        $resultLines += "ANSWER: $answer"
        $resultLines += $verdict
        $resultLines += ''
        Log("press_it board $BoardId HTTP $method $url | $verdict | expect: [$expect]")

    } else {
        $resultLines += "UNRECOGNISED: $cl"
        $resultLines += ''
        Log("press_it board ${BoardId}: unrecognised line: $cl")
    }
}

# Write to tools/press_<board>.txt
try {
    Set-Content -LiteralPath $outFile -Value ($resultLines -join "`n") -Encoding UTF8 -ErrorAction Stop
    Log("press_it board ${BoardId}: wrote $outFile")
} catch {
    Log("press_it board ${BoardId}: could not write $outFile : $_")
}

# File on the floor against this board via psql (same connection as floor_poll.ps1)
$ftitle  = "PRESS RESULT board $BoardId"
$fdetail = ($resultLines -join "`n").Replace("'", "''")
$ftitleQ = $ftitle.Replace("'", "''")
$sql = @"
SELECT guardops.take_look('$ftitleQ');
SELECT guardops.board_add(
  p_title    := '$ftitleQ',
  p_turn     := 'OPUS',
  p_actor    := 'CODE',
  p_priority := 1,
  p_detail   := '$fdetail',
  p_ref      := $BoardId,
  p_plan_id  := 3590
);
"@
try {
    $out = & $psql $dbUrl -t -A -c $sql 2>&1
    $filed = ($out | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)
    if ($filed) {
        Log("press_it board ${BoardId}: filed on floor as board $filed")
    } else {
        Log("press_it board ${BoardId}: floor filing returned no board id - output: $(($out -join ' ').Trim())")
    }
} catch {
    Log("press_it board ${BoardId}: could not file on floor: $_")
}

exit 0
