-- Pass the caller's email through plan_lock_session into signin_identity.
-- Replace ORDER BY id DESC LIMIT 1 with a count-based guard: bind only when
-- exactly one unbound row matches; two or more → new account (never bind wrong).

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

  -- Case 2: unbound rows whose email matches p_email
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

-- New 3-argument overload: adds p_email and passes it through to signin_identity.
-- Old 2-argument overload stays intact so callers that omit p_email still work.
CREATE OR REPLACE FUNCTION guardops.plan_lock_session(
  p_auth_user_id uuid,
  p_items        text[],
  p_email        text DEFAULT NULL
) RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_account_id   bigint;
  v_plan_version integer;
  v_digest       text;
  v_ids          bigint[] := ARRAY[]::bigint[];
  v_id           bigint;
  v_pos          integer  := 0;
  v_item         text;
  v_identity     jsonb;
BEGIN
  v_identity   := guardops.signin_identity(p_auth_user_id, p_email);
  v_account_id := (v_identity->>'account_id')::bigint;

  IF p_items IS NULL OR pg_catalog.array_length(p_items, 1) IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('ok', false, 'why', 'items must not be empty');
  END IF;

  SELECT COALESCE(MAX(plan_version), 0) + 1
    INTO v_plan_version
    FROM guardops.plan_given
   WHERE account_id = v_account_id
     AND job_id IS NULL;

  v_digest := pg_catalog.encode(
    extensions.digest(
      pg_catalog.convert_to(
        pg_catalog.array_to_json(p_items)::text,
        'UTF8'
      ),
      'sha256'
    ),
    'hex'
  );

  FOREACH v_item IN ARRAY p_items LOOP
    v_pos := v_pos + 1;
    INSERT INTO guardops.plan_given
      (account_id, item_text, position, plan_version, plan_digest, job_id)
    VALUES
      (v_account_id, v_item, v_pos, v_plan_version, v_digest, NULL)
    RETURNING id INTO v_id;
    v_ids := v_ids || v_id;
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'ok',           true,
    'plan_version', v_plan_version,
    'item_ids',     v_ids
  );
END;
$$;

-- Public wrapper (3-arg) so the edge function can reach the new overload via clean.rpc().
CREATE OR REPLACE FUNCTION public.plan_lock_session(
  p_auth_user_id uuid,
  p_items        text[],
  p_email        text DEFAULT NULL
) RETURNS jsonb
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
  SELECT guardops.plan_lock_session(p_auth_user_id, p_items, p_email);
$$;
