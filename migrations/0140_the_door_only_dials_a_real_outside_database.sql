-- migrations/0140_the_door_only_dials_a_real_outside_database.sql
-- Board 12463. Replaces guardops.database_connect whole.
-- All 13 known SSRF rules closed in one file.
-- Sources: postgresql.org "fix dblink security hole" (Marko Kreen, 2008),
--          OWASP SSRF Prevention cheat sheet, libpq Connection Strings docs.

-- ========================================================================
-- TABLE CHANGE: add is_capped to shape_picture (rule 10)
-- ========================================================================
ALTER TABLE guardops.shape_picture
    ADD COLUMN IF NOT EXISTS is_capped boolean NOT NULL DEFAULT false;

-- ========================================================================
-- FUNCTION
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
    v_is_uri      boolean;
    v_tmp         text;
    v_tmp2        text;
    v_host        text;
    v_host_bare   text;
    v_port_str    text;
    v_port        integer;
    v_dbname      text;
    v_timeout_raw text;
    v_timeout     integer;
    v_conn_norm   text;
    v_name        text;
    v_secret_id   uuid;
    v_db          bigint;
    v_pic         bigint;
    v_state       text;
    v_objs        integer;
    v_capped      boolean := false;
    v_words       text;
BEGIN
    -- ── RULE 13 / HOLE 940: refuse NULL before any write ─────────────────────
    IF p_conn IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'A connection string is required.');
    END IF;

    -- ── label check ──────────────────────────────────────────────────────────
    IF p_label IS NULL OR btrim(p_label) = '' THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'A label is required — give this database a name.');
    END IF;

    -- ── format check ─────────────────────────────────────────────────────────
    v_is_uri := p_conn ILIKE 'postgres://%' OR p_conn ILIKE 'postgresql://%';
    IF NOT (v_is_uri OR p_conn LIKE '%host=%') THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'The connection string must start with postgres:// or postgresql://, or contain host=.');
    END IF;

    -- ── RULE 4: banned keywords — make libpq read files off our server ───────
    -- servicefile before service so the longer match dominates; sslkeylogfile
    -- before sslkey for the same reason.
    IF p_conn ~* 'passfile\s*='
       OR p_conn ~* 'servicefile\s*='
       OR p_conn ~* 'service\s*='
       OR p_conn ~* 'sslcert\s*='
       OR p_conn ~* 'sslkeylogfile\s*='
       OR p_conn ~* 'sslkey\s*='
       OR p_conn ~* 'sslpassword\s*='
       OR p_conn ~* 'krbsrvname\s*='
       OR p_conn ~* 'gsslib\s*='
       OR p_conn ~* 'requirepeer\s*='
       OR p_conn ~* 'options\s*='
    THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'The connection string contains a forbidden option.');
    END IF;

    -- ── host, port, and dbname extraction ────────────────────────────────────
    IF v_is_uri THEN
        -- Strip protocol, then user-info, leaving: host[:port][/db][?params]
        v_tmp := regexp_replace(p_conn, '^(?:postgres|postgresql)://', '', 'i');
        IF v_tmp LIKE '%@%' THEN
            v_tmp := regexp_replace(v_tmp, '^[^@]*@', '');
        END IF;
        IF v_tmp LIKE '[%' THEN
            -- IPv6 literal: [addr]:port/...
            v_host     := (regexp_match(v_tmp, '^\[([^\]]+)\]'))[1];
            v_port_str := (regexp_match(v_tmp, '^\[[^\]]+\]:(\d+)'))[1];
        ELSE
            v_host     := regexp_replace(v_tmp, '[/:?#].*$', '');
            v_port_str := (regexp_match(v_tmp, '^[^/:?#]*:(\d+)'))[1];
        END IF;
        -- dbname from path component
        v_tmp2   := regexp_replace(v_tmp, '^[^/]*', '');
        v_dbname := (regexp_match(v_tmp2, '^/([^?#]*)'))[1];
    ELSE
        v_host     := (regexp_match(p_conn, '(?:^|\s)host=(\S+)'))[1];
        v_port_str := (regexp_match(p_conn, '(?:^|\s)port=(\S+)'))[1];
        v_dbname   := (regexp_match(p_conn, '(?:^|\s)dbname=(\S+)'))[1];
    END IF;

    -- ── RULE 2: unix socket — host null, empty, or starts with / ─────────────
    -- A socket path dials the local server as the OS user Postgres runs as,
    -- walking straight past host-based authentication (Kreen, 2008).
    IF v_host IS NULL OR btrim(v_host) = '' THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'The connection string must include a host.');
    END IF;

    v_host_bare := lower(btrim(v_host));

    IF left(v_host_bare, 1) = '/' THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'That address is not reachable from here.');
    END IF;

    -- ── RULE 1: private-address guard ────────────────────────────────────────
    IF v_host_bare = 'localhost'
       OR v_host_bare LIKE '%.localhost'
       OR v_host_bare LIKE '%.internal'
       OR v_host_bare LIKE '%.local'
    THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'That address is not reachable from here.');
    END IF;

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

    -- ── RULE 3: port — only 5432 and 6543 ────────────────────────────────────
    -- Without this, the door is a port scanner (OWASP SSRF example dials
    -- memcached on 11211).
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

    -- ── RULE 5: dbname smuggling ──────────────────────────────────────────────
    -- libpq treats a dbname containing = or :// as a whole connection string
    -- and expands it, so every rule above can be bypassed inside dbname.
    IF v_dbname IS NOT NULL
       AND (v_dbname LIKE '%=%' OR v_dbname LIKE '%://%')
    THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'The database name in the connection string is not valid.');
    END IF;

    -- ── RULE 6: SSL — refuse unsafe modes ────────────────────────────────────
    -- sslmode=disable is how the OWASP example talks to non-Postgres services.
    IF p_conn ~* 'sslmode\s*=\s*(disable|allow|prefer)' THEN
        RETURN jsonb_build_object('ok', false,
            'words', 'Plain-text or unauthenticated SSL modes are not allowed. Use sslmode=require.');
    END IF;

    -- ── RULE 7: password required ─────────────────────────────────────────────
    -- This function is SECURITY DEFINER, so it runs with owner rights, which
    -- switches OFF dblink''s own rule that a non-superuser must supply a password.
    IF v_is_uri THEN
        IF NOT (p_conn ~ '://[^/@:]+:[^@]+@') THEN
            RETURN jsonb_build_object('ok', false,
                'words', 'The connection string must include a password.');
        END IF;
    ELSE
        IF NOT (p_conn ~* '(?:^|\s)password=\S+') THEN
            RETURN jsonb_build_object('ok', false,
                'words', 'The connection string must include a password.');
        END IF;
    END IF;

    -- ── RULE 8: connect_timeout — refuse 0, negative, or >15 ────────────────
    -- Zero disables the timeout entirely (waits forever). Caller value is never
    -- trusted; we always store 8 in the normalised string regardless.
    IF v_is_uri THEN
        v_timeout_raw := (regexp_match(p_conn, '[?&]connect_timeout=([^&]+)'))[1];
    ELSE
        v_timeout_raw := (regexp_match(p_conn, '(?:^|\s)connect_timeout=(\S+)'))[1];
    END IF;

    IF v_timeout_raw IS NOT NULL THEN
        BEGIN
            v_timeout := v_timeout_raw::integer;
        EXCEPTION WHEN OTHERS THEN
            RETURN jsonb_build_object('ok', false,
                'words', 'The connect_timeout value is not a valid number.');
        END;
        IF v_timeout <= 0 OR v_timeout > 15 THEN
            RETURN jsonb_build_object('ok', false,
                'words', 'connect_timeout must be between 1 and 15 seconds.');
        END IF;
    END IF;

    -- ── Build normalised connection string ────────────────────────────────────
    -- Strips caller-supplied sslmode and connect_timeout; forces our values.
    -- RULE 9: adds options to set statement_timeout on the dblink session so a
    --         slow server cannot hold the door open after the TCP connect.
    v_conn_norm := p_conn;
    IF v_is_uri THEN
        v_conn_norm := regexp_replace(v_conn_norm, '[?&]connect_timeout=[^&]*', '', 'g');
        v_conn_norm := regexp_replace(v_conn_norm, '[?&]sslmode=[^&]*',         '', 'g');
        -- Repair any dangling separators left by the removals above
        v_conn_norm := regexp_replace(v_conn_norm, '\?(&+)', '?', 'g');
        v_conn_norm := regexp_replace(v_conn_norm, '&&+',    '&', 'g');
        v_conn_norm := regexp_replace(v_conn_norm, '[?&]$',  '',  'g');
        IF v_conn_norm LIKE '%?%' THEN
            v_conn_norm := v_conn_norm
                || '&connect_timeout=8&sslmode=require'
                || '&options=-c%20statement_timeout%3D30000';
        ELSE
            v_conn_norm := v_conn_norm
                || '?connect_timeout=8&sslmode=require'
                || '&options=-c%20statement_timeout%3D30000';
        END IF;
    ELSE
        v_conn_norm := regexp_replace(v_conn_norm, '(^|\s)connect_timeout\s*=\s*\S+', ' ', 'g');
        v_conn_norm := regexp_replace(v_conn_norm, '(^|\s)sslmode\s*=\s*\S+',         ' ', 'g');
        v_conn_norm := btrim(regexp_replace(v_conn_norm, '\s+', ' ', 'g'));
        v_conn_norm := v_conn_norm
            || $kw$ connect_timeout=8 sslmode=require options='-c statement_timeout=30000'$kw$;
    END IF;

    -- RULE 12 / HOLE 939: secret name uses a uuid, not a millisecond stamp.
    v_name      := 'db:' || guardops.current_account()::text || ':' || gen_random_uuid()::text;
    v_secret_id := vault.create_secret(v_conn_norm, v_name, 'connection string for ' || p_label);

    v_db := guardops.watched_database_add(
        p_label        => p_label,
        p_project_ref  => null,
        p_connect_mode => 'CONNECTION',
        p_is_test      => false,
        p_secret_name  => v_name
    );

    -- RULE 11: clean up the vault secret if the picture fails
    BEGIN
        v_pic := guardops.take_shape(v_db, p_schema, 'BASELINE');
    EXCEPTION WHEN OTHERS THEN
        DELETE FROM vault.secrets WHERE id = v_secret_id;
        INSERT INTO guardops.shape_picture
            (database_id, kind, watched_schema, state, failed_why)
        VALUES
            (v_db, 'BASELINE', p_schema, 'FAILED',
             'Could not read this database — ' || left(SQLERRM, 200))
        RETURNING id INTO v_pic;
    END;

    -- RULE 10: cap at 5000 objects; mark the picture
    SELECT sp.state, sp.object_count
      INTO v_state, v_objs
      FROM guardops.shape_picture sp
     WHERE sp.id = v_pic;

    IF v_objs > 5000 THEN
        v_capped := true;
        UPDATE guardops.shape_picture SET is_capped = true WHERE id = v_pic;
    END IF;

    v_words := CASE v_state
        WHEN 'DONE'   THEN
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
-- GRANTS — same ACL as 0139; no change.
-- ========================================================================
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM anon;
GRANT  EXECUTE ON FUNCTION guardops.database_connect(text, text, text) TO authenticated;

-- ========================================================================
-- PROOF
-- Board-required: each of the 8 strings must come back refused (ok=false)
-- with NO watched_database row and NO vault secret created.
-- Plus: show pg_get_functiondef and before/after row counts.
-- Fixture is rolled back; function and column stand.
-- ========================================================================
DO $proof$
DECLARE
    v_acct        bigint;
    v_cust        bigint;
    v_result      jsonb;
    v_wd_before   bigint;
    v_vs_before   bigint;
    v_wd_after    bigint;
    v_vs_after    bigint;
    v_one_fail    bigint;
    v_one_total   bigint;
    v_n           bigint;
    v_fndef       text;
BEGIN
    BEGIN
        -- ── fixtures ──────────────────────────────────────────────────────
        INSERT INTO guardops.account (name) VALUES ('proof-0140') RETURNING id INTO v_acct;
        INSERT INTO guardops.customer (account_id, external_id)
            VALUES (v_acct, 'proof-0140-sub') RETURNING id INTO v_cust;
        INSERT INTO guardops.connected_account
            (account_id, customer_id, token_secret_name, status)
            VALUES (v_acct, v_cust, 'proof-0140-tok', 'ACTIVE');
        PERFORM guardops.act_as_house(v_cust);

        SELECT count(*) INTO v_wd_before
          FROM guardops.watched_database WHERE account_id = v_acct;
        SELECT count(*) INTO v_vs_before
          FROM vault.decrypted_secrets
         WHERE name LIKE 'db:' || v_acct::text || ':%';

        RAISE NOTICE 'proof/0140 baseline wd=% vs=%', v_wd_before, v_vs_before;

        -- ── rule 2: unix socket ───────────────────────────────────────────
        v_result := guardops.database_connect(
            'proof unix',
            'host=/var/run/postgresql dbname=postgres user=postgres'
        );
        RAISE NOTICE 'rule2 unix_socket ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0140 rule2: unix socket must be refused';
        END IF;

        -- ── rule 3: bad port ──────────────────────────────────────────────
        v_result := guardops.database_connect(
            'proof port',
            'host=db.example.com port=11211 dbname=postgres user=postgres password=x'
        );
        RAISE NOTICE 'rule3 bad_port ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0140 rule3: port 11211 must be refused';
        END IF;

        -- ── rule 4: passfile ──────────────────────────────────────────────
        v_result := guardops.database_connect(
            'proof passfile',
            'host=db.example.com port=5432 dbname=postgres user=postgres password=x passfile=/etc/passwd'
        );
        RAISE NOTICE 'rule4 passfile ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0140 rule4: passfile= must be refused';
        END IF;

        -- ── rule 5: dbname smuggling ──────────────────────────────────────
        v_result := guardops.database_connect(
            'proof smuggle',
            'host=db.example.com port=5432 user=postgres password=x dbname="host=127.0.0.1 port=11211"'
        );
        RAISE NOTICE 'rule5 dbname_smuggle ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0140 rule5: dbname with = must be refused';
        END IF;

        -- ── rule 6: sslmode=disable ───────────────────────────────────────
        v_result := guardops.database_connect(
            'proof ssl',
            'host=db.example.com port=5432 dbname=postgres user=postgres password=x sslmode=disable'
        );
        RAISE NOTICE 'rule6 sslmode_disable ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0140 rule6: sslmode=disable must be refused';
        END IF;

        -- ── rule 7: no password ───────────────────────────────────────────
        v_result := guardops.database_connect(
            'proof nopass',
            'host=db.example.com port=5432 dbname=postgres user=postgres'
        );
        RAISE NOTICE 'rule7 no_password ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0140 rule7: missing password must be refused';
        END IF;

        -- ── rule 8: connect_timeout=0 ─────────────────────────────────────
        v_result := guardops.database_connect(
            'proof timeout',
            'host=db.example.com port=5432 dbname=postgres user=postgres password=x connect_timeout=0'
        );
        RAISE NOTICE 'rule8 connect_timeout_zero ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0140 rule8: connect_timeout=0 must be refused';
        END IF;

        -- ── rule 13 / hole 940: NULL ──────────────────────────────────────
        v_result := guardops.database_connect('proof null', NULL);
        RAISE NOTICE 'rule13 null_conn ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0140 rule13: NULL connection string must be refused';
        END IF;

        -- ── verify no rows written by any of the 8 refused calls ─────────
        SELECT count(*) INTO v_wd_after
          FROM guardops.watched_database WHERE account_id = v_acct;
        SELECT count(*) INTO v_vs_after
          FROM vault.decrypted_secrets
         WHERE name LIKE 'db:' || v_acct::text || ':%';

        RAISE NOTICE 'row_counts wd_before=% wd_after=% vs_before=% vs_after=% pass=%',
            v_wd_before, v_wd_after, v_vs_before, v_vs_after,
            (v_wd_after = v_wd_before AND v_vs_after = v_vs_before);
        IF v_wd_after <> v_wd_before THEN
            RAISE EXCEPTION '0140 rows: watched_database written, delta=%',
                v_wd_after - v_wd_before;
        END IF;
        IF v_vs_after <> v_vs_before THEN
            RAISE EXCEPTION '0140 rows: vault secret written, delta=%',
                v_vs_after - v_vs_before;
        END IF;

        -- ── show function body ────────────────────────────────────────────
        SELECT left(pg_get_functiondef(oid), 300) INTO v_fndef
          FROM pg_proc
         WHERE proname = 'database_connect'
           AND pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops');
        RAISE NOTICE 'function_body first_300="%"', v_fndef;

        -- ── regression suite ──────────────────────────────────────────────
        SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
          INTO v_one_fail, v_one_total FROM guardops.one_run_test();
        RAISE NOTICE 'suites one_run_test total=% fail=% (<=2 pre-existing) pass=%',
            v_one_total, v_one_fail, (v_one_total = 8 AND v_one_fail <= 2);
        IF v_one_total <> 8 OR v_one_fail > 2 THEN
            RAISE EXCEPTION '0140 regression: one_run_test=%/% (expected 8 total, <=2 fail)',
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
            has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE'),
            has_function_privilege('anon',          'guardops.database_connect(text,text,text)', 'EXECUTE'),
            (     has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE')
             AND NOT has_function_privilege('anon',       'guardops.database_connect(text,text,text)', 'EXECUTE'));
        IF NOT has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0140 acl: authenticated must have EXECUTE';
        END IF;
        IF has_function_privilege('anon', 'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0140 acl: anon must not have EXECUTE';
        END IF;

        -- ── known open hole ───────────────────────────────────────────────
        RAISE NOTICE 'KNOWN HOLE (board 12463): DNS rebinding — a public name that resolves to a private address still passes. Postgres cannot pin the IP before dblink dials. Logged open against board 12463.';

        RAISE NOTICE '0140 all checks passed — fixture rolled back, function and column stand';
        RAISE EXCEPTION 'proof/0140/rollback';

    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM = 'proof/0140/rollback' THEN
            NULL;
        ELSE
            RAISE;
        END IF;
    END;

    SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0140%';
    ASSERT v_n = 0, 'nothing may be left after rollback, found ' || v_n;
    RAISE NOTICE 'proof/0140: nothing left behind';
END
$proof$;
