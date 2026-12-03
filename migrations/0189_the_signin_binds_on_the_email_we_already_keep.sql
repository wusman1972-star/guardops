-- 0189: drop connected_account.member_email, pivot signin_bind to
--       guardops.customer.email, guard uniqueness per account.

-- 1. Remove the wrong column and its index.
DROP INDEX IF EXISTS guardops.connected_account_account_email_uniq;
ALTER TABLE guardops.connected_account DROP COLUMN IF EXISTS member_email;

-- 2. No two customers in one account may share an email.
CREATE UNIQUE INDEX customer_account_email_uniq
    ON guardops.customer (account_id, lower(email))
 WHERE email IS NOT NULL;

-- 3. Pivot the bind door to guardops.customer.email.
CREATE OR REPLACE FUNCTION guardops.signin_bind()
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_uid            uuid;
  v_email          text;
  v_match_count    int;
  v_customer_id    bigint;
  v_row            guardops.connected_account%ROWTYPE;
  v_other_customer bigint;
BEGIN
  v_uid   := auth.uid();
  v_email := auth.jwt() ->> 'email';

  IF v_uid IS NULL THEN
    RAISE EXCEPTION '[NOT SIGNED IN] no authenticated user in JWT';
  END IF;

  IF v_email IS NULL OR v_email = '' THEN
    RAISE EXCEPTION '[NO EMAIL] JWT carries no email claim';
  END IF;

  -- Count customers with this email (across all accounts); refuse ambiguity.
  SELECT count(*) INTO v_match_count
    FROM guardops.customer c
   WHERE lower(c.email) = lower(v_email);

  IF v_match_count = 0 THEN
    RAISE EXCEPTION '[NO MATCH] no customer found for email %', v_email;
  END IF;

  IF v_match_count > 1 THEN
    RAISE EXCEPTION '[AMBIGUOUS] email % matches % customers', v_email, v_match_count;
  END IF;

  -- Exactly one match; resolve the customer.
  SELECT c.id INTO v_customer_id
    FROM guardops.customer c
   WHERE lower(c.email) = lower(v_email);

  -- Lock the row to serialise concurrent sign-ins for the same customer.
  SELECT ca.* INTO v_row
    FROM guardops.connected_account ca
   WHERE ca.customer_id = v_customer_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION '[NO MATCH] no connected account for customer %', v_customer_id;
  END IF;

  -- Re-read auth_user_id inside the lock.
  IF v_row.auth_user_id IS NOT NULL AND v_row.auth_user_id <> v_uid THEN
    RAISE EXCEPTION '[ALREADY BOUND] connected account % is already bound to a different user',
      v_row.id;
  END IF;

  -- This auth user is already bound to a different customer.
  SELECT ca.customer_id INTO v_other_customer
    FROM guardops.connected_account ca
   WHERE ca.auth_user_id = v_uid
     AND ca.id <> v_row.id
   LIMIT 1;

  IF FOUND THEN
    RAISE EXCEPTION '[CONFLICT] this user is already bound to customer %',
      v_other_customer;
  END IF;

  -- Idempotent: same user is already bound.
  IF v_row.auth_user_id = v_uid THEN
    RETURN v_customer_id;
  END IF;

  -- Bind.
  UPDATE guardops.connected_account
     SET auth_user_id = v_uid
   WHERE id = v_row.id
     AND auth_user_id IS NULL;

  RETURN v_customer_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.signin_bind() FROM public, anon;
GRANT  EXECUTE ON FUNCTION guardops.signin_bind() TO authenticated;
