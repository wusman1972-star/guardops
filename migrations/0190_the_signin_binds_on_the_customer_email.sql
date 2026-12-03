-- 0190: replace 0188+0189 (never-shipped pair) with one corrected migration.
-- Fixes four review faults from 0189:
--   1. Missing email-verified guard.
--   2. Customer resolved in two statements instead of one.
--   3. Zero-row UPDATE silently returned success.
--   4. LIMIT 1 on the conflict check.

BEGIN;

-- a. Remove 0188 artefacts (never on master; safe on live database with IF EXISTS).
DROP INDEX  IF EXISTS guardops.connected_account_account_email_uniq;
ALTER TABLE guardops.connected_account DROP COLUMN IF EXISTS member_email;

-- b. Pre-flight: reject dirty data before the unique index lands.
DO $$
DECLARE
  v_account_id bigint;
  v_email      text;
BEGIN
  SELECT account_id, lower(email)
    INTO v_account_id, v_email
    FROM guardops.customer
   WHERE email IS NOT NULL
   GROUP BY account_id, lower(email)
  HAVING count(*) > 1
   LIMIT 1;

  IF FOUND THEN
    RAISE EXCEPTION
      '[DATA] account % has two customers sharing email %; fix before running this migration',
      v_account_id, v_email;
  END IF;
END;
$$;

CREATE UNIQUE INDEX IF NOT EXISTS customer_account_email_uniq
    ON guardops.customer (account_id, lower(email))
 WHERE email IS NOT NULL;

-- c. Bind door (four faults fixed).
CREATE OR REPLACE FUNCTION guardops.signin_bind()
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_uid         uuid;
  v_email       text;
  v_customer_id bigint;
  v_row         guardops.connected_account%ROWTYPE;
  v_rows        int;
BEGIN
  v_uid   := auth.uid();
  v_email := auth.jwt() ->> 'email';

  IF v_uid IS NULL THEN
    RAISE EXCEPTION '[NOT SIGNED IN] no authenticated user in JWT';
  END IF;

  IF v_email IS NULL OR v_email = '' THEN
    RAISE EXCEPTION '[NO EMAIL] JWT carries no email claim';
  END IF;

  -- Fault 1 fix: refuse unverified email or email mismatch (both halves required).
  IF NOT EXISTS (
    SELECT 1 FROM auth.users
     WHERE id = v_uid
       AND email_confirmed_at IS NOT NULL
       AND lower(email) = lower(v_email)
  ) THEN
    RAISE EXCEPTION '[SIGN-IN MISMATCH] sign-in could not be matched for %; bind refused', v_email;
  END IF;

  -- Fault 2 fix: resolve customer and ambiguity in ONE statement (INTO STRICT).
  BEGIN
    SELECT c.id INTO STRICT v_customer_id
      FROM guardops.customer c
     WHERE lower(c.email) = lower(v_email);
  EXCEPTION
    WHEN no_data_found THEN
      RAISE EXCEPTION '[NO MATCH] no customer found for email %', v_email;
    WHEN too_many_rows THEN
      RAISE EXCEPTION '[AMBIGUOUS] email % matches more than one customer', v_email;
  END;

  -- Lock the connected_account row to serialise concurrent sign-ins.
  SELECT ca.* INTO v_row
    FROM guardops.connected_account ca
   WHERE ca.customer_id = v_customer_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION '[NO MATCH] no connected account for customer %', v_customer_id;
  END IF;

  -- Re-read auth_user_id inside the lock (concurrent bind may have committed).
  IF v_row.auth_user_id IS NOT NULL AND v_row.auth_user_id <> v_uid THEN
    RAISE EXCEPTION '[ALREADY BOUND] connected account % is already bound to a different user',
      v_row.id;
  END IF;

  -- Fault 4 fix: no LIMIT 1; EXISTS is correct for the conflict check.
  IF EXISTS (
    SELECT 1
      FROM guardops.connected_account ca
     WHERE ca.auth_user_id = v_uid
       AND ca.id <> v_row.id
  ) THEN
    RAISE EXCEPTION '[CONFLICT] this user is already bound to a different customer';
  END IF;

  IF v_row.auth_user_id = v_uid THEN
    RETURN v_customer_id;
  END IF;

  -- Bind.
  UPDATE guardops.connected_account
     SET auth_user_id = v_uid
   WHERE id = v_row.id
     AND auth_user_id IS NULL;

  -- Fault 3 fix: verify the UPDATE changed a row.
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN
    RAISE EXCEPTION '[CONFLICT] bind lost a race; row claimed between lock and update';
  END IF;

  RETURN v_customer_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.signin_bind() FROM public, anon;
GRANT  EXECUTE ON FUNCTION guardops.signin_bind() TO authenticated;

COMMIT;
