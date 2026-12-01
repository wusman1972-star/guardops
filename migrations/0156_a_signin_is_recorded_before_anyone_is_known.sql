-- Sign-in is recorded before anyone is known.
-- connected_account.account_id is nullable until signin_who stamps it.

-- 1. Drop the default and NOT NULL on account_id (both are no-ops if already absent).
ALTER TABLE guardops.connected_account ALTER COLUMN account_id DROP DEFAULT;
ALTER TABLE guardops.connected_account ALTER COLUMN account_id DROP NOT NULL;

-- 2. Guard: add the check constraint only if absent.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'guardops.connected_account'::regclass
      AND conname = 'connected_account_active_has_account'
  ) THEN
    ALTER TABLE guardops.connected_account
      ADD CONSTRAINT connected_account_active_has_account
      CHECK ((status <> 'ACTIVE'::text) OR (account_id IS NOT NULL));
  END IF;
END $$;

