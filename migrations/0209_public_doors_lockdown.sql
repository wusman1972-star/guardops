-- Revoke EXECUTE from PUBLIC, anon, and authenticated on 12 internal functions.
-- Leaves public.share_open and public.page_for_customer open (browser calls both).

REVOKE EXECUTE ON FUNCTION public.plan_lock(text, bigint, bigint, text[]) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.plan_lock(text, bigint, text[]) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.plan_get(text, bigint, bigint) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.plan_get(text, bigint) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.share_list(bigint) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.share_make(bigint, bigint, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.share_revoke(bigint) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.site_handoff_take(text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.report_pass_renew(text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.gops_connect_finish(text, text, text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.gops_connect_finish(text, text, text, timestamptz) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.gops_signin_who(text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
