-- Revoke broad EXECUTE grants on plan_lock_session.
-- The edge function calls this via service_role after verifying the bearer token;
-- anon/authenticated must not be able to supply an arbitrary user id.
REVOKE EXECUTE ON FUNCTION public.plan_lock_session(uuid, text[]) FROM PUBLIC, anon, authenticated;
