-- Restore EXECUTE grants revoked by 0209_public_doors_lockdown.sql.
-- Grants back only the 12 functions that were locked; share_open and page_for_customer are untouched.

GRANT EXECUTE ON FUNCTION public.plan_lock(text, bigint, bigint, text[]) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.plan_lock(text, bigint, text[]) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.plan_get(text, bigint, bigint) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.plan_get(text, bigint) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.share_list(bigint) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.share_make(bigint, bigint, timestamptz) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.share_revoke(bigint) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.site_handoff_take(text) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.report_pass_renew(text) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gops_connect_finish(text, text, text) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gops_connect_finish(text, text, text, timestamptz) TO PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gops_signin_who(text, text, text, jsonb) TO PUBLIC, anon, authenticated;
