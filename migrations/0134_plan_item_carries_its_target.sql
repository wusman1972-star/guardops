ALTER TABLE guardops.plan_given
  ADD COLUMN IF NOT EXISTS target_schema text,
  ADD COLUMN IF NOT EXISTS target_object text;

DROP FUNCTION IF EXISTS guardops.plan_given_add(bigint, text[]);

CREATE OR REPLACE FUNCTION guardops.plan_given_add(p_job_id bigint, p_items text[], p_targets text[] DEFAULT NULL::text[])
 RETURNS bigint[]
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_next_version  integer;
  v_digest        text;
  v_ids           bigint[] := ARRAY[]::bigint[];
  v_id            bigint;
  v_item          text;
  v_pos           integer := 0;
  v_tgt           text;
  v_tgt_schema    text;
  v_tgt_object    text;
  v_dot           integer;
BEGIN
  PERFORM 1
    FROM guardops.job
   WHERE id         = p_job_id
     AND account_id = guardops.current_account()
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'job % does not exist or does not belong to this account', p_job_id;
  END IF;

  SELECT COALESCE(MAX(plan_version), 0) + 1
    INTO v_next_version
    FROM guardops.plan_given
   WHERE job_id = p_job_id;

  v_digest := pg_catalog.encode(
    extensions.digest(
      pg_catalog.convert_to(pg_catalog.array_to_json(p_items)::text, 'UTF8'),
      'sha256'
    ),
    'hex'
  );

  FOREACH v_item IN ARRAY p_items LOOP
    v_pos := v_pos + 1;

    v_tgt        := NULL;
    v_tgt_schema := NULL;
    v_tgt_object := NULL;

    IF p_targets IS NOT NULL AND v_pos <= pg_catalog.array_length(p_targets, 1) THEN
      v_tgt := btrim(COALESCE(p_targets[v_pos], ''));
      IF v_tgt <> '' THEN
        v_dot := pg_catalog.strpos(v_tgt, '.');
        IF v_dot > 0 THEN
          v_tgt_schema := pg_catalog.left(v_tgt, v_dot - 1);
          v_tgt_object := pg_catalog.substr(v_tgt, v_dot + 1);
        ELSE
          v_tgt_schema := NULL;
          v_tgt_object := v_tgt;
        END IF;
      END IF;
    END IF;

    INSERT INTO guardops.plan_given
      (account_id, item_text, position, plan_version, plan_digest, job_id,
       target_schema, target_object)
    VALUES
      (guardops.current_account(), v_item, v_pos, v_next_version, v_digest, p_job_id,
       v_tgt_schema, v_tgt_object)
    RETURNING id INTO v_id;
    v_ids := v_ids || v_id;
  END LOOP;

  RETURN v_ids;
END;
$function$
;

REVOKE ALL ON FUNCTION guardops.plan_given_add(bigint, text[], text[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION guardops.plan_given_add(bigint, text[], text[]) TO service_role;

CREATE OR REPLACE FUNCTION guardops.job_verdict(p_job_id bigint)
 RETURNS TABLE(kind text, what text, proof text)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_account_id    bigint;
  v_db_id         bigint;
  v_repo_link_id  bigint;
  v_opened_at     timestamptz;
  v_before_pic    bigint;
  v_after_pic     bigint;
  v_delivered_ids bigint[];
  v_added_objs    text[];
  v_deleted_objs  text[];
BEGIN
  SELECT j.account_id, j.watched_database_id, j.repo_link_id, j.opened_at,
         j.before_picture_id, j.after_picture_id
    INTO v_account_id, v_db_id, v_repo_link_id, v_opened_at,
         v_before_pic, v_after_pic
    FROM guardops.job j
   WHERE j.id         = p_job_id
     AND j.account_id = guardops.current_account();

  IF NOT FOUND THEN
    RAISE EXCEPTION 'job % does not exist or does not belong to this account', p_job_id;
  END IF;

  SELECT array_agg(DISTINCT d ORDER BY d) FILTER (WHERE d IS NOT NULL)
    INTO v_delivered_ids
    FROM guardops.claim c
    CROSS JOIN LATERAL unnest(COALESCE(c.delivered_item_ids, ARRAY[]::bigint[])) AS d
   WHERE c.job_id     = p_job_id
     AND c.account_id = v_account_id;

  SELECT array_agg(DISTINCT a ORDER BY a) FILTER (WHERE a IS NOT NULL)
    INTO v_added_objs
    FROM guardops.claim c
    CROSS JOIN LATERAL unnest(COALESCE(c.added, ARRAY[]::text[])) AS a
   WHERE c.job_id     = p_job_id
     AND c.account_id = v_account_id;

  SELECT array_agg(DISTINCT del ORDER BY del) FILTER (WHERE del IS NOT NULL)
    INTO v_deleted_objs
    FROM guardops.claim c
    CROSS JOIN LATERAL unnest(COALESCE(c.deleted, ARRAY[]::text[])) AS del
   WHERE c.job_id     = p_job_id
     AND c.account_id = v_account_id;

  -- DELIVERED branch: byte-identical to live
  RETURN QUERY
  SELECT
    'DELIVERED'::text,
    pg.item_text,
    COALESCE(
      (SELECT string_agg(cs.sha || ' -> ' || co.file_key, '; '
                         ORDER BY cs.committed_at, co.file_key)
         FROM guardops.commit_seen cs
         JOIN guardops.commit_object co
              ON  co.commit_seen_id = cs.id
              AND co.account_id     = v_account_id
        WHERE cs.repo_link_id  = v_repo_link_id
          AND cs.account_id    = v_account_id
          AND v_repo_link_id  IS NOT NULL
          AND cs.committed_at >= v_opened_at
          AND cs.committed_at <= COALESCE(
                (SELECT MAX(c2.claimed_at)
                   FROM guardops.claim c2
                  WHERE c2.job_id     = p_job_id
                    AND c2.account_id = v_account_id),
                now()
              )),
      'no commit record'
    )
  FROM guardops.plan_given pg
  WHERE pg.job_id     = p_job_id
    AND pg.account_id = v_account_id
    AND pg.id = ANY(COALESCE(v_delivered_ids, ARRAY[]::bigint[]));

  -- MISSING branch: use recorded target when present; fall back to text parsing otherwise
  RETURN QUERY
  SELECT
    'MISSING'::text,
    pg.item_text,
    CASE
      WHEN pg.target_object IS NOT NULL THEN
        CASE
          WHEN v_after_pic IS NULL THEN
            'no after picture taken for this job'
          ELSE
            'looked in after picture ' || v_after_pic::text
              || '; no object '
              || COALESCE(pg.target_schema || '.', '')
              || pg.target_object
              || ' found'
        END
      WHEN NOT (san.object_name ~ '^[A-Za-z_][A-Za-z0-9_$]*$') THEN
        'plan item was never tied to a database object; absence cannot be proved'
      WHEN v_after_pic IS NULL THEN
        'no after picture taken for this job'
      ELSE
        'looked in after picture ' || v_after_pic::text
          || '; no object '
          || CASE WHEN san.schema_name <> '' THEN san.schema_name || '.' ELSE '' END
          || san.object_name
          || ' found'
    END
  FROM guardops.plan_given pg
  CROSS JOIN LATERAL guardops.schema_and_object_name(
    guardops.name_without_arguments(btrim(pg.item_text))
  ) san
  WHERE pg.job_id     = p_job_id
    AND pg.account_id = v_account_id
    AND NOT (pg.id = ANY(COALESCE(v_delivered_ids, ARRAY[]::bigint[])))
    AND (
      CASE
        WHEN pg.target_object IS NOT NULL THEN
          v_after_pic IS NULL
          OR NOT EXISTS (
            SELECT 1
              FROM guardops.shape_object so
             WHERE so.picture_id = v_after_pic
               AND so.account_id = v_account_id
               AND guardops.name_without_arguments(so.object_name) = pg.target_object
               AND (pg.target_schema IS NULL OR so.schema_name = pg.target_schema)
          )
        ELSE
          NOT (san.object_name ~ '^[A-Za-z_][A-Za-z0-9_$]*$')
          OR v_after_pic IS NULL
          OR NOT EXISTS (
            SELECT 1
              FROM guardops.shape_object so
             WHERE so.picture_id = v_after_pic
               AND so.account_id = v_account_id
               AND guardops.name_without_arguments(so.object_name) = san.object_name
               AND (san.schema_name = '' OR so.schema_name = san.schema_name)
          )
      END
    );

  -- ADDED branch: byte-identical to live
  RETURN QUERY
  SELECT
    'ADDED'::text,
    obj.name,
    COALESCE(
      (SELECT 'pic ' || sc.prev_picture_id::text
              || '->' || sc.picture_id::text
              || ': ' || sc.schema_name || '.' || sc.object_name
         FROM guardops.shape_change sc
        WHERE sc.prev_picture_id = v_before_pic
          AND sc.picture_id      = v_after_pic
          AND sc.change_kind     = 'APPEARED'
          AND sc.schema_name || '.' ||
              CASE WHEN lower(sc.object_kind) = 'function'
                   THEN guardops.name_without_arguments(sc.object_name)
                   ELSE sc.object_name END = obj.name
        LIMIT 1),
      'no shape record'
    )
  FROM unnest(COALESCE(v_added_objs, ARRAY[]::text[])) AS obj(name);

  -- DELETED branch: byte-identical to live
  RETURN QUERY
  SELECT
    'DELETED'::text,
    obj.name,
    COALESCE(
      (SELECT 'pic ' || sc.prev_picture_id::text
              || '->' || sc.picture_id::text
              || ': ' || sc.schema_name || '.' || sc.object_name
         FROM guardops.shape_change sc
        WHERE sc.prev_picture_id = v_before_pic
          AND sc.picture_id      = v_after_pic
          AND sc.change_kind     = 'GONE'
          AND sc.schema_name || '.' ||
              CASE WHEN lower(sc.object_kind) = 'function'
                   THEN guardops.name_without_arguments(sc.object_name)
                   ELSE sc.object_name END = obj.name
        LIMIT 1),
      'no shape record'
    )
  FROM unnest(COALESCE(v_deleted_objs, ARRAY[]::text[])) AS obj(name);

END;
$function$
;
