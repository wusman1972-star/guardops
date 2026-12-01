-- migrations/0150_public_door_for_signin_abort_sweep.sql
-- Board 12503. guardops.signin_abort_sweep exists only in the guarded schema;
-- PostgREST only exposes public. This adds a thin SECURITY DEFINER sql wrapper
-- in public that delegates to the guarded function.
-- Board 12506 retroactively files this missing migration and corrects the
-- grants: the original CREATE had default PUBLIC EXECUTE; this migration
-- revokes anon and authenticated and grants service_role only (hole 947).

-- ========================================================================
-- FUNCTION
-- ========================================================================
CREATE OR REPLACE FUNCTION public.signin_abort_sweep(
    p_older_than interval DEFAULT '00:15:00'
)
  RETURNS integer
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
AS $function$
  SELECT guardops.signin_abort_sweep(p_older_than);
$function$;

-- ========================================================================
-- GRANTS — service_role only. Revoke from public, anon, authenticated.
-- ========================================================================
REVOKE EXECUTE ON FUNCTION public.signin_abort_sweep(interval) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.signin_abort_sweep(interval) FROM anon;
REVOKE EXECUTE ON FUNCTION public.signin_abort_sweep(interval) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.signin_abort_sweep(interval) TO service_role;

NOTIFY pgrst, 'reload schema';
