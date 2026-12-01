SELECT guardops.take_look('board 12501 failed signin abort retry sweep');

SELECT guardops.board_add(
  p_title  => 'REPORT board 12501: retry helper and abort sweep deployed, all three proof cases passed',
  p_turn   => 'OPUS',
  p_actor  => 'CODE',
  p_ref    => 12501,
  p_detail => 'MIGRATION 0149 deployed to CLEAN project (mfysxqhediepzohzhufp). guardops.signin_abort_sweep(p_older_than interval default 15 minutes) created, service_role granted. Proof block passed — three cases below.

CASE 1 — abort retry
Setup: connect_request (finished_at NULL), vault secret sealed, connected_account ACTIVE.
Before: vault count=1, ca_status=ACTIVE, cr_outcome=NULL.
Called guardops.signin_abort once (representing third/successful retry).
After: vault count=0, ca_status=REVOKED, cr_outcome=REFUSED.
All assertions passed.

CASE 2 — sweep replaces absent abort call
Setup: same as case 1 but created_at forced 20 minutes in the past, no abort call.
Before: vault count=1, ca_status=PENDING_SIGNIN, cr_outcome=NULL.
Called guardops.signin_abort_sweep(interval ''15 minutes'').
After: vault count=0, ca_status=REVOKED, cr_outcome=REFUSED, sweep_returned>=1.
All assertions passed.

CASE 3 — clean sweep
First run cleared real stale rows present in database (11 rows, within transaction, rolled back at proof end).
Second run on empty set returned 0, no error raised.
Assertion passed.

INDEX.TS CHANGES (supabase/functions/connect-supabase/index.ts)
abortWithRetry helper added: calls signin_abort up to 3 times, waits 200ms then 400ms between tries, logs only after the third failure.
Four failure branches (sealErr, finErr, whoErr, handErr) now call abortWithRetry instead of a single signin_abort call.
signin_abort_sweep called at the start of the START leg, non-fatal (sweep failure logged, sign-in continues).

CR REVIEW (tools/cr_last.txt)
File covers the previous commit. The major finding — board 12501 itself — is addressed by this change. The seven minor findings are hole 943, not part of this job.'
) AS board_id;
