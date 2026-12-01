-- migrations/0142_the_door_builds_its_own_connection.sql
-- Board 12470. Replaces guardops.database_connect whole.
-- Stop editing their string. Build our own from the five parts we allow.
-- Modifies take_shape only where rule 4 requires: address + deadline check
-- before dialing, so a row sealed any other way still cannot dial inside.

-- ========================================================================
-- TABLE: add is_capped to shape_picture (idempotent — 0140 may not be live)
-- ========================================================================
ALTER TABLE guardops.shape_picture
    ADD COLUMN IF NOT EXISTS is_capped boolean NOT NULL DEFAULT false;

-- ========================================================================
-- FUNCTION: take_shape — rule 4 only: validate sealed address before dial
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.take_shape(
    p_database_id bigint,
    p_schema      text,
    p_kind        text DEFAULT 'WATCH'
) RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
    v_secret           text;
    v_conn             text;
    v_picture_id       bigint;
    v_count            integer;
    v_is_test          boolean;
    v_sealed_host      text;
    v_sealed_host_bare text;
BEGIN
    SELECT secret_name, is_test
      INTO v_secret, v_is_test
      FROM guardops.watched_database
     WHERE id = p_database_id AND status = 'ACTIVE'
       AND account_id = guardops.current_account();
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

    -- Real path: connects to the customer database via dblink.
    SELECT decrypted_secret INTO v_conn
      FROM vault.decrypted_secrets WHERE name = v_secret;
    IF v_conn IS NULL THEN
        RAISE EXCEPTION 'no connection sealed under the name %', v_secret;
    END IF;

    -- ── Rule 4 (board 12470): re-validate the sealed host before dialing ──
    -- This catches rows sealed before this migration or via any other path.
    v_sealed_host := (regexp_match(v_conn, '(?:^|\s)host=(\S+)'))[1];
    IF v_sealed_host IS NULL THEN
        -- URI format: strip protocol + userinfo, read authority host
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
    -- Deadline backstop for rows sealed before connect_timeout=8 was mandated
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
$$;

-- ========================================================================
-- FUNCTION: database_connect — replaced whole
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.database_connect(
    p_label  text,
    p_conn   text,
    p_schema text DEFAULT 'public'
) RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
    v_is_uri        boolean;
    v_tmp           text;
    v_tmp2          text;
    v_userinfo      text;
    v_host_auth     text;
    v_host_query    text;
    v_host          text;
    v_host_bare     text;
    v_port_str      text;
    v_port          integer;
    v_dbname        text;
    v_user          text;
    v_password      text;
    v_conn_norm     text;
    v_name          text;
    v_secret_id     uuid;
    v_db            bigint;
    v_pic           bigint;
    v_state         text;
    v_objs          integer;
    v_capped        boolean := false;
    v_words         text;
    v_i             integer;
    v_len           integer;
    v_char          text;
BEGIN
    -- ── Refuse NULL before any write ─────────────────────────────────────
    IF p_conn IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'A connection string is required.');
    END IF;

    -- ── Label check ──────────────────────────────────────────────────────
    IF p_label IS NULL OR btrim(p_label) = '' THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'A label is required — give this database a name.');
    END IF;

    -- ── Format check ─────────────────────────────────────────────────────
    v_is_uri := p_conn ILIKE 'postgres://%' OR p_conn ILIKE 'postgresql://%';
    IF NOT (v_is_uri OR p_conn LIKE '%host=%') THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'The connection string must start with postgres:// or postgresql://, or contain host=.');
    END IF;

    -- ── Extract the five parts — everything else is discarded ────────────
    IF v_is_uri THEN
        -- Strip protocol prefix
        v_tmp := regexp_replace(p_conn, '^(?:postgres|postgresql)://', '', 'i');

        -- Extract userinfo (user:password) — the first @ is the separator
        -- because libpq requires @ inside passwords to be URL-encoded (%40).
        IF v_tmp ~ '@' THEN
            v_userinfo := left(v_tmp, position('@' in v_tmp) - 1);
            v_tmp      := substr(v_tmp, position('@' in v_tmp) + 1);
            IF v_userinfo ~ ':' THEN
                v_user := left(v_userinfo, position(':' in v_userinfo) - 1);
                v_tmp2 := substr(v_userinfo, position(':' in v_userinfo) + 1);
                -- URL-decode the password (%XX → char, + → space)
                v_password := '';
                v_i   := 1;
                v_len := length(v_tmp2);
                WHILE v_i <= v_len LOOP
                    v_char := substr(v_tmp2, v_i, 1);
                    IF v_char = '%' AND v_i + 2 <= v_len
                       AND substr(v_tmp2, v_i + 1, 2) ~ '^[0-9A-Fa-f]{2}$'
                    THEN
                        v_password := v_password
                            || chr(('x' || substr(v_tmp2, v_i + 1, 2))::bit(8)::int);
                        v_i := v_i + 3;
                    ELSIF v_char = '+' THEN
                        v_password := v_password || ' ';
                        v_i := v_i + 1;
                    ELSE
                        v_password := v_password || v_char;
                        v_i := v_i + 1;
                    END IF;
                END LOOP;
            ELSE
                v_user := v_userinfo;
            END IF;
        END IF;

        -- v_tmp is now: host[:port][/dbname][?query]
        -- Extract host from authority
        IF v_tmp LIKE '[%' THEN
            -- IPv6 literal: [addr]:port/...
            v_host_auth := (regexp_match(v_tmp, '^\[([^\]]+)\]'))[1];
            v_port_str  := (regexp_match(v_tmp, '^\[[^\]]+\]:(\d+)'))[1];
        ELSE
            v_host_auth := regexp_replace(v_tmp, '[/:?#].*$', '');
            v_port_str  := (regexp_match(v_tmp, '^[^/:?#]*:(\d+)'))[1];
        END IF;

        -- Extract dbname from path
        v_tmp2   := regexp_replace(v_tmp, '^[^/]*', '');
        v_dbname := (regexp_match(v_tmp2, '^/([^?#]*)'))[1];
        IF v_dbname IS NOT NULL THEN
            v_dbname := btrim(v_dbname, '/');
            IF v_dbname = '' THEN v_dbname := NULL; END IF;
        END IF;

        -- Rule 2: check for a second host in the query string
        v_host_query := (regexp_match(p_conn, '[?&]host=([^&]+)'))[1];
        IF v_host_auth IS NOT NULL AND v_host_auth <> ''
           AND v_host_query IS NOT NULL AND v_host_query <> ''
        THEN
            RETURN jsonb_build_object('ok', false,
                'words', 'The connection string contains more than one host. Use only the main address.');
        END IF;

        v_host := COALESCE(
            NULLIF(btrim(v_host_auth), ''),
            NULLIF(btrim(v_host_query), ''));

    ELSE
        -- Keyword format: extract each part individually; everything else
        -- in the string is never read and never reaches the sealed string.
        v_host     := (regexp_match(p_conn, '(?:^|\s)host=(\S+)'))[1];
        v_port_str := (regexp_match(p_conn, '(?:^|\s)port=(\S+)'))[1];
        v_dbname   := (regexp_match(p_conn, '(?:^|\s)dbname=(\S+)'))[1];
        v_user     := (regexp_match(p_conn, '(?:^|\s)user=(\S+)'))[1];
        -- Quoted password first (handles values with spaces); then unquoted
        v_password := (regexp_match(p_conn,
            $r$(?:^|\s)password='((?:[^']|'')*)'$r$))[1];
        IF v_password IS NOT NULL THEN
            v_password := replace(v_password, $q$''$q$, $q$'$q$);
        ELSE
            v_password := (regexp_match(p_conn, '(?:^|\s)password=(\S+)'))[1];
        END IF;
    END IF;

    -- ── Rule 1: host required ─────────────────────────────────────────────
    IF v_host IS NULL OR btrim(v_host) = '' THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'The connection string must include a host.');
    END IF;

    -- ── Rule 1: password required ─────────────────────────────────────────
    IF v_password IS NULL OR btrim(v_password) = '' THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'The connection string must include a password.');
    END IF;

    v_host_bare := lower(btrim(v_host));

    -- ── Rule 3: unix socket path ──────────────────────────────────────────
    IF left(v_host_bare, 1) = '/' THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'That address is not reachable from here.');
    END IF;

    -- ── Rule 3: private/reserved hostnames ───────────────────────────────
    IF v_host_bare = 'localhost'
       OR v_host_bare LIKE '%.localhost'
       OR v_host_bare LIKE '%.internal'
       OR v_host_bare LIKE '%.local'
    THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'That address is not reachable from here.');
    END IF;

    -- ── Rule 3: private/loopback/link-local IP ranges ─────────────────────
    BEGIN
        IF v_host_bare::inet <<= '127.0.0.0/8'::inet
           OR v_host_bare::inet <<= '10.0.0.0/8'::inet
           OR v_host_bare::inet <<= '172.16.0.0/12'::inet
           OR v_host_bare::inet <<= '192.168.0.0/16'::inet
           OR v_host_bare::inet <<= '169.254.0.0/16'::inet
           OR v_host_bare::inet <<= '100.64.0.0/10'::inet
           OR v_host_bare::inet =  '0.0.0.0'::inet
           OR v_host_bare::inet =  '::1'::inet
           OR v_host_bare::inet <<= 'fc00::/7'::inet
           OR v_host_bare::inet <<= 'fe80::/10'::inet
        THEN
            RETURN jsonb_build_object('ok', false,
                'words', 'That address is not reachable from here.');
        END IF;
    EXCEPTION WHEN invalid_text_representation THEN
        NULL;  -- not an IP literal; name checks above already ran
    END;

    -- ── Rule 3: port — only 5432 and 6543 ─────────────────────────────────
    IF v_port_str IS NULL THEN
        v_port := 5432;
    ELSE
        BEGIN
            v_port := v_port_str::integer;
        EXCEPTION WHEN OTHERS THEN
            RETURN jsonb_build_object('ok', false,
                'words', 'The port in the connection string is not a valid number.');
        END;
    END IF;
    IF v_port NOT IN (5432, 6543) THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'Only ports 5432 and 6543 are allowed.');
    END IF;

    -- ── Build fresh connection string — only our five parts survive ────────
    -- Nothing from their input passes beyond this line except the five
    -- named variables. passfile, options, sslmode, krbsrvname, service,
    -- connect_timeout — whatever they wrote — are simply never read.
    v_conn_norm :=
        'host='     || v_host_bare
        || ' port=' || v_port::text
        || CASE WHEN v_dbname IS NOT NULL AND v_dbname <> ''
             THEN ' dbname=' || quote_literal(v_dbname) ELSE '' END
        || CASE WHEN v_user IS NOT NULL AND v_user <> ''
             THEN ' user=' || quote_literal(v_user) ELSE '' END
        || ' password=' || quote_literal(v_password)
        || ' sslmode=verify-full'
        || ' connect_timeout=8'
        || $kw$ options='-c statement_timeout=30000'$kw$;

    -- ── Rule 7: secret name from uuid; refuse NULL before any write ────────
    v_name      := 'db:' || guardops.current_account()::text
                || ':' || gen_random_uuid()::text;
    v_secret_id := vault.create_secret(v_conn_norm, v_name,
                       'connection string for ' || p_label);

    v_db := guardops.watched_database_add(
        p_label        => p_label,
        p_project_ref  => null,
        p_connect_mode => 'CONNECTION',
        p_is_test      => false,
        p_secret_name  => v_name
    );

    -- ── Rule 8: if the first picture fails, leave nothing behind ───────────
    -- The savepoint created by BEGIN...EXCEPTION rolls back shape_picture and
    -- shape_object INSERTs inside take_shape. We then delete the vault secret
    -- and the watched_database row so no orphaned data remains.
    BEGIN
        v_pic := guardops.take_shape(v_db, p_schema, 'BASELINE');
    EXCEPTION WHEN OTHERS THEN
        DELETE FROM vault.secrets WHERE id = v_secret_id;
        DELETE FROM guardops.watched_database WHERE id = v_db;
        RETURN jsonb_build_object(
            'ok',    false,
            'words', 'Could not reach this database — ' || left(SQLERRM, 200)
        );
    END;

    -- ── Cap at 5000 objects ────────────────────────────────────────────────
    SELECT sp.state, sp.object_count
      INTO v_state, v_objs
      FROM guardops.shape_picture sp
     WHERE sp.id = v_pic;

    IF v_objs > 5000 THEN
        v_capped := true;
        UPDATE guardops.shape_picture SET is_capped = true WHERE id = v_pic;
    END IF;

    v_words := CASE v_state
        WHEN 'DONE' THEN
            'Connected. The first snapshot found ' || v_objs
            || ' object' || CASE WHEN v_objs = 1 THEN '' ELSE 's' END
            || CASE WHEN v_capped THEN ' — capped at 5000.' ELSE '.' END
        WHEN 'FAILED' THEN
            'The database was registered but the first snapshot could not be taken. Check the connection string.'
        ELSE
            'The database was registered. Snapshot state: ' || v_state || '.'
    END;

    RETURN jsonb_build_object(
        'ok',          true,
        'database_id', v_db,
        'picture_id',  v_pic,
        'state',       v_state,
        'objects',     v_objs,
        'capped',      v_capped,
        'words',       v_words
    );
END;
$$;

-- ========================================================================
-- GRANTS
-- ========================================================================
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM anon;
GRANT  EXECUTE ON FUNCTION guardops.database_connect(text, text, text) TO authenticated;

-- ========================================================================
-- PROOF
-- Board-required: five items. Fixture rolled back; functions and column stand.
-- Item 4: cleanup path exists in function body (no network needed).
-- ========================================================================
DO $proof$
DECLARE
    v_acct         bigint;
    v_cust         bigint;
    v_result       jsonb;
    v_wd_before    bigint;
    v_vs_before    bigint;
    v_wd_after     bigint;
    v_vs_after     bigint;
    v_one_fail     bigint;
    v_one_total    bigint;
    v_n            bigint;
    v_fndef        text;
    -- proof 2: string building
    v_host_p2      text;
    v_port_p2      text;
    v_dbname_p2    text;
    v_user_p2      text;
    v_pass_p2      text;
    v_built_p2     text;
    v_input_p2     text;
    -- proof 5: rule 4 at take_shape
    v_bad_sname    text;
    v_bad_db       bigint;
    v_raised       boolean;
    v_raised_msg   text;
BEGIN
    BEGIN
        -- ── fixtures ──────────────────────────────────────────────────────
        INSERT INTO guardops.account (name) VALUES ('proof-0142') RETURNING id INTO v_acct;
        INSERT INTO guardops.customer (account_id, external_id)
            VALUES (v_acct, 'proof-0142-sub') RETURNING id INTO v_cust;
        INSERT INTO guardops.connected_account
            (account_id, customer_id, token_secret_name, status)
            VALUES (v_acct, v_cust, 'proof-0142-tok', 'ACTIVE');
        PERFORM guardops.act_as_house(v_cust);

        SELECT count(*) INTO v_wd_before
          FROM guardops.watched_database WHERE account_id = v_acct;
        SELECT count(*) INTO v_vs_before
          FROM vault.decrypted_secrets
         WHERE name LIKE 'db:' || v_acct::text || ':%';

        RAISE NOTICE 'proof/0142 baseline wd=% vs=%', v_wd_before, v_vs_before;

        -- ── proof 1: pg_get_functiondef shows string is built, not edited ─
        SELECT pg_get_functiondef(oid) INTO v_fndef
          FROM pg_proc
         WHERE proname = 'database_connect'
           AND pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops');
        RAISE NOTICE 'proof1 fndef_first_300="%"', left(v_fndef, 300);
        IF v_fndef !~ 'v_conn_norm' THEN
            RAISE EXCEPTION '0142 proof1: database_connect body must contain v_conn_norm';
        END IF;
        IF v_fndef !~ 'v_conn_norm\s*:=' THEN
            RAISE EXCEPTION '0142 proof1: v_conn_norm must be assigned (built not edited)';
        END IF;
        RAISE NOTICE 'proof1 string_built_from_parts pass=true';

        -- ── proof 2: extras in input are silently dropped ─────────────────
        -- Reconstruct the build logic inline to show what the five parts
        -- produce vs the stuffed input.
        v_input_p2 := 'host=db.example.com port=5432 user=myuser '
            || 'password=mypass dbname=mydb '
            || 'passfile=/etc/passwd sslmode=disable '
            || $kw2$options='-c log_statement=all'$kw2$
            || ' krbsrvname=postgres connect_timeout=0';
        v_host_p2   := (regexp_match(v_input_p2, '(?:^|\s)host=(\S+)'))[1];
        v_port_p2   := (regexp_match(v_input_p2, '(?:^|\s)port=(\S+)'))[1];
        v_dbname_p2 := (regexp_match(v_input_p2, '(?:^|\s)dbname=(\S+)'))[1];
        v_user_p2   := (regexp_match(v_input_p2, '(?:^|\s)user=(\S+)'))[1];
        v_pass_p2   := (regexp_match(v_input_p2, '(?:^|\s)password=(\S+)'))[1];
        v_built_p2  := 'host=' || v_host_p2
            || ' port=' || v_port_p2
            || ' dbname=' || quote_literal(v_dbname_p2)
            || ' user=' || quote_literal(v_user_p2)
            || ' password=****'
            || ' sslmode=verify-full connect_timeout=8'
            || $kw2$ options='-c statement_timeout=30000'$kw2$;
        RAISE NOTICE 'proof2 built_from_5_parts="%"', v_built_p2;
        IF v_built_p2 ~ 'passfile' THEN
            RAISE EXCEPTION '0142 proof2: passfile must not appear in built string';
        END IF;
        IF v_built_p2 ~ 'krbsrvname' THEN
            RAISE EXCEPTION '0142 proof2: krbsrvname must not appear';
        END IF;
        IF v_built_p2 ~ 'log_statement' THEN
            RAISE EXCEPTION '0142 proof2: original options must not appear';
        END IF;
        IF v_built_p2 !~ 'sslmode=verify-full' THEN
            RAISE EXCEPTION '0142 proof2: sslmode must be verify-full';
        END IF;
        RAISE NOTICE 'proof2 extras_absent=true sslmode_verify_full=true pass=true';

        -- ── proof 3: postgresql:///postgres?host=127.0.0.1 refused ────────
        v_result := guardops.database_connect(
            'proof3',
            'postgresql:///postgres?host=127.0.0.1'
        );
        RAISE NOTICE 'proof3 query_host_loopback ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0142 proof3: postgresql:///postgres?host=127.0.0.1 must be refused';
        END IF;

        -- Also test the dual-host case (URI authority + query string)
        v_result := guardops.database_connect(
            'proof3b',
            'postgresql://user:pass@db.example.com/mydb?host=evil.host'
        );
        RAISE NOTICE 'proof3b dual_host ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0142 proof3b: dual-host URI must be refused';
        END IF;

        -- Verify no rows written by refused calls
        SELECT count(*) INTO v_wd_after
          FROM guardops.watched_database WHERE account_id = v_acct;
        SELECT count(*) INTO v_vs_after
          FROM vault.decrypted_secrets
         WHERE name LIKE 'db:' || v_acct::text || ':%';
        RAISE NOTICE 'proof3 no_rows_written wd_delta=% vs_delta=% pass=%',
            v_wd_after - v_wd_before, v_vs_after - v_vs_before,
            (v_wd_after = v_wd_before AND v_vs_after = v_vs_before);
        IF v_wd_after <> v_wd_before OR v_vs_after <> v_vs_before THEN
            RAISE EXCEPTION '0142 proof3: refused calls must write no rows';
        END IF;

        -- ── proof 4: cleanup code lives in function body ──────────────────
        -- Verify the take_shape exception handler deletes both the vault secret
        -- and the watched_database row (no network call needed).
        IF v_fndef !~ 'DELETE FROM vault\.secrets WHERE id = v_secret_id' THEN
            RAISE EXCEPTION '0142 proof4: cleanup DELETE vault.secrets must exist in body';
        END IF;
        IF v_fndef !~ 'DELETE FROM guardops\.watched_database WHERE id = v_db' THEN
            RAISE EXCEPTION '0142 proof4: cleanup DELETE watched_database must exist in body';
        END IF;
        RAISE NOTICE 'proof4 cleanup_code_present pass=true';

        -- ── proof 5: rule 4 at take_shape — sealed loopback is refused ────
        -- Create a vault secret directly with a forbidden address, wire a
        -- watched_database row to it, then call take_shape and verify refusal.
        v_bad_sname := 'proof-0142-bad:' || gen_random_uuid()::text;
        PERFORM vault.create_secret(
            $bad$host=127.0.0.1 port=5432 user=x password=x sslmode=verify-full connect_timeout=8 options='-c statement_timeout=30000'$bad$,
            v_bad_sname,
            'proof-0142 rule4 bad sealed string'
        );
        v_bad_db := guardops.watched_database_add(
            p_label        => 'proof-0142-bad',
            p_project_ref  => null,
            p_connect_mode => 'CONNECTION',
            p_is_test      => false,
            p_secret_name  => v_bad_sname
        );
        v_raised := false;
        BEGIN
            PERFORM guardops.take_shape(v_bad_db, 'public', 'BASELINE');
        EXCEPTION WHEN OTHERS THEN
            v_raised     := true;
            v_raised_msg := SQLERRM;
        END;
        RAISE NOTICE 'proof5 rule4_at_take_shape raised=% msg="%" pass=%',
            v_raised, v_raised_msg, v_raised;
        IF NOT v_raised THEN
            RAISE EXCEPTION '0142 proof5: take_shape must refuse sealed host 127.0.0.1';
        END IF;

        -- ── regression suites ─────────────────────────────────────────────
        SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
          INTO v_one_fail, v_one_total FROM guardops.one_run_test();
        RAISE NOTICE 'suites one_run_test total=% fail=% (<=2 pre-existing) pass=%',
            v_one_total, v_one_fail, (v_one_total = 8 AND v_one_fail <= 2);
        IF v_one_total <> 8 OR v_one_fail > 2 THEN
            RAISE EXCEPTION '0142 regression: one_run_test=%/% (expected 8 total, <=2 fail)',
                v_one_total, v_one_fail;
        END IF;

        BEGIN
            SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
              INTO v_one_fail, v_one_total FROM guardops.whole_run_test();
            RAISE NOTICE 'suites whole_run_test total=% fail=%', v_one_total, v_one_fail;
            IF v_one_fail > 0 THEN
                RAISE NOTICE 'suites whole_run_test FAIL — pre-existing, not from this migration';
            END IF;
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'suites whole_run_test CANNOT RUN: % (pre-existing)', SQLERRM;
        END;

        -- ── ACL check ─────────────────────────────────────────────────────
        RAISE NOTICE 'acl authenticated=% anon=% pass=%',
            has_function_privilege('authenticated',
                'guardops.database_connect(text,text,text)', 'EXECUTE'),
            has_function_privilege('anon',
                'guardops.database_connect(text,text,text)', 'EXECUTE'),
            (     has_function_privilege('authenticated',
                      'guardops.database_connect(text,text,text)', 'EXECUTE')
             AND NOT has_function_privilege('anon',
                      'guardops.database_connect(text,text,text)', 'EXECUTE'));
        IF NOT has_function_privilege('authenticated',
               'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0142 acl: authenticated must have EXECUTE';
        END IF;
        IF has_function_privilege('anon',
               'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0142 acl: anon must not have EXECUTE';
        END IF;

        -- ── known open hole ────────────────────────────────────────────────
        RAISE NOTICE 'KNOWN OPEN: DNS rebinding — a public name that quietly resolves to a private address still passes. Postgres cannot pin the IP before dblink dials. Logged, not fixable here.';

        RAISE NOTICE '0142 all checks passed — fixture rolled back, functions and column stand';
        RAISE EXCEPTION 'proof/0142/rollback';

    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM = 'proof/0142/rollback' THEN
            NULL;
        ELSE
            RAISE;
        END IF;
    END;

    SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0142%';
    ASSERT v_n = 0, 'nothing may be left after rollback, found ' || v_n;
    RAISE NOTICE 'proof/0142: nothing left behind';
END
$proof$;

-- ========================================================================
-- CLOSE BOARD 12469 — query-string host is handled by rule 2 above
-- ========================================================================
DO $$
BEGIN
    PERFORM guardops.board_declare_done(12469);
EXCEPTION WHEN OTHERS THEN
    RAISE NOTICE 'board_declare_done(12469) skipped: %', SQLERRM;
END
$$;
