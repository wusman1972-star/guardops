-- Board 13035 — shut the door that migration 0206 left open.
-- Three problems closed:
--   1. public.plan_lock_session(uuid, text[], text) was EXECUTE-granted to PUBLIC/anon/authenticated
--   2. Both schemas had a 2-arg overload alongside the 3-arg one (ambiguous two-arg call)
--   3. The 3-arg signatures carried DEFAULT NULL on p_email (enabling ambiguous two-arg calls)

-- Step 1: revoke the open grant before anything else.
REVOKE EXECUTE ON FUNCTION public.plan_lock_session(uuid, text[], text) FROM PUBLIC, anon, authenticated;

-- Step 2: drop the superseded 2-arg overloads.
-- The edge function sends three arguments; nothing calls these.
DROP FUNCTION IF EXISTS public.plan_lock_session(uuid, text[]);
DROP FUNCTION IF EXISTS guardops.plan_lock_session(uuid, text[]);

-- Step 3: drop the 3-arg overloads (CREATE OR REPLACE cannot remove a DEFAULT;
-- must DROP first) then recreate without DEFAULT.
DROP FUNCTION IF EXISTS guardops.plan_lock_session(uuid, text[], text);
DROP FUNCTION IF EXISTS public.plan_lock_session(uuid, text[], text);

CREATE OR REPLACE FUNCTION guardops.plan_lock_session(
  p_auth_user_id uuid,
  p_items        text[],
  p_email        text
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

REVOKE EXECUTE ON FUNCTION guardops.plan_lock_session(uuid, text[], text) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION guardops.plan_lock_session(uuid, text[], text) TO service_role;

CREATE OR REPLACE FUNCTION public.plan_lock_session(
  p_auth_user_id uuid,
  p_items        text[],
  p_email        text
) RETURNS jsonb
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
  SELECT guardops.plan_lock_session(p_auth_user_id, p_items, p_email);
$$;

-- Only service_role (the edge handler) may call the public wrapper.
REVOKE EXECUTE ON FUNCTION public.plan_lock_session(uuid, text[], text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.plan_lock_session(uuid, text[], text) TO service_role;
