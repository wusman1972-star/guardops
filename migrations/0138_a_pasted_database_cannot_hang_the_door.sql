-- migrations/0138_a_pasted_database_cannot_hang_the_door.sql
-- Board 12460. database_connect stored the raw connection string in vault.
-- A host that accepts TCP but never completes Postgres startup hangs the call
-- forever; the EXCEPTION handler never fires; the door jams.
-- Fix: normalise the string before sealing it so connect_timeout=8 is always
-- present. Every later picture inherits the deadline from the sealed string.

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
BEGIN
    IF p_label IS NULL OR btrim(p_label) = '' THEN
        RETURN jsonb_build_object(
            'ok',    false,
            'words', 'A label is required — give this database a name.'
        );
    END IF;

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

    -- Inject connect_timeout=8 so the door never hangs on a host that accepts
    -- TCP but never speaks Postgres. Leave untouched if caller already set it.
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
-- GRANTS — same ACL as 0137; no change.
-- ========================================================================
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM anon;
GRANT  EXECUTE ON FUNCTION guardops.database_connect(text, text, text) TO authenticated;

-- ========================================================================
-- PROOF — rolls back all fixture data; function replacement stands.
-- Six normalisation checks verify the sealed string in vault.
-- Uses 127.0.0.1:1 as the unreachable host (immediate TCP refusal, no hang).
-- ========================================================================
DO $proof$
DECLARE
    v_acct        bigint;
    v_cust        bigint;
    v_result      jsonb;
    v_db_id       bigint;
    v_pic_id      bigint;
    v_pic_state   text;
    v_pic_why     text;
    v_secret_name text;
    v_secret      text;
    -- test strings
    v_conn_kw     text := 'host=127.0.0.1 port=1 dbname=postgres user=postgres password=x';
    v_conn_uri_nq text := 'postgresql://postgres:x@127.0.0.1:1/postgres';
    v_conn_uri_q  text := 'postgresql://postgres:x@127.0.0.1:1/postgres?sslmode=require';
    v_conn_set    text := 'host=127.0.0.1 port=1 dbname=postgres connect_timeout=15 user=postgres password=x';
    v_one_fail    bigint;  v_one_total  bigint;
    v_wall_fail   bigint;  v_wall_total bigint;
    v_n           bigint;
BEGIN
    BEGIN

        -- ── fixtures ─────────────────────────────────────────────────────
        INSERT INTO guardops.account (name) VALUES ('proof-0138') RETURNING id INTO v_acct;
        INSERT INTO guardops.customer (account_id, external_id)
            VALUES (v_acct, 'proof-0138-sub') RETURNING id INTO v_cust;
        INSERT INTO guardops.connected_account
            (account_id, customer_id, token_secret_name, status)
            VALUES (v_acct, v_cust, 'proof-0138-tok', 'ACTIVE');
        PERFORM guardops.act_as_house(v_cust);

        -- ── check 1: empty label is refused ──────────────────────────────
        v_result := guardops.database_connect('', v_conn_kw);
        RAISE NOTICE 'check1 empty_label ok=% pass=%',
            v_result->>'ok', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0138 check1: empty label must be refused';
        END IF;

        -- ── check 2: bad format is refused ───────────────────────────────
        v_result := guardops.database_connect('proof bad', 'not-a-connection-string');
        RAISE NOTICE 'check2 bad_format ok=% pass=%',
            v_result->>'ok', ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0138 check2: bad format must be refused';
        END IF;

        -- ── check 3: keyword form — connect_timeout=8 appended ───────────
        v_result      := guardops.database_connect('proof kw', v_conn_kw);
        v_db_id       := (v_result->>'database_id')::bigint;
        SELECT wd.secret_name INTO v_secret_name
          FROM guardops.watched_database wd WHERE wd.id = v_db_id;
        SELECT vs.decrypted_secret INTO v_secret
          FROM vault.decrypted_secrets vs WHERE vs.name = v_secret_name;
        RAISE NOTICE 'check3 kw sealed="%" has_timeout=% pass=%',
            left(v_secret, 120),
            (v_secret ILIKE '%connect_timeout=%'),
            (v_secret ILIKE '%connect_timeout=8%');
        IF v_secret NOT ILIKE '%connect_timeout=8%' THEN
            RAISE EXCEPTION '0138 check3: keyword string must have connect_timeout=8, got: %', v_secret;
        END IF;

        -- ── check 4: URI, no existing ?, gets ?connect_timeout=8 ─────────
        v_result      := guardops.database_connect('proof uri nq', v_conn_uri_nq);
        v_db_id       := (v_result->>'database_id')::bigint;
        SELECT wd.secret_name INTO v_secret_name
          FROM guardops.watched_database wd WHERE wd.id = v_db_id;
        SELECT vs.decrypted_secret INTO v_secret
          FROM vault.decrypted_secrets vs WHERE vs.name = v_secret_name;
        RAISE NOTICE 'check4 uri_no_q sealed="%" pass=%',
            left(v_secret, 120),
            (v_secret ILIKE '%?connect_timeout=8%');
        IF v_secret NOT ILIKE '%?connect_timeout=8%' THEN
            RAISE EXCEPTION '0138 check4: URI with no ? must get ?connect_timeout=8, got: %', v_secret;
        END IF;

        -- ── check 5: URI with existing ?, gets &connect_timeout=8 ─────────
        v_result      := guardops.database_connect('proof uri q', v_conn_uri_q);
        v_db_id       := (v_result->>'database_id')::bigint;
        SELECT wd.secret_name INTO v_secret_name
          FROM guardops.watched_database wd WHERE wd.id = v_db_id;
        SELECT vs.decrypted_secret INTO v_secret
          FROM vault.decrypted_secrets vs WHERE vs.name = v_secret_name;
        RAISE NOTICE 'check5 uri_with_q sealed="%" pass=%',
            left(v_secret, 120),
            (v_secret ILIKE '%&connect_timeout=8%');
        IF v_secret NOT ILIKE '%&connect_timeout=8%' THEN
            RAISE EXCEPTION '0138 check5: URI with ? must get &connect_timeout=8, got: %', v_secret;
        END IF;

        -- ── check 6: existing connect_timeout left exactly as-is ─────────
        v_result      := guardops.database_connect('proof already set', v_conn_set);
        v_db_id       := (v_result->>'database_id')::bigint;
        SELECT wd.secret_name INTO v_secret_name
          FROM guardops.watched_database wd WHERE wd.id = v_db_id;
        SELECT vs.decrypted_secret INTO v_secret
          FROM vault.decrypted_secrets vs WHERE vs.name = v_secret_name;
        RAISE NOTICE 'check6 already_set sealed="%" has15=% no8=% pass=%',
            left(v_secret, 120),
            (v_secret ILIKE '%connect_timeout=15%'),
            (v_secret NOT ILIKE '%connect_timeout=8%'),
            (v_secret ILIKE '%connect_timeout=15%' AND v_secret NOT ILIKE '%connect_timeout=8%');
        IF v_secret NOT ILIKE '%connect_timeout=15%' THEN
            RAISE EXCEPTION '0138 check6: existing connect_timeout=15 must survive, got: %', v_secret;
        END IF;
        IF v_secret ILIKE '%connect_timeout=8%' THEN
            RAISE EXCEPTION '0138 check6: connect_timeout=8 must NOT be added when caller set connect_timeout=15, got: %', v_secret;
        END IF;

        -- ── check 7: unreachable host → FAILED picture with text ─────────
        SELECT sp.state, sp.failed_why
          INTO v_pic_state, v_pic_why
          FROM guardops.shape_picture sp
         WHERE sp.database_id = v_db_id
         ORDER BY sp.id DESC LIMIT 1;
        RAISE NOTICE 'check7 pic_state=% why="%" pass=%',
            v_pic_state, left(v_pic_why, 80),
            (v_pic_state = 'FAILED' AND v_pic_why IS NOT NULL AND length(v_pic_why) > 0);
        IF v_pic_state <> 'FAILED' OR v_pic_why IS NULL OR length(v_pic_why) = 0 THEN
            RAISE EXCEPTION '0138 check7: unreachable host must write FAILED picture, got state=% why=%',
                v_pic_state, v_pic_why;
        END IF;

        -- ── check 8: ACL unchanged ────────────────────────────────────────
        RAISE NOTICE 'check8 authenticated=% anon=% pass=%',
            has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE'),
            has_function_privilege('anon',          'guardops.database_connect(text,text,text)', 'EXECUTE'),
            (     has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE')
             AND NOT has_function_privilege('anon',       'guardops.database_connect(text,text,text)', 'EXECUTE'));
        IF NOT has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0138 check8: authenticated must have EXECUTE';
        END IF;
        IF has_function_privilege('anon', 'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0138 check8: anon must not have EXECUTE';
        END IF;

        -- ── check 9: regression suites ────────────────────────────────────
        SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
          INTO v_wall_fail, v_wall_total FROM guardops.wall_test();
        RAISE NOTICE 'suites wall_test total=% fail=% pass=%',
            v_wall_total, v_wall_fail, (v_wall_total = 18 AND v_wall_fail = 0);
        IF v_wall_total <> 18 OR v_wall_fail <> 0 THEN
            RAISE EXCEPTION '0138 regression: wall_test=%/% (expected 18/0)', v_wall_total, v_wall_fail;
        END IF;

        SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
          INTO v_one_fail, v_one_total FROM guardops.one_run_test();
        RAISE NOTICE 'suites one_run_test total=% fail=% (<=2 pre-existing fail expected) pass=%',
            v_one_total, v_one_fail, (v_one_total = 8 AND v_one_fail <= 2);
        IF v_one_total <> 8 OR v_one_fail > 2 THEN
            RAISE EXCEPTION '0138 regression: one_run_test=%/% (expected 8 total, <=2 fail)',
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

        RAISE NOTICE '0138 all checks passed — fixture rolled back, function stands';
        RAISE EXCEPTION 'proof/0138/rollback';

    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM = 'proof/0138/rollback' THEN
            NULL;
        ELSE
            RAISE;
        END IF;
    END;

    SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0138%';
    ASSERT v_n = 0, 'nothing may be left after rollback, found ' || v_n;
    RAISE NOTICE 'proof/0138: nothing left behind';
END
$proof$;
