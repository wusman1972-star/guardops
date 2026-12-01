-- report_12523.sql  board 12523: error text must not read as a pass

-- FILES CHANGED
-- buildline/press_it.ps1   four changes (see below)

-- CHANGE 1 — SQL branch: on non-zero exit that is not a timeout, set callFailed=true
-- Before: $answer = $joined (error text), then compared against expected — could MATCH
-- After:  $answer = "ERROR: $joined", $callFailed = $true; verdict forced to NO MATCH

-- CHANGE 2 — HTTP branch: catch block now sets callFailed=true
-- Before: $answer = "ERROR: $_", then compared against expected — could MATCH
-- After:  $answer = "ERROR: $_", $callFailed = $true; verdict forced to NO MATCH

-- CHANGE 3 — both branches: escape $expect before wildcard comparison (minor)
-- $esc = [System.Management.Automation.WildcardPattern]::Escape($expect)
-- verdict uses $answer -like "*$esc*" so [ ] * ? in expect are treated literally

-- CHANGE 4 — 15s lock_timeout + statement_timeout already present (minor, confirmed kept)

-- PROOF 1 — broken SQL, error text contains the expected word (board 12526)
-- press line: SQL lauttgnmksnxohigaqee | SELECT 'match' FROM no_tbl_match | expect: match
-- error text: ERROR: ERROR:  relation "no_tbl_match" does not exist ... SELECT 'match' FROM no_tbl_match
-- "match" is present in the error text
-- result: ANSWER: ERROR: ERROR:  relation "no_tbl_match" does not exist ...
--         NO MATCH  (not MATCH — callFailed forced it)
-- exit code: 0

-- PROOF 2 — HTTP non-200, error body contains the expected word (board 12526)
-- press line: HTTP GET https://lauttgnmksnxohigaqee.supabase.co/rest/v1/no_such_proof2 | expect: No API key
-- response: 401 {"message":"No API key found in request","hint":"..."}
-- "No API key" is present in the error text
-- result: ANSWER: ERROR: {"message":"No API key found in request",...}
--         NO MATCH  (not MATCH — callFailed forced it)
-- exit code: 0

-- PROOF 3 — ordinary good call still records MATCH (board 12523 own PRESS IT)
-- press line: SQL lauttgnmksnxohigaqee | select 1 | expect: 1
-- result: ANSWER: 1 / MATCH
-- filed on floor as board 12527
-- exit code: 0

-- press_12526.txt (proofs 1 and 2):
-- PRESS RESULT board 12526
--
-- SQL lauttgnmksnxohigaqee | SELECT 'match' FROM no_tbl_match | expect: match
-- ANSWER: ERROR: ERROR:  relation "no_tbl_match" does not exist LINE 1: SELECT 'match' FROM no_tbl_match                             ^
-- NO MATCH
--
-- HTTP GET https://lauttgnmksnxohigaqee.supabase.co/rest/v1/no_such_proof2 | expect: No API key
-- ANSWER: ERROR: {"message":"No API key found in request","hint":"No `apikey` request header or url param was found."}
-- NO MATCH
--
-- SQL lauttgnmksnxohigaqee | SELECT 1 | expect: 1
-- ANSWER: 1
-- MATCH

-- press_12523.txt (proof 3):
-- PRESS RESULT board 12523
--
-- SQL lauttgnmksnxohigaqee | select 1 | expect: 1
-- ANSWER: 1
-- MATCH
