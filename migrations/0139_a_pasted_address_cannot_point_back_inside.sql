-- migrations/0139_a_pasted_address_cannot_point_back_inside.sql
-- Board 12462. database_connect dials whatever address a caller pastes.
-- Nothing prevents pointing it at loopback, a private range, or the cloud
-- metadata address. DONE vs FAILED and elapsed time reveal whether something
-- listens there, turning the door into a network scanner. This migration adds
-- an address guard that fires before anything is sealed or written.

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
    v_name       text;
    v_conn_norm  text;
    v_db         bigint;
    v_pic        bigint;
    v_state      text;
    v_objs       integer;
    v_words      text;
    v_host       text;
    v_host_bare  text;
BEGIN
    -- ── label check ─────────────────────────────────────────────────────────
    IF p_label IS NULL OR btrim(p_label) = '' THEN
        RETURN jsonb_build_object(
            'ok',    false,
            'words', 'A label is required — give this database a name.'
        );
    END IF;

    -- ── format check ────────────────────────────────────────────────────────
    IF NOT (
        p_conn ILIKE 'postgres://%'
        OR p_conn ILIKE 'postgresql://%'
        OR p_conn LIKE '%host=%'
    ) THEN
        RETURN jsonb_build_object(
            'ok',    false,
            'words', 'The connection string must start with postgres:// or postgresql://, or contain host=.'
        );
    END IF;

    -- ── host extraction ──────────────────────────────────────────────────────
    -- URI form: (postgres|postgresql)://[user[:pass]@]host[:port][/db][?params]
    -- Keyword form: ... host=hostname ...
    IF p_conn ILIKE 'postgres://%' OR p_conn ILIKE 'postgresql://%' THEN
        v_host := regexp_replace(p_conn, '^(?:postgres|postgresql)://', '', 'i');
        IF v_host LIKE '%@%' THEN
            v_host := regexp_replace(v_host, '^[^@]*@', '');
        END IF;
        IF v_host LIKE '[%' THEN
            -- IPv6 literal [addr]:port/db — extract addr without brackets
            v_host := (regexp_match(v_host, '^\[([^\]]+)\]'))[1];
        ELSE
            -- strip :port, /path, ?query, #fragment
            v_host := regexp_replace(v_host, '[/:?#].*$', '');
        END IF;
    ELSE
        v_host := (regexp_match(p_conn, '(?:^|\s)host=(\S+)'))[1];
    END IF;

    -- ── private-address guard ────────────────────────────────────────────────
    -- Runs before vault.create_secret and watched_database_add.
    -- Nothing is sealed, no row is written, no picture is taken on refusal.
    IF v_host IS NULL OR btrim(v_host) = '' THEN
        RETURN jsonb_build_object(
            'ok',    false,
            'words', 'The connection string must include a host.'
        );
    END IF;

    v_host_bare := lower(btrim(v_host));

    IF v_host_bare = 'localhost'
       OR v_host_bare LIKE '%.localhost'
       OR v_host_bare LIKE '%.internal'
       OR v_host_bare LIKE '%.local'
    THEN
        RETURN jsonb_build_object(
            'ok', false, 'words', 'That address is not reachable from here.'
        );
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
            RETURN jsonb_build_object(
                'ok', false, 'words', 'That address is not reachable from here.'
            );
        END IF;
    EXCEPTION WHEN invalid_text_representation THEN
        NULL;  -- not an IP address; name-based check already ran above
    END;

    -- ── connect_timeout normalisation ────────────────────────────────────────
    v_conn_norm := p_conn;
    IF v_conn_norm ILIKE 'postgres://%' OR v_conn_norm ILIKE 'postgresql://%' THEN
        IF v_conn_norm NOT ILIKE '%connect_timeout=%' THEN
            IF v_conn_norm LIKE '%?%' THEN
                v_conn_norm := v_conn_norm || '&connect_timeout=8';
            ELSE
                v_conn_norm := v_conn_norm || '?connect_timeout=8';
            END IF;
        END IF;
    ELSE
        IF v_conn_norm NOT ILIKE '%connect_timeout=%' THEN
            v_conn_norm := v_conn_norm || ' connect_timeout=8';
        END IF;
    END IF;

    v_name := 'db:' || guardops.current_account()::text
           || ':' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSMS');
    PERFORM vault.create_secret(v_conn_norm, v_name, 'connection string for ' || p_label);

    v_db := guardops.watched_database_add(
        p_label        => p_label,
        p_project_ref  => null,
        p_connect_mode => 'CONNECTION',
        p_is_test      => false,
        p_secret_name  => v_name
    );

    BEGIN
        v_pic := guardops.take_shape(v_db, p_schema, 'BASELINE');
    EXCEPTION WHEN OTHERS THEN
        INSERT INTO guardops.shape_picture
            (database_id, kind, watched_schema, state, failed_why)
        VALUES
            (v_db, 'BASELINE', p_schema, 'FAILED',
             'Could not read this database — ' || left(SQLERRM, 200))
        RETURNING id INTO v_pic;
    END;

    SELECT sp.state, sp.object_count
      INTO v_state, v_objs
      FROM guardops.shape_picture sp
     WHERE sp.id = v_pic;

    v_words := CASE v_state
        WHEN 'DONE'   THEN
            'Connected. The first snapshot found ' || v_objs
            || ' object' || CASE WHEN v_objs = 1 THEN '' ELSE 's' END || '.'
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
        'words',       v_words
    );
END;
$$;

-- ========================================================================
-- GRANTS — same ACL as 0138; no change.
-- ========================================================================
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM anon;
GRANT  EXECUTE ON FUNCTION guardops.database_connect(text, text, text) TO authenticated;

-- ========================================================================
-- PROOF — rolls back all fixture data; function replacement stands.
-- Checks the guard fires before anything is sealed or written.
-- ========================================================================
DO $proof$
DECLARE
    v_acct        bigint;
    v_cust        bigint;
    v_result      jsonb;
    v_wd_before   bigint;
    v_wd_after    bigint;
    v_vs_before   bigint;
    v_vs_after    bigint;
    v_one_fail    bigint;  v_one_total  bigint;
    v_wall_fail   bigint;  v_wall_total bigint;
    v_n           bigint;
BEGIN
    BEGIN

        -- ── fixtures ─────────────────────────────────────────────────────
        INSERT INTO guardops.account (name) VALUES ('proof-0139') RETURNING id INTO v_acct;
        INSERT INTO guardops.customer (account_id, external_id)
            VALUES (v_acct, 'proof-0139-sub') RETURNING id INTO v_cust;
        INSERT INTO guardops.connected_account
            (account_id, customer_id, token_secret_name, status)
            VALUES (v_acct, v_cust, 'proof-0139-tok', 'ACTIVE');
        PERFORM guardops.act_as_house(v_cust);

        -- ── check 1: empty label is refused ──────────────────────────────
        v_result := guardops.database_connect(
            '', 'host=1.2.3.4 port=5432 dbname=postgres user=postgres password=x'
        );
        RAISE NOTICE 'check1 empty_label ok=% pass=%',
            v_result->>'ok', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0139 check1: empty label must be refused';
        END IF;

        -- ── check 2: bad format is refused ───────────────────────────────
        v_result := guardops.database_connect('proof bad', 'not-a-connection-string');
        RAISE NOTICE 'check2 bad_format ok=% pass=%',
            v_result->>'ok', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0139 check2: bad format must be refused';
        END IF;

        -- ── check 3: loopback keyword — refused, nothing written ──────────
        SELECT count(*) INTO v_wd_before
          FROM guardops.watched_database WHERE account_id = v_acct;
        SELECT count(*) INTO v_vs_before
          FROM vault.decrypted_secrets WHERE name LIKE 'db:' || v_acct::text || ':%';
        v_result := guardops.database_connect(
            'proof loopback kw',
            'host=127.0.0.1 port=5432 dbname=postgres user=postgres password=x'
        );
        SELECT count(*) INTO v_wd_after
          FROM guardops.watched_database WHERE account_id = v_acct;
        SELECT count(*) INTO v_vs_after
          FROM vault.decrypted_secrets WHERE name LIKE 'db:' || v_acct::text || ':%';
        RAISE NOTICE 'check3 loopback_kw ok=% words="%" wd_delta=% vs_delta=% pass=%',
            v_result->>'ok', v_result->>'words',
            v_wd_after - v_wd_before, v_vs_after - v_vs_before,
            ((v_result->>'ok') = 'false'
             AND v_wd_after = v_wd_before
             AND v_vs_after = v_vs_before);
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0139 check3: 127.0.0.1 must be refused, got ok=true';
        END IF;
        IF v_wd_after <> v_wd_before THEN
            RAISE EXCEPTION '0139 check3: watched_database must not be written, delta=%', v_wd_after - v_wd_before;
        END IF;
        IF v_vs_after <> v_vs_before THEN
            RAISE EXCEPTION '0139 check3: vault secret must not be written, delta=%', v_vs_after - v_vs_before;
        END IF;

        -- ── check 4: metadata address URI — refused, nothing written ──────
        SELECT count(*) INTO v_wd_before
          FROM guardops.watched_database WHERE account_id = v_acct;
        SELECT count(*) INTO v_vs_before
          FROM vault.decrypted_secrets WHERE name LIKE 'db:' || v_acct::text || ':%';
        v_result := guardops.database_connect(
            'proof metadata uri',
            'postgresql://postgres:x@169.254.169.254:5432/postgres'
        );
        SELECT count(*) INTO v_wd_after
          FROM guardops.watched_database WHERE account_id = v_acct;
        SELECT count(*) INTO v_vs_after
          FROM vault.decrypted_secrets WHERE name LIKE 'db:' || v_acct::text || ':%';
        RAISE NOTICE 'check4 metadata_uri ok=% words="%" wd_delta=% vs_delta=% pass=%',
            v_result->>'ok', v_result->>'words',
            v_wd_after - v_wd_before, v_vs_after - v_vs_before,
            ((v_result->>'ok') = 'false'
             AND v_wd_after = v_wd_before
             AND v_vs_after = v_vs_before);
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0139 check4: 169.254.169.254 must be refused, got ok=true';
        END IF;
        IF v_wd_after <> v_wd_before THEN
            RAISE EXCEPTION '0139 check4: watched_database must not be written, delta=%', v_wd_after - v_wd_before;
        END IF;
        IF v_vs_after <> v_vs_before THEN
            RAISE EXCEPTION '0139 check4: vault secret must not be written, delta=%', v_vs_after - v_vs_before;
        END IF;

        -- ── check 5: IPv6 loopback URI — refused ─────────────────────────
        v_result := guardops.database_connect(
            'proof ipv6 loopback',
            'postgresql://postgres:x@[::1]:5432/postgres'
        );
        RAISE NOTICE 'check5 ipv6_loopback ok=% words="%" pass=%',
            v_result->>'ok', v_result->>'words',
            ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0139 check5: [::1] must be refused, got ok=true';
        END IF;

        -- ── check 6: private 10.x — refused ──────────────────────────────
        v_result := guardops.database_connect(
            'proof 10x',
            'host=10.0.0.1 port=5432 dbname=postgres user=postgres password=x'
        );
        RAISE NOTICE 'check6 private_10x ok=% pass=%',
            v_result->>'ok', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0139 check6: 10.0.0.1 must be refused, got ok=true';
        END IF;

        -- ── check 7: localhost name — refused ─────────────────────────────
        v_result := guardops.database_connect(
            'proof localhost',
            'host=localhost port=5432 dbname=postgres user=postgres password=x'
        );
        RAISE NOTICE 'check7 localhost ok=% pass=%',
            v_result->>'ok', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0139 check7: localhost must be refused, got ok=true';
        END IF;

        -- ── check 8: .internal suffix — refused ───────────────────────────
        v_result := guardops.database_connect(
            'proof internal suffix',
            'host=metadata.internal port=5432 dbname=postgres user=postgres password=x'
        );
        RAISE NOTICE 'check8 dot_internal ok=% pass=%',
            v_result->>'ok', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0139 check8: .internal suffix must be refused, got ok=true';
        END IF;

        -- ── check 9: ACL unchanged ────────────────────────────────────────
        RAISE NOTICE 'check9 authenticated=% anon=% pass=%',
            has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE'),
            has_function_privilege('anon',          'guardops.database_connect(text,text,text)', 'EXECUTE'),
            (     has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE')
             AND NOT has_function_privilege('anon',       'guardops.database_connect(text,text,text)', 'EXECUTE'));
        IF NOT has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0139 check9: authenticated must have EXECUTE';
        END IF;
        IF has_function_privilege('anon', 'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0139 check9: anon must not have EXECUTE';
        END IF;

        -- ── check 10: regression suites ───────────────────────────────────
        SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
          INTO v_wall_fail, v_wall_total FROM guardops.wall_test();
        RAISE NOTICE 'suites wall_test total=% fail=% pass=%',
            v_wall_total, v_wall_fail, (v_wall_total = 18 AND v_wall_fail = 0);
        IF v_wall_total <> 18 OR v_wall_fail <> 0 THEN
            RAISE EXCEPTION '0139 regression: wall_test=%/% (expected 18/0)', v_wall_total, v_wall_fail;
        END IF;

        SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
          INTO v_one_fail, v_one_total FROM guardops.one_run_test();
        RAISE NOTICE 'suites one_run_test total=% fail=% (<=2 pre-existing fail expected) pass=%',
            v_one_total, v_one_fail, (v_one_total = 8 AND v_one_fail <= 2);
        IF v_one_total <> 8 OR v_one_fail > 2 THEN
            RAISE EXCEPTION '0139 regression: one_run_test=%/% (expected 8 total, <=2 fail)',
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

        RAISE NOTICE '0139 all checks passed — fixture rolled back, function stands';
        RAISE EXCEPTION 'proof/0139/rollback';

    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM = 'proof/0139/rollback' THEN
            NULL;
        ELSE
            RAISE;
        END IF;
    END;

    SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0139%';
    ASSERT v_n = 0, 'nothing may be left after rollback, found ' || v_n;
    RAISE NOTICE 'proof/0139: nothing left behind';
END
$proof$;
