-- An out-of-order migration is recorded and made loud; it never blocks.
-- Closes hole 960.

-- 1. Table: records every out-of-order apply.
CREATE TABLE IF NOT EXISTS guardops.migration_order_fault (
  id              bigserial   PRIMARY KEY,
  applied_name    text        NOT NULL,
  applied_number  int         NOT NULL,
  highest_before  text        NOT NULL,
  highest_number  int         NOT NULL,
  noticed_at      timestamptz NOT NULL DEFAULT now()
);

-- 2. Function: leading integer of a migration name, NULL when name has no leading digits.
CREATE OR REPLACE FUNCTION guardops.migration_number(p_name text)
RETURNS int
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
  v_match text;
BEGIN
  v_match := (regexp_match(p_name, '^([0-9]+)'))[1];
  IF v_match IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN v_match::int;
EXCEPTION WHEN others THEN
  RETURN NULL;
END;
$$;

-- 3. Trigger function: fires BEFORE INSERT on supabase_migrations.schema_migrations.
--    Records a fault and raises a WARNING when the new row's number is lower than
--    the current highest.  Any error inside is swallowed - a broken catcher must
--    not stop a migration.
CREATE OR REPLACE FUNCTION guardops.migration_order_fault_trigger()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  v_new_number     int;
  v_highest_name   text;
  v_highest_number int;
BEGIN
  BEGIN
    v_new_number := guardops.migration_number(NEW.name);

    -- Names with no leading digits are not versioned; ignore them.
    IF v_new_number IS NULL THEN
      RETURN NEW;
    END IF;

    -- Highest numbered migration already in the ledger (NEW row not yet there).
    SELECT name, guardops.migration_number(name)
      INTO v_highest_name, v_highest_number
      FROM supabase_migrations.schema_migrations
     WHERE guardops.migration_number(name) IS NOT NULL
     ORDER BY guardops.migration_number(name) DESC
     LIMIT 1;

    IF v_highest_number IS NOT NULL AND v_new_number < v_highest_number THEN
      INSERT INTO guardops.migration_order_fault
        (applied_name, applied_number, highest_before, highest_number)
      VALUES
        (NEW.name, v_new_number, v_highest_name, v_highest_number);

      RAISE WARNING
        'OUT-OF-ORDER MIGRATION: % (%) applied after % (%). Higher-numbered migrations may need re-applying.',
        NEW.name, v_new_number, v_highest_name, v_highest_number;
    END IF;

  EXCEPTION WHEN others THEN
    -- Swallow every error so a broken catcher cannot stop a migration.
    NULL;
  END;

  RETURN NEW;
END;
$$;

-- Attach trigger (idempotent via DROP IF EXISTS).
DROP TRIGGER IF EXISTS migration_order_fault_tg
  ON supabase_migrations.schema_migrations;

CREATE TRIGGER migration_order_fault_tg
  BEFORE INSERT ON supabase_migrations.schema_migrations
  FOR EACH ROW EXECUTE FUNCTION guardops.migration_order_fault_trigger();

-- 4. Backfill: the known 0154-after-0155 inversion.
--    WHERE guard makes this safe to run on databases that never had the inversion.
INSERT INTO guardops.migration_order_fault
  (applied_name, applied_number, highest_before, highest_number)
SELECT
  '0154_pick_token_peek_and_consume', 154,
  '0155_handoff_is_replayable',       155
WHERE EXISTS (
  SELECT 1 FROM supabase_migrations.schema_migrations
   WHERE name = '0154_pick_token_peek_and_consume'
)
AND EXISTS (
  SELECT 1 FROM supabase_migrations.schema_migrations
   WHERE name = '0155_handoff_is_replayable'
)
AND NOT EXISTS (
  SELECT 1 FROM guardops.migration_order_fault
   WHERE applied_name = '0154_pick_token_peek_and_consume'
);
