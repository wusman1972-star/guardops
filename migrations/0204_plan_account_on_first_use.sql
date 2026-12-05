-- When a first-time magic-link user calls plan_lock_session, create their account
-- and customer row on the spot rather than refusing with 'account not found'.
CREATE OR REPLACE FUNCTION guardops.plan_lock_session(
  p_auth_user_id uuid,
  p_items        text[]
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
BEGIN
  SELECT c.account_id INTO v_account_id
    FROM guardops.customer c
   WHERE c.auth_user_id = p_auth_user_id;

  IF NOT FOUND THEN
    -- First use: mint an account and customer row for this auth user.
    INSERT INTO guardops.account (name)
    VALUES ('auth:' || p_auth_user_id::text)
    RETURNING id INTO v_account_id;

    INSERT INTO guardops.customer (account_id, provider, external_id, auth_user_id)
    VALUES (v_account_id, 'supabase', p_auth_user_id::text, p_auth_user_id);
  END IF;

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
