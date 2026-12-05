-- Board 13047 — public wrappers for caller_customer and latest_job_for_caller.
-- Both functions exist only in schema guardops; PostgREST cannot reach them there (404).
-- Thin wrappers in public, granted to authenticated only, never anon.

CREATE OR REPLACE FUNCTION public.caller_customer()
RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
BEGIN
  RETURN guardops.caller_customer();
END;
$$;

REVOKE EXECUTE ON FUNCTION public.caller_customer() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.caller_customer() TO authenticated;

CREATE OR REPLACE FUNCTION public.latest_job_for_caller()
RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
BEGIN
  RETURN guardops.latest_job_for_caller();
END;
$$;

REVOKE EXECUTE ON FUNCTION public.latest_job_for_caller() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.latest_job_for_caller() TO authenticated;
