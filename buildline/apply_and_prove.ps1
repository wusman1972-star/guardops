param(
    [string]$LogPath,
    [string]$BoardId,
    [string]$RepoPath
)

function Log([string]$msg) {
    Add-Content -LiteralPath $LogPath -Value $msg -Encoding UTF8
    Write-Host $msg
}

$resultPath = Join-Path $RepoPath 'tools\apply_result.txt'

try {
    Set-Location $RepoPath

    # Step 1: list files touched in HEAD commit, keep only migrations/*.sql
    $raw = @(& git show --name-only --pretty=format: HEAD 2>&1 | Where-Object { $_ -ne '' })
    if ($LASTEXITCODE -ne 0) {
        Set-Content -LiteralPath $resultPath -Value 'UNREADABLE' -Encoding UTF8
        Log("apply_and_prove: git show failed (exit $LASTEXITCODE) - UNREADABLE")
        exit 0
    }
    $migrations = @($raw | Where-Object { $_ -match '^migrations/.*\.sql$' -and $_ -notmatch '_rollback\.sql$' })

    if ($migrations.Count -eq 0) {
        Set-Content -LiteralPath $resultPath -Value 'NOMIGRATION' -Encoding UTF8
        Log('apply_and_prove: no migration files in HEAD - NOMIGRATION')
        exit 0
    }

    $fullPaths = ($migrations | ForEach-Object { Join-Path $RepoPath $_ }) -join ' '
    $names     = ($migrations | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) }) -join ' '
    Log("apply_and_prove: $($migrations.Count) migration(s): $($migrations -join ', ')")

    # Step 2: APPLY - one worker, fixed words, no board number
    Log('apply_and_prove: apply worker start')
    & claude -p "Apply these migration files to Supabase project mfysxqhediepzohzhufp with the apply_migration tool, in filename order, only if not already applied. Then stop. Files: $fullPaths" 2>&1 |
        ForEach-Object { Log("apply: $_") }

    # Step 3: PROVE - separate worker, requires BOTH ledger AND installed function bodies
    Log('apply_and_prove: prove worker start')
    $sqlNames       = ($migrations | ForEach-Object { "'" + [System.IO.Path]::GetFileNameWithoutExtension($_) + "'" }) -join ','
    $migrationFiles = ($migrations | ForEach-Object { Join-Path $RepoPath $_ }) -join "`n"
    $provePrompt    = @"
You are the LIVE prover for Supabase project mfysxqhediepzohzhufp.
Perform both checks. Reply with ONE word only: LIVE, MISSING, or UNREADABLE.

LEDGER CHECK: Run SQL on project mfysxqhediepzohzhufp:
  SELECT name FROM supabase_migrations.schema_migrations WHERE name IN ($sqlNames);
  Every name must appear in the result. If any name is absent: the answer is MISSING.

BODY CHECK: For each file path below, read the file and find every CREATE OR REPLACE FUNCTION statement. For each function found:
  1. Extract the schema and function name from the declaration line.
  2. Run SQL on mfysxqhediepzohzhufp:
       SELECT prosrc FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
       WHERE n.nspname = '<schema>' AND p.proname = '<funcname>';
  3. Compare prosrc to the body in the file (the text between AS `$function`$ and the closing `$function`$).
     Ignore leading/trailing whitespace per line. If the bodies differ: the answer is MISSING.
  If a file has no CREATE OR REPLACE FUNCTION: skip the body check for that file.

If both checks pass for every file: reply LIVE.
If any check fails: reply MISSING.
If you cannot read a file or run SQL: reply UNREADABLE.
Reply ONE word only.

Files:
$migrationFiles
"@
    $proveLines = @(& claude -p $provePrompt 2>$null)
    $word = ($proveLines -join '').Trim()

    # Step 4: write exactly the word returned; anything else is UNREADABLE
    # Unreadable is never written as LIVE
    if ($word -eq 'LIVE' -or $word -eq 'MISSING') {
        Set-Content -LiteralPath $resultPath -Value $word -Encoding UTF8
    } else {
        Set-Content -LiteralPath $resultPath -Value 'UNREADABLE' -Encoding UTF8
        Log("apply_and_prove: prove output not a recognized word - UNREADABLE. Got: $word")
    }
    Log("apply_and_prove: result written: $word")

} catch {
    try { Set-Content -LiteralPath $resultPath -Value 'UNREADABLE' -Encoding UTF8 } catch {}
    Log("apply_and_prove: fault - wrote UNREADABLE. Error: $_")
}

exit 0
