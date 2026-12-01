-- migrations/0152_pick_token_and_signed_shape.sql
-- Board 12551. Supporting infrastructure for the SIGNED database pick flow:
--   1. pick_token table (same shape as site_handoff, 15-minute expiry)
--   2. pick_token_consume_handoff: atomically consume a site_handoff and
--      return the info the edge function needs to list projects and mint a pick token
--   3. pick_token_make / pick_token_take: one-use token lifecycle
--   4. take_shape: SIGNED path that creates a placeholder picture without dblink
--   5. Public wrappers for all functions the edge function calls via clean.rpc()

-- ============================================================
-- TABLE: guardops.pick_token
-- ============================================================
CREATE TABLE IF NOT EXISTS guardops.pick_token (
    id                   bigserial PRIMARY KEY,
    code_hash            text        NOT NULL,
    connected_account_id bigint      NOT NULL
        REFERENCES guardops.connected_account(id),
    created_at           timestamptz NOT NULL DEFAULT now(),
    expires_at           timestamptz NOT NULL DEFAULT now() + interval '15 minutes',
    used_at              timestamptz
);

-- ============================================================
-- FUNCTION: guardops.pick_token_consume_handoff
-- Consumes a site_handoff (one-use) and returns the connected-account
-- details the edge function needs to read the OAuth token and mint a
-- pick token.  Service-role only: not exposed to anon.
-- ============================================================
CREATE OR REPLACE FUNCTION guardops.pick_token_consume_handoff(p_code_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_hand   record;
  v_ca     record;
  v_orgs   jsonb;
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RETURN jsonb_build_object('ok', false, 'why', 'invalid code');
  END IF;

  SELECT id, used_at, expires_at, connected_account_id
    INTO v_hand
    FROM guardops.site_handoff
   WHERE code_hash = p_code_hash
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'no such code');
  END IF;
  IF v_hand.used_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'why', 'already used');
  END IF;
  IF clock_timestamp() >= v_hand.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too late');
  END IF;

  UPDATE guardops.site_handoff
     SET used_at = clock_timestamp()
   WHERE id = v_hand.id;

  SELECT ca.customer_id, ca.account_id, ca.token_secret_name
    INTO v_ca
    FROM guardops.connected_account ca
   WHERE ca.id     = v_hand.connected_account_id
     AND ca.status = 'ACTIVE';

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  SELECT jsonb_agg(co.org_id) INTO v_orgs
    FROM guardops.customer_org co
   WHERE co.customer_id = v_ca.customer_id;

  RETURN jsonb_build_object(
    'ok',                   true,
    'connected_account_id', v_hand.connected_account_id,
    'token_secret_name',    v_ca.token_secret_name,
    'customer_id',          v_ca.customer_id,
    'account_id',           v_ca.account_id,
    'org_ids',              COALESCE(v_orgs, '[]'::jsonb)
  );
END;
$function$;

REVOKE EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) TO postgres;

-- ============================================================
-- FUNCTION: guardops.pick_token_make
-- Stores the hash of a one-use pick token with a 15-minute expiry.
-- ============================================================
CREATE OR REPLACE FUNCTION guardops.pick_token_make(
    p_code_hash          text,
    p_connected_account_id bigint
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RAISE EXCEPTION 'pick_token_make: needs a proper code hash';
  END IF;
  INSERT INTO guardops.pick_token (code_hash, connected_account_id)
  VALUES (p_code_hash, p_connected_account_id);
  RETURN true;
END;
$function$;

REVOKE EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) TO postgres;

-- ============================================================
-- FUNCTION: guardops.pick_token_take
-- Atomically consumes a pick token (one-use).
-- Returns connected_account_id and token_secret_name on success.
-- ============================================================
CREATE OR REPLACE FUNCTION guardops.pick_token_take(p_code_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_tok  record;
  v_ca   record;
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RETURN jsonb_build_object('ok', false, 'why', 'invalid code');
  END IF;

  SELECT id, used_at, expires_at, connected_account_id
    INTO v_tok
    FROM guardops.pick_token
   WHERE code_hash = p_code_hash
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'no such code');
  END IF;
  IF v_tok.used_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'why', 'already used');
  END IF;
  IF clock_timestamp() >= v_tok.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too late');
  END IF;

  UPDATE guardops.pick_token
     SET used_at = clock_timestamp()
   WHERE id = v_tok.id;

  SELECT ca.account_id, ca.token_secret_name
    INTO v_ca
    FROM guardops.connected_account ca
   WHERE ca.id     = v_tok.connected_account_id
     AND ca.status = 'ACTIVE';

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  RETURN jsonb_build_object(
    'ok',                   true,
    'connected_account_id', v_tok.connected_account_id,
    'token_secret_name',    v_ca.token_secret_name,
    'account_id',           v_ca.account_id
  );
END;
$function$;

REVOKE EXECUTE ON FUNCTION guardops.pick_token_take(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_take(text) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_take(text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_take(text) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_take(text) TO postgres;

-- ============================================================
-- FUNCTION: guardops.take_shape (updated)
-- Adds SIGNED mode: bypasses the account-owner check (service-role
-- is the caller) and creates a placeholder picture without dblink.
-- ============================================================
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
           AND n.nspname = p_schema;

        GET DIAGNOSTICS v_count = ROW_COUNT;
        UPDATE guardops.shape_picture SET object_count = v_count WHERE id = v_picture_id;
        PERFORM guardops.shape_judge(v_picture_id);
        RETURN v_picture_id;
    END IF;

    -- SIGNED mode: placeholder picture — no dblink, account_id set explicitly
    -- (shape_picture.account_id DEFAULT calls current_account() which is not
    -- available in a service-role context, so we pass it from the row we just read)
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
        v_conn,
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
        $q$, p_schema, p_schema, p_schema)
    ) AS r(schema_name text, object_name text, object_kind text,
           column_shape jsonb, row_estimate bigint, bytes bigint);

    GET DIAGNOSTICS v_count = ROW_COUNT;
    UPDATE guardops.shape_picture SET object_count = v_count WHERE id = v_picture_id;

    RETURN v_picture_id;
END;
$function$;

-- ============================================================
-- PUBLIC WRAPPERS — service_role only, no anon exposure
-- ============================================================

-- pick_token_consume_handoff
CREATE OR REPLACE FUNCTION public.pick_token_consume_handoff(p_code_hash text)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_consume_handoff(p_code_hash); $$;
REVOKE EXECUTE ON FUNCTION public.pick_token_consume_handoff(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.pick_token_consume_handoff(text) FROM anon;
REVOKE EXECUTE ON FUNCTION public.pick_token_consume_handoff(text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.pick_token_consume_handoff(text) TO service_role;

-- pick_token_make
CREATE OR REPLACE FUNCTION public.pick_token_make(p_code_hash text, p_connected_account_id bigint)
RETURNS boolean
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_make(p_code_hash, p_connected_account_id); $$;
REVOKE EXECUTE ON FUNCTION public.pick_token_make(text, bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.pick_token_make(text, bigint) FROM anon;
REVOKE EXECUTE ON FUNCTION public.pick_token_make(text, bigint) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.pick_token_make(text, bigint) TO service_role;

-- pick_token_take
CREATE OR REPLACE FUNCTION public.pick_token_take(p_code_hash text)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_take(p_code_hash); $$;
REVOKE EXECUTE ON FUNCTION public.pick_token_take(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.pick_token_take(text) FROM anon;
REVOKE EXECUTE ON FUNCTION public.pick_token_take(text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.pick_token_take(text) TO service_role;

-- watched_database_add
CREATE OR REPLACE FUNCTION public.watched_database_add(
    p_label                text,
    p_project_ref          text    DEFAULT NULL,
    p_connect_mode         text    DEFAULT 'CONNECTION',
    p_is_test              boolean DEFAULT true,
    p_secret_name          text    DEFAULT NULL,
    p_connected_account_id bigint  DEFAULT NULL
)
RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$
  SELECT guardops.watched_database_add(
      p_label, p_project_ref, p_connect_mode,
      p_is_test, p_secret_name, p_connected_account_id
  );
$$;
REVOKE EXECUTE ON FUNCTION public.watched_database_add(text, text, text, boolean, text, bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.watched_database_add(text, text, text, boolean, text, bigint) FROM anon;
REVOKE EXECUTE ON FUNCTION public.watched_database_add(text, text, text, boolean, text, bigint) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.watched_database_add(text, text, text, boolean, text, bigint) TO service_role;

-- take_shape
CREATE OR REPLACE FUNCTION public.take_shape(
    p_database_id bigint,
    p_schema      text,
    p_kind        text DEFAULT 'WATCH'
)
RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.take_shape(p_database_id, p_schema, p_kind); $$;
REVOKE EXECUTE ON FUNCTION public.take_shape(bigint, text, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.take_shape(bigint, text, text) FROM anon;
REVOKE EXECUTE ON FUNCTION public.take_shape(bigint, text, text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.take_shape(bigint, text, text) TO service_role;
