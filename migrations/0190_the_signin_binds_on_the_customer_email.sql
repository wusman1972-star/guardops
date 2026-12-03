-- 0190: auth_user_id moves from connected_account onto customer.
-- One customer, one row, one login — uniqueness the schema makes true by construction.
-- File is on the branch; has never been on master. Safe to rewrite in place.
-- Supersedes the connected_account design from 0185 (also branch-only).
--
-- Root of the prior four-pass failure: auth_user_id sat on connected_account,
-- which can have many rows per customer, so no schema invariant could enforce
-- one-login-per-customer. Putting it on customer — one row per customer — makes
-- the invariant true by construction via the unique index below.

BEGIN;

-- =========================================================
-- a. Remove 0185 / 0188 artefacts — IF EXISTS; either may not have run.
-- =========================================================
DROP INDEX  IF EXISTS guardops.connected_account_auth_user_id_uidx;
DROP INDEX  IF EXISTS guardops.connected_account_account_email_uniq;
ALTER TABLE guardops.connected_account DROP COLUMN IF EXISTS auth_user_id;
ALTER TABLE guardops.connected_account DROP COLUMN IF EXISTS member_email;

-- Drop prior-rewrite artefact (email uniqueness index from an earlier 0190 form).
DROP INDEX IF EXISTS guardops.customer_account_email_uniq;

-- =========================================================
-- b. customer gets the binding column.
--    One customer row, one auth login — unique index makes it true by construction.
-- =========================================================
ALTER TABLE guardops.customer ADD COLUMN IF NOT EXISTS auth_user_id uuid;

CREATE UNIQUE INDEX IF NOT EXISTS customer_auth_user_id_uidx
    ON guardops.customer (auth_user_id)
 WHERE auth_user_id IS NOT NULL;

-- =========================================================
-- c. Bind door — writes customer.auth_user_id.
--    Locks the customer row FOR UPDATE to serialise concurrent binds.
--    After the lock, the email cannot change under the function.
-- =========================================================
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
  v_bound_uid   uuid;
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

  -- Both halves required: email must be confirmed AND match the JWT claim.
  IF NOT EXISTS (
    SELECT 1 FROM auth.users
     WHERE id = v_uid
       AND email_confirmed_at IS NOT NULL
       AND lower(email) = lower(v_email)
  ) THEN
    RAISE EXCEPTION '[SIGN-IN MISMATCH] sign-in could not be matched for %; bind refused', v_email;
  END IF;

  -- Resolve the customer by email and lock the row FOR UPDATE in one statement.
  -- The lock prevents the email from changing while this function runs, so the
  -- confirmed-email check above cannot be invalidated by a concurrent UPDATE.
  BEGIN
    SELECT c.id, c.auth_user_id
      INTO STRICT v_customer_id, v_bound_uid
      FROM guardops.customer c
     WHERE lower(c.email) = lower(v_email)
     FOR UPDATE;
  EXCEPTION
    WHEN no_data_found THEN
      RAISE EXCEPTION '[NO MATCH] no customer found for email %', v_email;
    WHEN too_many_rows THEN
      RAISE EXCEPTION '[AMBIGUOUS] email % matches more than one customer', v_email;
  END;

  -- Idempotent: same user is already bound to this customer.
  IF v_bound_uid = v_uid THEN
    RETURN v_customer_id;
  END IF;

  -- Customer is already bound to a different user.
  IF v_bound_uid IS NOT NULL THEN
    RAISE EXCEPTION '[ALREADY BOUND] customer % is already bound to a different user', v_customer_id;
  END IF;

  -- This user is already bound to a different customer.
  IF EXISTS (
    SELECT 1 FROM guardops.customer c
     WHERE c.auth_user_id = v_uid
  ) THEN
    RAISE EXCEPTION '[CONFLICT] this user is already bound to a different customer';
  END IF;

  UPDATE guardops.customer
     SET auth_user_id = v_uid
   WHERE id = v_customer_id
     AND auth_user_id IS NULL;

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN
    RAISE EXCEPTION '[CONFLICT] bind lost a race; row claimed between lock and update';
  END IF;

  RETURN v_customer_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.signin_bind() FROM public, anon;
GRANT  EXECUTE ON FUNCTION guardops.signin_bind() TO authenticated;

-- =========================================================
-- d. Who is asking? — reads customer.auth_user_id directly.
--    No dependency on connected_account.
-- =========================================================
CREATE OR REPLACE FUNCTION guardops.caller_customer()
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_customer_id bigint;
BEGIN
  SELECT c.id INTO v_customer_id
    FROM guardops.customer c
   WHERE c.auth_user_id = auth.uid();
  RETURN v_customer_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.caller_customer() FROM public;
GRANT  EXECUTE ON FUNCTION guardops.caller_customer() TO authenticated;

COMMIT;
