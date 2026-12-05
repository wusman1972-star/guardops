-- Revert 0208: restore signin_identity to the 0206 state
-- (case-sensitive email compare, two-step SELECT then UPDATE claim).

CREATE OR REPLACE FUNCTION guardops.signin_identity(
  p_auth_user_id uuid,
  p_email        text
) RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_account_id   bigint;
  v_customer_id  bigint;
  v_match_count  int;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext(p_auth_user_id::text)::bigint);

  SELECT c.account_id, c.id
    INTO v_account_id, v_customer_id
    FROM guardops.customer c
   WHERE c.auth_user_id = p_auth_user_id;

  IF FOUND THEN
    UPDATE guardops.customer SET last_seen = now() WHERE id = v_customer_id;
    RETURN pg_catalog.jsonb_build_object(
      'account_id',  v_account_id,
      'customer_id', v_customer_id,
      'first_time',  false
    );
  END IF;

  IF p_email IS NOT NULL THEN
    SELECT COUNT(*)
      INTO v_match_count
      FROM guardops.customer c
     WHERE c.email = p_email
       AND c.auth_user_id IS NULL;

    IF v_match_count = 1 THEN
      SELECT c.account_id, c.id
        INTO v_account_id, v_customer_id
        FROM guardops.customer c
       WHERE c.email = p_email
         AND c.auth_user_id IS NULL;

      UPDATE guardops.customer
         SET auth_user_id = p_auth_user_id,
             email        = COALESCE(email, p_email)
       WHERE id = v_customer_id;

      RETURN pg_catalog.jsonb_build_object(
        'account_id',  v_account_id,
        'customer_id', v_customer_id,
        'first_time',  false
      );

    ELSIF v_match_count >= 2 THEN
      INSERT INTO guardops.account (name)
      VALUES ('auth:' || p_auth_user_id::text)
      RETURNING id INTO v_account_id;

      INSERT INTO guardops.customer (account_id, provider, external_id, auth_user_id, email)
      VALUES (v_account_id, 'supabase', p_auth_user_id::text, p_auth_user_id, p_email)
      RETURNING id INTO v_customer_id;

      RETURN pg_catalog.jsonb_build_object(
        'account_id',  v_account_id,
        'customer_id', v_customer_id,
        'first_time',  true
      );
    END IF;
  END IF;

  INSERT INTO guardops.account (name)
  VALUES ('auth:' || p_auth_user_id::text)
  RETURNING id INTO v_account_id;

  INSERT INTO guardops.customer (account_id, provider, external_id, auth_user_id, email)
  VALUES (v_account_id, 'supabase', p_auth_user_id::text, p_auth_user_id, p_email)
  RETURNING id INTO v_customer_id;

  RETURN pg_catalog.jsonb_build_object(
    'account_id',  v_account_id,
    'customer_id', v_customer_id,
    'first_time',  true
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.signin_identity(uuid, text) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION guardops.signin_identity(uuid, text) TO service_role;
