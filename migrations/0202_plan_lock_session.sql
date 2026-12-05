-- Lock a plan for a user who signed in by magic link.
-- Authenticates by auth_user_id (from the Supabase session JWT), not by report_pass.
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
    RETURN pg_catalog.jsonb_build_object('ok', false, 'why', 'account not found');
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

-- Public wrapper so the edge function can call it via clean.rpc().
CREATE OR REPLACE FUNCTION public.plan_lock_session(
  p_auth_user_id uuid,
  p_items        text[]
) RETURNS jsonb
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
  SELECT guardops.plan_lock_session(p_auth_user_id, p_items);
$$;
