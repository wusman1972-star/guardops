-- Board 12693: remove the space between -c and search_path= in the ELSE branch.
-- libpq parses keyword/value connection strings on spaces, so ' options=-c search_path='
-- was split into keyword "options" with value "-c" and an unknown keyword "search_path=".
-- The correct form is ' options=-csearch_path=' as a single keyword=value pair.

CREATE OR REPLACE FUNCTION guardops.take_shape(p_database_id bigint, p_schema text, p_kind text DEFAULT 'WATCH'::text)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_secret           text;
    v_conn             text;
    v_picture_id       bigint;
    v_count            integer;
    v_is_test          boolean;
    v_connect_mode     text;
    v_account_id       bigint;
    v_sealed_host      text;
    v_sealed_host_bare text;
    v_conn_pinned      text;
BEGIN
    SELECT secret_name, is_test, connect_mode, account_id
      INTO v_secret, v_is_test, v_connect_mode, v_account_id
      FROM guardops.watched_database
     WHERE id = p_database_id AND status = 'ACTIVE'
       AND (   account_id = guardops.current_account_or_null(false)
            OR connect_mode = 'SIGNED');
    IF NOT FOUND THEN
        RAISE EXCEPTION 'no active watched database with id % for this account', p_database_id;
    END IF;

    IF COALESCE(v_is_test, false) THEN
        INSERT INTO guardops.shape_picture (database_id, kind, watched_schema)
        VALUES (p_database_id,
                upper(coalesce(nullif(btrim(p_kind), ''), 'WATCH')),
                p_schema)
        RETURNING id INTO v_picture_id;

        INSERT INTO guardops.shape_object
            (picture_id, schema_name, object_name, object_kind,
             column_shape, row_estimate, bytes)
        SELECT v_picture_id,
               n.nspname::text,
               c.relname::text,
               CASE c.relkind
                   WHEN 'r' THEN 'table' WHEN 'p' THEN 'table'
                   WHEN 'v' THEN 'view'  WHEN 'm' THEN 'view'
               END::text,
               COALESCE(
                   (SELECT jsonb_agg(
                               jsonb_build_object(
                                   'name',     a.attname,
                                   'type',     pg_catalog.format_type(a.atttypid, a.atttypmod),
                                   'nullable', NOT (a.attnotnull OR COALESCE(t.typnotnull, false))
                               ) ORDER BY a.attnum)
                      FROM pg_catalog.pg_attribute a
                      LEFT JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
                     WHERE a.attrelid = c.oid
                       AND a.attnum > 0
                       AND NOT a.attisdropped),
                   '[]'::jsonb),
               c.reltuples::bigint,
               pg_catalog.pg_total_relation_size(c.oid)
          FROM pg_catalog.pg_class c
          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
         WHERE c.relkind IN ('r','p','v','m')
           AND n.nspname = p_schema
        UNION ALL
        SELECT v_picture_id,
               n.nspname::text,
               p.proname::text,
               'function'::text,
               jsonb_build_object(
                   'returns', pg_catalog.pg_get_function_result(p.oid),
                   'args',    pg_catalog.pg_get_function_arguments(p.oid),
                   'body',    pg_catalog.pg_get_functiondef(p.oid)
               ),
               0::bigint,
               0::bigint
          FROM pg_catalog.pg_proc p
          JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
         WHERE n.nspname = p_schema
           AND p.prokind <> 'a'
        UNION ALL
        SELECT v_picture_id,
               n.nspname::text,
               (c.relname || '.' || tg.tgname)::text,
               'trigger'::text,
               jsonb_build_object(
                   'on_table',   c.relname,
                   'trigger',    tg.tgname,
                   'definition', pg_catalog.pg_get_triggerdef(tg.oid),
                   'enabled',    tg.tgenabled::text
               ),
               0::bigint,
               0::bigint
          FROM pg_catalog.pg_trigger tg
          JOIN pg_catalog.pg_class c ON c.oid = tg.tgrelid
          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
         WHERE NOT tg.tgisinternal
           AND n.nspname = p_schema
        UNION ALL
        SELECT v_picture_id,
               n.nspname::text,
               (c.relname || '.' || con.conname)::text,
               'constraint'::text,
               jsonb_build_object(
                   'on_table',   c.relname,
                   'name',       con.conname,
                   'kind',       con.contype::text,
                   'definition', pg_catalog.pg_get_constraintdef(con.oid)
               ),
               0::bigint,
               0::bigint
          FROM pg_catalog.pg_constraint con
          JOIN pg_catalog.pg_class c ON c.oid = con.conrelid
          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname = p_schema
        UNION ALL
        SELECT v_picture_id,
               n.nspname::text,
               (c.relname || '.' || ic.relname)::text,
               'index'::text,
               jsonb_build_object(
                   'on_table',   c.relname,
                   'name',       ic.relname,
                   'unique',     ix.indisunique,
                   'primary',    ix.indisprimary,
                   'definition', pg_catalog.pg_get_indexdef(ix.indexrelid)
               ),
               0::bigint,
               0::bigint
          FROM pg_catalog.pg_index ix
          JOIN pg_catalog.pg_class c ON c.oid = ix.indrelid
          JOIN pg_catalog.pg_class ic ON ic.oid = ix.indexrelid
          JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
         WHERE n.nspname = p_schema;

        GET DIAGNOSTICS v_count = ROW_COUNT;
        UPDATE guardops.shape_picture SET object_count = v_count WHERE id = v_picture_id;
        PERFORM guardops.shape_judge(v_picture_id);
        RETURN v_picture_id;
    END IF;

    IF v_connect_mode = 'SIGNED' THEN
        INSERT INTO guardops.shape_picture
            (account_id, database_id, kind, watched_schema, source)
        VALUES
            (v_account_id,
             p_database_id,
             upper(coalesce(nullif(btrim(p_kind), ''), 'WATCH')),
             p_schema,
             'SIGNED')
        RETURNING id INTO v_picture_id;
        UPDATE guardops.shape_picture SET object_count = 0 WHERE id = v_picture_id;
        RETURN v_picture_id;
    END IF;

    SELECT decrypted_secret INTO v_conn
      FROM vault.decrypted_secrets WHERE name = v_secret;
    IF v_conn IS NULL THEN
        RAISE EXCEPTION 'no connection sealed under the name %', v_secret;
    END IF;

    v_sealed_host := (regexp_match(v_conn, '(?:^|\s)host=(\S+)'))[1];
    IF v_sealed_host IS NULL THEN
        v_sealed_host := (regexp_match(
            regexp_replace(v_conn, '^(?:postgres|postgresql)://[^@]*@?', '', 'i'),
            '^([^/:?#\[]+)'))[1];
    END IF;
    v_sealed_host_bare := lower(btrim(coalesce(v_sealed_host, '')));
    IF v_sealed_host_bare = ''
       OR left(v_sealed_host_bare, 1) = '/'
       OR v_sealed_host_bare = 'localhost'
       OR v_sealed_host_bare LIKE '%.localhost'
       OR v_sealed_host_bare LIKE '%.internal'
       OR v_sealed_host_bare LIKE '%.local'
    THEN
        RAISE EXCEPTION 'sealed connection points to a forbidden address';
    END IF;
    BEGIN
        IF v_sealed_host_bare::inet <<= '127.0.0.0/8'::inet
           OR v_sealed_host_bare::inet <<= '10.0.0.0/8'::inet
           OR v_sealed_host_bare::inet <<= '172.16.0.0/12'::inet
           OR v_sealed_host_bare::inet <<= '192.168.0.0/16'::inet
           OR v_sealed_host_bare::inet <<= '169.254.0.0/16'::inet
           OR v_sealed_host_bare::inet <<= '100.64.0.0/10'::inet
           OR v_sealed_host_bare::inet =  '0.0.0.0'::inet
           OR v_sealed_host_bare::inet =  '::1'::inet
           OR v_sealed_host_bare::inet <<= 'fc00::/7'::inet
           OR v_sealed_host_bare::inet <<= 'fe80::/10'::inet
        THEN
            RAISE EXCEPTION 'sealed connection points to a forbidden address';
        END IF;
    EXCEPTION
        WHEN invalid_text_representation THEN NULL;
        WHEN OTHERS THEN RAISE;
    END;
    SET LOCAL statement_timeout = '45000';

    -- Pin search_path on the remote session so pg_get_constraintdef emits
    -- fully-qualified names regardless of the remote server's default.
    v_conn_pinned := CASE
        WHEN v_conn ~* '^\s*postgres(ql)?://'
        THEN v_conn
             || CASE WHEN v_conn LIKE '%?%' THEN '&' ELSE '?' END
             || 'options=-c%20search_path%3D'
        ELSE v_conn || ' options=-csearch_path='
    END;

    INSERT INTO guardops.shape_picture (database_id, kind, watched_schema)
         VALUES (p_database_id,
                 upper(coalesce(nullif(btrim(p_kind), ''), 'WATCH')),
                 p_schema)
      RETURNING id INTO v_picture_id;

    INSERT INTO guardops.shape_object
        (picture_id, schema_name, object_name, object_kind,
         column_shape, row_estimate, bytes)
    SELECT v_picture_id,
           r.schema_name, r.object_name, r.object_kind,
           r.column_shape, r.row_estimate, r.bytes
    FROM extensions.dblink(
        v_conn_pinned,
        format($q$
            SELECT n.nspname::text,
                   c.relname::text,
                   CASE c.relkind
                       WHEN 'r' THEN 'table' WHEN 'p' THEN 'table'
                       WHEN 'v' THEN 'view'  WHEN 'm' THEN 'view'
                   END::text,
                   COALESCE(
                       (SELECT jsonb_agg(
                                   jsonb_build_object(
                                       'name',     a.attname,
                                       'type',     format_type(a.atttypid, a.atttypmod),
                                       'nullable', NOT (a.attnotnull OR COALESCE(t.typnotnull, false))
                                   ) ORDER BY a.attnum)
                          FROM pg_attribute a
                          LEFT JOIN pg_type t ON t.oid = a.atttypid
                         WHERE a.attrelid = c.oid
                           AND a.attnum > 0
                           AND NOT a.attisdropped),
                       '[]'::jsonb),
                   c.reltuples::bigint,
                   pg_total_relation_size(c.oid)
              FROM pg_class c
              JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE c.relkind IN ('r', 'p', 'v', 'm')
               AND n.nspname = %L
            UNION ALL
            SELECT n.nspname::text,
                   p.proname::text,
                   'function'::text,
                   jsonb_build_object(
                       'returns', pg_get_function_result(p.oid),
                       'args',    pg_get_function_arguments(p.oid),
                       'body',    pg_get_functiondef(p.oid)
                   ),
                   0::bigint,
                   0::bigint
              FROM pg_proc p
              JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname = %L
               AND p.prokind <> 'a'
            UNION ALL
            SELECT n.nspname::text,
                   (c.relname || '.' || t.tgname)::text,
                   'trigger'::text,
                   jsonb_build_object(
                       'on_table',   c.relname,
                       'trigger',    t.tgname,
                       'definition', pg_get_triggerdef(t.oid),
                       'enabled',    t.tgenabled::text
                   ),
                   0::bigint,
                   0::bigint
              FROM pg_trigger t
              JOIN pg_class c ON c.oid = t.tgrelid
              JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE NOT t.tgisinternal
               AND n.nspname = %L
            UNION ALL
            SELECT n.nspname::text,
                   (c.relname || '.' || con.conname)::text,
                   'constraint'::text,
                   jsonb_build_object(
                       'on_table',   c.relname,
                       'name',       con.conname,
                       'kind',       con.contype::text,
                       'definition', pg_get_constraintdef(con.oid)
                   ),
                   0::bigint,
                   0::bigint
              FROM pg_constraint con
              JOIN pg_class c ON c.oid = con.conrelid
              JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE n.nspname = %L
            UNION ALL
            SELECT n.nspname::text,
                   (c.relname || '.' || ic.relname)::text,
                   'index'::text,
                   jsonb_build_object(
                       'on_table', c.relname,
                       'name',     ic.relname,
                       'unique',   ix.indisunique,
                       'primary',  ix.indisprimary,
                       'definition', pg_get_indexdef(ix.indexrelid)
                   ),
                   0::bigint,
                   0::bigint
              FROM pg_index ix
              JOIN pg_class c ON c.oid = ix.indrelid
              JOIN pg_class ic ON ic.oid = ix.indexrelid
              JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE n.nspname = %L
        $q$, p_schema, p_schema, p_schema, p_schema, p_schema)
    ) AS r(schema_name text, object_name text, object_kind text,
           column_shape jsonb, row_estimate bigint, bytes bigint);

    GET DIAGNOSTICS v_count = ROW_COUNT;
    UPDATE guardops.shape_picture SET object_count = v_count WHERE id = v_picture_id;

    RETURN v_picture_id;
END;
$function$
;
