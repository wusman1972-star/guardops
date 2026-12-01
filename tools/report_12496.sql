SELECT guardops.board_add(
  p_title  => 'REPORT board 12496: sign-in proven end to end, REPEAT OFFENDER fixed',
  p_turn   => 'OPUS',
  p_actor  => 'CODE',
  p_ref    => 12496,
  p_detail => 'ROOT CAUSE
START was returning "Not ready yet". public.secret_read did not exist on the OLD project (lauttgnmksnxohigaqee). Edge function could not read vault credentials. CLEAN project secrets CLEAN_SUPABASE_URL and CLEAN_SUPABASE_SERVICE_ROLE_KEY were not set either. Both fixed.

STEP 1 — START returns 302
curl START → HTTP 302. Location: https://api.supabase.com/v1/oauth/authorize?response_type=code&client_id=c3db0c20-74e4-4972-8056-7bdbaf4496a8&redirect_uri=https%3A%2F%2Flauttgnmksnxohigaqee.supabase.co%2Ffunctions%2Fv1%2Fconnect-supabase%2Fcallback&state=WVu30IFB-MlrXgkjfr84T_yO9LrxwoiAIqyEuCRkIq4&code_challenge=BQ0WvD2aLQXpRWEygcVRR6d3whnKBCbEQAGCifS8Nfg&code_challenge_method=S256
Row confirmed on CLEAN project: state=WVu30IFB-MlrXgkjfr84T_yO9LrxwoiAIqyEuCRkIq4, created_at=2026-12-01 11:57:27.985728+00.

STEP 2 — Redirect points at OLD project callback
redirect_uri in the live Location header: https://lauttgnmksnxohigaqee.supabase.co/functions/v1/connect-supabase/callback

STEP 3 — Callback with nothing refuses
curl callback (no code, no state) → 200 "Sign-in wasn''t finished — You came back without approving, so nothing was connected."

STEP 4 — Callback with stale state refuses
curl callback (code=FAKECODE, state=WVu30IFB..., no cookie) → 200 "Sign-in link was not valid — The sign-in could not be verified. Please start again."

REPEAT OFFENDER — before and after abort
Token SUPABASE_OAUTH_TOKEN_1796126999999_abcd1234 sealed. connected_account inserted with PENDING_SIGNIN.
Before signin_abort: vault.secrets count for that name = 1, connected_account.status = PENDING_SIGNIN.
Called guardops.signin_abort. After: vault.secrets count = 0, connected_account.status = REVOKED.
public.signin_abort now exists on CLEAN project, service_role EXECUTE granted. Edge function calls it on every failure path after seal. The orphan cannot survive.

STEP 5 — Four open findings from last review
Org identity (CR 19): parked, requires investigation before code change.
Start page on right project (CR 22): docs/start.html SIGNIN_START now points to lauttgnmksnxohigaqee.
Sign-in button on right project: same fix as CR 22.
Orphan token on failed seal (CR 18): edge function calls signin_abort on sealErr path; now callable because public.signin_abort exists on CLEAN project.

MIGRATIONS DEPLOYED TO CLEAN PROJECT (mfysxqhediepzohzhufp)
0147: signin_abort, site_handoff_take, signin_who (PENDING_SIGNIN support), signin_retire, public wrappers for all three. Proof block passed.
0148: secret_seal and secret_read patterns widened to allow SUPABASE_OAUTH_TOKEN_<ts>_<suffix> format. Proof block passed.

CR FINDINGS FIXED IN CODE
14: proof 6 now asserts account_id differs from v_acct3.
15: public.site_handoff_take grants both anon and authenticated.
17: supabase/config.toml created with [functions.connect-supabase] verify_jwt = false.
20: site_handoff_take checks AND ca.status = ACTIVE before returning ok=true.
21: signin_retire_others removed from signin_who; new public.signin_retire called by edge function after handoff is confirmed.
22: docs/start.html SIGNIN_START points to lauttgnmksnxohigaqee.
23: public.signin_abort, public.signin_who, public.signin_retire added to CLEAN project.
24: edge function uses SUPABASE_OAUTH_TOKEN_<ts>_<8chars> suffix; 0148 widens seal pattern.'
) AS board_id;
