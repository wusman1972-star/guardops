-- 0188: add member_email to connected_account and a door that binds
-- a sign-in JWT to its matching connected_account row.

-- 1. Column
ALTER TABLE guardops.connected_account
  ADD COLUMN member_email text;

-- 2. Unique index (per account, case-insensitive, sparse)
CREATE UNIQUE INDEX connected_account_account_email_uniq
    ON guardops.connected_account (account_id, lower(member_email))
 WHERE member_email IS NOT NULL;

-- 3. Bind door
CREATE OR REPLACE FUNCTION guardops.signin_bind()
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_uid            uuid;
  v_email          text;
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

  -- Find any connected_account row whose member_email matches.
  SELECT ca.* INTO v_row
    FROM guardops.connected_account ca
   WHERE lower(ca.member_email) = lower(v_email)
   LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION '[NO MATCH] no connected account found for email %', v_email;
  END IF;

  -- Row exists but is already bound to a different user.
  IF v_row.auth_user_id IS NOT NULL AND v_row.auth_user_id <> v_uid THEN
    RAISE EXCEPTION '[ALREADY BOUND] connected account % is already bound to a different user',
      v_row.id;
  END IF;

  -- This auth user is already bound to a different row (different customer).
  SELECT ca.customer_id INTO v_other_customer
    FROM guardops.connected_account ca
   WHERE ca.auth_user_id = v_uid
     AND ca.id <> v_row.id
   LIMIT 1;

  IF FOUND THEN
    RAISE EXCEPTION '[CONFLICT] this user is already bound to customer %',
      v_other_customer;
  END IF;

  -- Idempotent: same user is already bound to this row.
  IF v_row.auth_user_id = v_uid THEN
    RETURN v_row.customer_id;
  END IF;

  -- Bind.
  UPDATE guardops.connected_account
     SET auth_user_id = v_uid
   WHERE id = v_row.id
     AND auth_user_id IS NULL;

  RETURN v_row.customer_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.signin_bind() FROM public, anon;
GRANT  EXECUTE ON FUNCTION guardops.signin_bind() TO authenticated;
