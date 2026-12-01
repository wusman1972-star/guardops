-- Sign-in is recorded before anyone is known.
-- connected_account.account_id is nullable until signin_who stamps it.

-- 1. Drop the default and NOT NULL on account_id (both are no-ops if already absent).
ALTER TABLE guardops.connected_account ALTER COLUMN account_id DROP DEFAULT;
ALTER TABLE guardops.connected_account ALTER COLUMN account_id DROP NOT NULL;

-- 2. Rewrite connect_finish to insert PENDING_SIGNIN instead of ACTIVE.
CREATE OR REPLACE FUNCTION guardops.connect_finish(p_state text, p_outcome text, p_secret_name text, p_expires_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_req_id     bigint;
  v_expires_at timestamptz;
  v_new        bigint;
BEGIN
  SELECT id, expires_at
    INTO v_req_id, v_expires_at
    FROM guardops.connect_request
   WHERE state       = p_state
     AND finished_at IS NULL
   FOR UPDATE;

  IF v_req_id IS NULL THEN
    RAISE EXCEPTION 'connect_finish: handshake not found or already finished';
  END IF;

  IF clock_timestamp() >= v_expires_at THEN
    RAISE EXCEPTION 'connect_finish: handshake expired';
  END IF;

  UPDATE guardops.connect_request
     SET finished_at = clock_timestamp(),
         outcome     = p_outcome
   WHERE id = v_req_id;

  IF p_outcome = 'APPROVED' THEN
    IF p_secret_name IS NULL THEN
      RAISE EXCEPTION 'connect_finish: an approved sign-in requires a token secret name';
    END IF;

    INSERT INTO guardops.connected_account
        (provider, approved_at, token_secret_name, status, expires_at)
    VALUES (
        'supabase',
        clock_timestamp(),
        p_secret_name,
        'PENDING_SIGNIN',
        COALESCE(p_expires_at, clock_timestamp() + interval '1 day')
    )
    RETURNING id INTO v_new;

    IF v_new IS NULL THEN
      RAISE EXCEPTION 'connect_finish: approval row was not stamped';
    END IF;
  END IF;
END;
$function$;

-- 3. Guard: add the check constraint only if absent.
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

