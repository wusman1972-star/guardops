-- report_12506.sql  board 12506: public door for signin_abort_sweep filed in repo

-- PROOF 1 — grants after running migration on live database (product mfysxqhediepzohzhufp)
-- migration SQL run via MCP (CREATE OR REPLACE + REVOKE/GRANT)
-- postgres_ok | service_role_ok | anon_ok | authenticated_ok
--    true     |     true        |  false  |     false

-- PROOF 2 — same migration file run a second time, no error
-- result: run2 no error

-- PROOF 3 — HTTP call with ANON key
-- POST https://mfysxqhediepzohzhufp.supabase.co/rest/v1/rpc/signin_abort_sweep
-- HTTP 401  body: {"code":"42501","details":null,"hint":null,"message":"permission denied for function signin_abort_sweep"}

-- PROOF 4 — HTTP call with service_role key
-- POST https://mfysxqhediepzohzhufp.supabase.co/rest/v1/rpc/signin_abort_sweep
-- HTTP 200  body: 0
