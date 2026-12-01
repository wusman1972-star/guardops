-- report_12515.sql  board 12515: put a deadline on the press step database call

-- FILES CHANGED
-- buildline/press_it.ps1   three changes (see below)

-- CHANGE 1 — lock_timeout + statement_timeout 15s on the SQL call (line 67)
-- psql now called with -t -A -q -c "SET lock_timeout='15s'; SET statement_timeout='15s';" -c $stmt
-- LASTEXITCODE non-zero + 'timeout' in output → answer set to TIMED OUT, verdict NO MATCH, carry on
-- -q added to suppress SET completion noise that was leaking into the answer

-- CHANGE 2 — Set-Content gets -ErrorAction Stop so a write failure reaches the existing catch

-- CHANGE 3 — $filed checked before logging success on the floor-filing call;
--             empty $filed now logs "floor filing returned no board id" instead of bare success

-- PROOF 1 — lock timeout (test board 12516)
-- board 12516 detail:
--   PRESS IT
--   SQL lauttgnmksnxohigaqee | SELECT pg_advisory_lock(99915), 'blocked' | expect: blocked
--   SQL lauttgnmksnxohigaqee | SELECT 42 | expect: 42
--   END PRESS
-- advisory lock 99915 held by a background psql session before press_it ran
--
-- log output:
--   press_it board 12516 SQL lauttgnmksnxohigaqee | NO MATCH | expect: [blocked] got: [TIMED OUT]
--   press_it board 12516 SQL lauttgnmksnxohigaqee | MATCH | expect: [42] got: [42]
--   press_it board 12516: wrote ...\tools\press_12516.txt
--   press_it board 12516: filed on floor as board 12518
-- exit code: 0   elapsed: ~27s (15s timeout + overhead)
-- result: TIMED OUT within 15s, next line still ran and matched, script exited 0

-- PROOF 2 — ordinary press line (board 12515)
-- board 12515 PRESS IT block: SQL lauttgnmksnxohigaqee | select 1 | expect: 1
--
-- log output:
--   press_it board 12515 SQL lauttgnmksnxohigaqee | MATCH | expect: [1] got: [1]
--   press_it board 12515: wrote ...\tools\press_12515.txt
--   press_it board 12515: filed on floor as board 12519
-- exit code: 0
-- result: ordinary call answered MATCH, filed on floor, exited 0
