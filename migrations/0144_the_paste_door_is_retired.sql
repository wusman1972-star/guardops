-- migrations/0144_the_paste_door_is_retired.sql
-- Board 12475 part one.
-- The paste-door arc (0137-0142) is removed from the branch.
-- Those migrations put guardops.database_connect on the database;
-- this migration takes it back off.
-- The design lives on boards 12463 and 12470 and can be rebuilt
-- when a customer is not on Supabase.

-- ========================================================================
-- DROP
-- ========================================================================
DROP FUNCTION IF EXISTS guardops.database_connect(text, text, text);

-- ========================================================================
-- PROOF
-- ========================================================================
DO $proof$
DECLARE
  v_n bigint;
BEGIN
  SELECT count(*) INTO v_n
    FROM pg_proc
   WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops')
     AND proname = 'database_connect';
  RAISE NOTICE 'proof/0144 database_connect_count=% want=0 pass=%',
      v_n, (v_n = 0);
  IF v_n <> 0 THEN
    RAISE EXCEPTION '0144: database_connect still exists in pg_proc (count=%)', v_n;
  END IF;
  RAISE NOTICE 'proof/0144: guardops.database_connect is gone from the catalog';
END
$proof$;
