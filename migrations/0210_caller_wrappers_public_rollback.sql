-- Revert 0210: drop public wrappers for caller_customer and latest_job_for_caller.

DROP FUNCTION IF EXISTS public.caller_customer();
DROP FUNCTION IF EXISTS public.latest_job_for_caller();
