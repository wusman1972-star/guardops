-- Rollback for 0203: restore the grants removed by 0203_plan_lock_session_lockdown.sql
GRANT EXECUTE ON FUNCTION public.plan_lock_session(uuid, text[]) TO PUBLIC, anon, authenticated;
