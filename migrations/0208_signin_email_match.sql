-- Board 13039 — fix two bugs in guardops.signin_identity:
--   1. Email compare was case-sensitive; now uses lower(btrim()) on both sides.
--   2. Claim was SELECT then UPDATE (race window); now a single atomic UPDATE … RETURNING
--      with auth_user_id IS NULL in the WHERE — a row stolen between count and claim
--      returns nothing and falls through to a new account.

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

  -- Case 1: row already bound to this auth_user_id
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

  -- Case 2: unbound rows whose email matches (case-insensitive, trimmed)
  IF p_email IS NOT NULL THEN
    SELECT COUNT(*)
      INTO v_match_count
      FROM guardops.customer c
     WHERE pg_catalog.lower(pg_catalog.btrim(c.email)) = pg_catalog.lower(pg_catalog.btrim(p_email))
       AND c.auth_user_id IS NULL;

    IF v_match_count >= 2 THEN
      -- Ambiguous: create a fresh account rather than bind the wrong person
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

    IF v_match_count = 1 THEN
      -- Atomic claim: a single UPDATE guards against a race between count and claim.
      UPDATE guardops.customer
         SET auth_user_id = p_auth_user_id,
             email        = COALESCE(email, p_email)
       WHERE pg_catalog.lower(pg_catalog.btrim(email)) = pg_catalog.lower(pg_catalog.btrim(p_email))
         AND auth_user_id IS NULL
      RETURNING account_id, id
        INTO v_account_id, v_customer_id;

      IF FOUND THEN
        RETURN pg_catalog.jsonb_build_object(
          'account_id',  v_account_id,
          'customer_id', v_customer_id,
          'first_time',  false
        );
      END IF;
      -- Row stolen between count and claim: fall through to Case 3.
    END IF;
    -- v_match_count = 0: fall through to Case 3
  END IF;

  -- Case 3: brand-new account and customer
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
