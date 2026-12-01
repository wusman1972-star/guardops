-- report_12503.sql  board 12503: public door for signin_abort_sweep
-- migration 0150_public_door_for_signin_abort_sweep applied to mfysxqhediepzohzhufp

-- STEP 1 — before state (stale row planted: account 324, state PROOF120_stale_12503, created 20 min ago)
-- vault_row_count | approval_status | request_outcome
--       1         |     ACTIVE      |     null

-- STEP 2 — sweep called through public door via HTTP, service_role key
-- POST https://mfysxqhediepzohzhufp.supabase.co/rest/v1/rpc/signin_abort_sweep
-- HTTP 200  body: 12

-- STEP 3 — after state
-- vault_row_count | approval_status | request_outcome
--       0         |     REVOKED     |     REFUSED

-- STEP 4 — second call, nothing to clean
-- HTTP 200  body: 0
