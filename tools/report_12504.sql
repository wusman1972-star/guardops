-- report_12504.sql  board 12504: press_it.ps1 — the line makes the calls a board names

-- FILES ADDED
-- buildline/press_it.ps1   new step: reads PRESS IT block, runs calls, records MATCH/NO MATCH
-- buildline/Code.bat       PRESS IT / PRESS VERDICT markers inserted between WORKER CHANGE CHECK and CR REVIEW

-- PROOF 1 + 3 — board 12508 (three calls: normal, mismatch, normal)
-- test board 12508 detail carries:
--   PRESS IT
--   SQL lauttgnmksnxohigaqee | SELECT 1       | expect: 1
--   SQL lauttgnmksnxohigaqee | SELECT 'nope'  | expect: yes
--   SQL lauttgnmksnxohigaqee | SELECT 2       | expect: 2
--   END PRESS
--
-- press_12508.txt (tools/press_12508.txt):
--   PRESS RESULT board 12508
--   SQL lauttgnmksnxohigaqee | SELECT 1 | expect: 1
--   ANSWER: 1
--   MATCH
--   SQL lauttgnmksnxohigaqee | SELECT 'nope' | expect: yes
--   ANSWER: nope
--   NO MATCH
--   SQL lauttgnmksnxohigaqee | SELECT 2 | expect: 2
--   ANSWER: 2
--   MATCH
--
-- floor record: board 12511 (PRESS RESULT board 12508)
-- script exit: 0 — NO MATCH recorded, line carried on

-- PROOF 2 — board 12509 (no PRESS IT block)
-- log line: press_it board 12509: no calls named, carrying on
-- script exit: 0

-- NOTHING BLOCKS confirmed: both runs exit 0 regardless of match outcome or absent block
