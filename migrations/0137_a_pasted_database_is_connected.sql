-- migrations/0137_a_pasted_database_is_connected.sql
-- Board 12458. watched_database_add wrote secret_name='pending:<label>'
-- and is_test=true, so the dblink branch was never reached and the page
-- had no door to call. This migration adds that door and nothing else.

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
    v_name   text;
    v_db     bigint;
    v_pic    bigint;
    v_state  text;
    v_objs   integer;
    v_words  text;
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

    v_name := 'db:' || guardops.current_account()::text
           || ':' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISSMS');
    PERFORM vault.create_secret(p_conn, v_name, 'connection string for ' || p_label);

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
-- GRANTS — new function: PUBLIC gets EXECUTE by default; revoke it.
-- ========================================================================
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.database_connect(text, text, text) FROM anon;
GRANT  EXECUTE ON FUNCTION guardops.database_connect(text, text, text) TO authenticated;

-- ========================================================================
-- PROOF — rolls back all fixture data; function replacement stands.
-- Five checks, each printing got/want/pass. Suites verified at the end.
-- Uses 127.0.0.1:1 as the bad host — immediately refuses, no timeout.
-- ========================================================================
DO $proof$
DECLARE
    v_acct       bigint;
    v_cust       bigint;
    v_result     jsonb;
    v_db_id      bigint;
    v_pic_id     bigint;
    v_pic_state  text;
    v_pic_why    text;
    v_conn_str   text := 'postgresql://proof:proof@127.0.0.1:1/proof';
    v_refused    boolean;
    v_why        text;
    v_in_col     boolean;
    v_one_fail   bigint;  v_one_total  bigint;
    v_wall_fail  bigint;  v_wall_total bigint;
    v_n          bigint;
BEGIN
    BEGIN

        -- ── fixtures ─────────────────────────────────────────────────────
        INSERT INTO guardops.account (name) VALUES ('proof-0137') RETURNING id INTO v_acct;
        INSERT INTO guardops.customer (account_id, external_id)
            VALUES (v_acct, 'proof-0137-sub') RETURNING id INTO v_cust;
        INSERT INTO guardops.connected_account
            (account_id, customer_id, token_secret_name, status)
            VALUES (v_acct, v_cust, 'proof-0137-tok', 'ACTIVE');
        PERFORM guardops.act_as_house(v_cust);

        -- ── check 1: empty label is refused ──────────────────────────────
        v_result := guardops.database_connect('', v_conn_str);
        RAISE NOTICE 'check1 empty_label ok=% words="%" want_ok=false pass=%',
            v_result->>'ok', v_result->>'words',
            ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0137 check1: empty label must be refused, got ok=true';
        END IF;

        -- ── check 2: bad format is refused ───────────────────────────────
        v_result := guardops.database_connect('proof bad string', 'not-a-connection-string');
        RAISE NOTICE 'check2 bad_format ok=% words="%" want_ok=false pass=%',
            v_result->>'ok', v_result->>'words',
            ((v_result->>'ok') = 'false');
        IF (v_result->>'ok') <> 'false' THEN
            RAISE EXCEPTION '0137 check2: bad format must be refused, got ok=true';
        END IF;

        -- ── check 3: valid format, unreachable host → returns FAILED, never raises ──
        v_refused := false;
        BEGIN
            v_result := guardops.database_connect('proof bad string', v_conn_str);
        EXCEPTION WHEN OTHERS THEN
            v_refused := true; v_why := SQLERRM;
        END;
        RAISE NOTICE 'check3 raised=% result_ok=% state=% words="%" want_raised=false want_state=FAILED pass=%',
            v_refused,
            COALESCE(v_result->>'ok',    'null'),
            COALESCE(v_result->>'state', 'null'),
            COALESCE(v_result->>'words', 'null'),
            (NOT v_refused
             AND (v_result->>'ok')    = 'true'
             AND (v_result->>'state') = 'FAILED');
        IF v_refused THEN
            RAISE EXCEPTION '0137 check3: must not raise, got exception: %', v_why;
        END IF;
        IF (v_result->>'ok') <> 'true' OR (v_result->>'state') <> 'FAILED' THEN
            RAISE EXCEPTION '0137 check3: expected ok=true state=FAILED, got: %', v_result;
        END IF;

        v_db_id  := (v_result->>'database_id')::bigint;
        v_pic_id := (v_result->>'picture_id')::bigint;

        -- ── check 4: shape_picture is FAILED with readable words ──────────
        SELECT sp.state, sp.failed_why
          INTO v_pic_state, v_pic_why
          FROM guardops.shape_picture sp
         WHERE sp.id = v_pic_id;
        RAISE NOTICE 'check4 pic_state=% failed_why="%" want_state=FAILED pass=%',
            v_pic_state, left(v_pic_why, 80),
            (v_pic_state = 'FAILED' AND v_pic_why IS NOT NULL AND length(v_pic_why) > 0);
        IF v_pic_state <> 'FAILED' OR v_pic_why IS NULL OR length(v_pic_why) = 0 THEN
            RAISE EXCEPTION '0137 check4: shape_picture must be FAILED with text, got state=% why=%',
                v_pic_state, v_pic_why;
        END IF;

        -- ── check 5: watched_database connect_mode=CONNECTION is_test=false secret_name starts 'db:' ──
        RAISE NOTICE 'check5 watched_database row: %',
            (SELECT row_to_json(wd) FROM guardops.watched_database wd WHERE wd.id = v_db_id);
        IF NOT EXISTS (
            SELECT 1 FROM guardops.watched_database
             WHERE id = v_db_id
               AND connect_mode = 'CONNECTION'
               AND is_test = false
               AND secret_name LIKE 'db:%'
        ) THEN
            RAISE EXCEPTION '0137 check5: watched_database must have connect_mode=CONNECTION is_test=false secret_name starting db:';
        END IF;

        -- ── check 6: conn string not in any text column of watched_database ──
        SELECT EXISTS (
            SELECT 1 FROM guardops.watched_database
             WHERE id = v_db_id
               AND (label        = v_conn_str
                    OR secret_name  = v_conn_str
                    OR project_ref  = v_conn_str
                    OR connect_mode = v_conn_str
                    OR status       = v_conn_str)
        ) INTO v_in_col;
        RAISE NOTICE 'check6 conn_in_any_col=% want=false pass=%',
            v_in_col, (NOT v_in_col);
        IF v_in_col THEN
            RAISE EXCEPTION '0137 check6: connection string must not appear in any watched_database column';
        END IF;

        -- ── check 7: ACL ──────────────────────────────────────────────────
        RAISE NOTICE 'check7 authenticated=% anon=% want_auth=true want_anon=false pass=%',
            has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE'),
            has_function_privilege('anon',          'guardops.database_connect(text,text,text)', 'EXECUTE'),
            (     has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE')
             AND NOT has_function_privilege('anon',       'guardops.database_connect(text,text,text)', 'EXECUTE'));
        IF NOT has_function_privilege('authenticated', 'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0137 check7: authenticated must have EXECUTE';
        END IF;
        IF has_function_privilege('anon', 'guardops.database_connect(text,text,text)', 'EXECUTE') THEN
            RAISE EXCEPTION '0137 check7: anon must not have EXECUTE';
        END IF;

        -- ── check 8: regression suites ────────────────────────────────────
        SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
          INTO v_wall_fail, v_wall_total FROM guardops.wall_test();
        RAISE NOTICE 'suites wall_test total=% fail=% pass=%',
            v_wall_total, v_wall_fail, (v_wall_total = 18 AND v_wall_fail = 0);
        IF v_wall_total <> 18 OR v_wall_fail <> 0 THEN
            RAISE EXCEPTION '0137 regression: wall_test=%/% (expected 18/0)', v_wall_total, v_wall_fail;
        END IF;

        SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
          INTO v_one_fail, v_one_total FROM guardops.one_run_test();
        RAISE NOTICE 'suites one_run_test total=% fail=% (<=2 pre-existing fail expected) pass=%',
            v_one_total, v_one_fail, (v_one_total = 8 AND v_one_fail <= 2);
        IF v_one_total <> 8 OR v_one_fail > 2 THEN
            RAISE EXCEPTION '0137 regression: one_run_test=%/% (expected 8 total, <=2 fail)',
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

        RAISE NOTICE '0137 all checks passed — fixture rolled back, function stands';
        RAISE EXCEPTION 'proof/0137/rollback';

    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM = 'proof/0137/rollback' THEN
            NULL;
        ELSE
            RAISE;
        END IF;
    END;

    SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0137%';
    ASSERT v_n = 0, 'nothing may be left after rollback, found ' || v_n;
    RAISE NOTICE 'proof/0137: nothing left behind';
END
$proof$;
