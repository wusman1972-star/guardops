-- migrations/0155_handoff_is_replayable.sql
-- Board 12558. The pick code is HMAC-derived so a lost response is replayable.
--
-- Changes:
-- 1. pick_token_peek_handoff: allow re-reads of already-used unexpired handoffs.
-- 2. pick_token_consume_and_make: return ok on replay when the same
--    pick_code_hash already exists for this connected_account.
-- 3. pick_token_make (3-arg): remove DEFAULT from p_allowed_refs — fixes the
--    PostgreSQL ambiguous-call error when the two-arg public wrapper resolves.
-- 4. pick_token_take_and_add: move expiry check before the replay branch so an
--    expired token cannot return ok:true.
-- 5. shape_ask_signed_result: NEW function returning jsonb {picture_id, dispatched};
--    pass account_id explicitly in INSERT (DEFAULT is unavailable under service-role);
--    extend REUSE to catch FAILED rows so a retry does not write a second picture row.
--    guardops.shape_ask_signed(bigint, text) is left untouched — it returns bigint and
--    Postgres refuses a return-type change via CREATE OR REPLACE.
-- 6. public.shape_ask_signed_result wrapper: new wrapper for the jsonb function.

-- ============================================================
-- 1. pick_token_peek_handoff
-- Allow re-reads of already-used unexpired handoffs so the client can replay
-- the same HMAC-derived pick code after a lost response.
-- ============================================================
CREATE OR REPLACE FUNCTION guardops.pick_token_peek_handoff(p_code_hash text)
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
   WHERE code_hash = p_code_hash;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'no such code');
  END IF;
  -- Expiry is the only gate. A used-but-unexpired handoff is intentionally
  -- allowed: the pick code is HMAC-derived so re-exchange is safe.
  IF clock_timestamp() >= v_hand.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too late');
  END IF;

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

CREATE OR REPLACE FUNCTION public.pick_token_peek_handoff(p_code_hash text)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_peek_handoff(p_code_hash); $$;

-- ============================================================
-- 2. pick_token_consume_and_make
-- Idempotent replay: if the handoff is already consumed and a pick_token with
-- the same hash already exists for this connected_account, return ok:true.
-- The HMAC guarantee ensures the same input always produces the same hash, so
-- a replay cannot mint a second independent session.
-- ============================================================
CREATE OR REPLACE FUNCTION guardops.pick_token_consume_and_make(
    p_code_hash      text,
    p_pick_code_hash text,
    p_allowed_refs   text[]
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_hand record;
  v_ca   record;
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RETURN jsonb_build_object('ok', false, 'why', 'invalid code');
  END IF;
  IF p_pick_code_hash IS NULL OR length(p_pick_code_hash) < 32 THEN
    RETURN jsonb_build_object('ok', false, 'why', 'invalid pick hash');
  END IF;

  SELECT id, used_at, expires_at, connected_account_id
    INTO v_hand
    FROM guardops.site_handoff
   WHERE code_hash = p_code_hash
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'no such code');
  END IF;
  IF clock_timestamp() >= v_hand.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too late');
  END IF;

  -- Replay path: handoff already consumed. If the pick_token already exists for
  -- this hash, the original response was lost and this is a safe replay.
  IF v_hand.used_at IS NOT NULL THEN
    IF EXISTS (
      SELECT 1 FROM guardops.pick_token
       WHERE code_hash            = p_pick_code_hash
         AND connected_account_id = v_hand.connected_account_id
    ) THEN
      RETURN jsonb_build_object('ok', true);
    END IF;
    RETURN jsonb_build_object('ok', false, 'why', 'already used');
  END IF;

  SELECT ca.customer_id, ca.account_id
    INTO v_ca
    FROM guardops.connected_account ca
   WHERE ca.id     = v_hand.connected_account_id
     AND ca.status = 'ACTIVE';

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  UPDATE guardops.site_handoff
     SET used_at = clock_timestamp()
   WHERE id = v_hand.id;

  INSERT INTO guardops.pick_token (code_hash, connected_account_id, allowed_refs)
  VALUES (p_pick_code_hash, v_hand.connected_account_id, p_allowed_refs);

  RETURN jsonb_build_object('ok', true);
END;
$function$;

CREATE OR REPLACE FUNCTION public.pick_token_consume_and_make(
    p_code_hash      text,
    p_pick_code_hash text,
    p_allowed_refs   text[]
)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_consume_and_make(p_code_hash, p_pick_code_hash, p_allowed_refs); $$;

-- ============================================================
-- 3. pick_token_make (3-arg): remove DEFAULT from p_allowed_refs.
-- The old DEFAULT NULL caused PostgreSQL to report an ambiguous call when the
-- two-argument public wrapper resolved to the internal function.
-- ============================================================
DROP FUNCTION IF EXISTS guardops.pick_token_make(text, bigint, text[]);
DROP FUNCTION IF EXISTS public.pick_token_make(text, bigint, text[]);

CREATE OR REPLACE FUNCTION guardops.pick_token_make(
    p_code_hash            text,
    p_connected_account_id bigint,
    p_allowed_refs         text[]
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
  INSERT INTO guardops.pick_token (code_hash, connected_account_id, allowed_refs)
  VALUES (p_code_hash, p_connected_account_id, p_allowed_refs);
  RETURN true;
END;
$function$;

REVOKE EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint, text[]) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint, text[]) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint, text[]) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint, text[]) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint, text[]) TO postgres;

CREATE OR REPLACE FUNCTION public.pick_token_make(
    p_code_hash            text,
    p_connected_account_id bigint,
    p_allowed_refs         text[]
)
RETURNS boolean
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_make(p_code_hash, p_connected_account_id, p_allowed_refs); $$;

REVOKE EXECUTE ON FUNCTION public.pick_token_make(text, bigint, text[]) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.pick_token_make(text, bigint, text[]) FROM anon;
REVOKE EXECUTE ON FUNCTION public.pick_token_make(text, bigint, text[]) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.pick_token_make(text, bigint, text[]) TO service_role;

-- ============================================================
-- 4. pick_token_take_and_add: expiry check moved before the replay branch.
-- An expired token previously bypassed the check and returned ok:true on replay.
-- ============================================================
CREATE OR REPLACE FUNCTION guardops.pick_token_take_and_add(
    p_code_hash   text,
    p_project_ref text,
    p_label       text,
    p_is_test     boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_tok   record;
  v_ca    record;
  v_db_id bigint;
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RETURN jsonb_build_object('ok', false, 'why', 'invalid code');
  END IF;
  IF p_project_ref IS NULL OR p_project_ref !~ '^[a-z0-9]{20}$' THEN
    RETURN jsonb_build_object('ok', false, 'why', 'invalid ref');
  END IF;

  SELECT id, used_at, expires_at, connected_account_id,
         allowed_refs, claimed_ref, result_db_id
    INTO v_tok
    FROM guardops.pick_token
   WHERE code_hash = p_code_hash
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'no such code');
  END IF;

  -- Expiry check runs before the replay branch so an expired token cannot
  -- return ok:true or trigger another snapshot.
  IF clock_timestamp() >= v_tok.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too late');
  END IF;

  -- Idempotent replay: same token + same ref + result already stored.
  IF v_tok.used_at IS NOT NULL THEN
    IF v_tok.claimed_ref = p_project_ref AND v_tok.result_db_id IS NOT NULL THEN
      RETURN jsonb_build_object('ok', true, 'database_id', v_tok.result_db_id);
    END IF;
    RETURN jsonb_build_object('ok', false, 'why', 'already used');
  END IF;

  -- Reject the ref unless it was explicitly offered.
  -- NULL array, empty array, or NULL element in array all refuse.
  IF NOT (p_project_ref = ANY(v_tok.allowed_refs) IS TRUE) THEN
    RETURN jsonb_build_object('ok', false, 'why', 'ref not in list');
  END IF;

  SELECT ca.account_id, ca.token_secret_name
    INTO v_ca
    FROM guardops.connected_account ca
   WHERE ca.id = v_tok.connected_account_id AND ca.status = 'ACTIVE';

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  v_db_id := guardops.watched_database_add(
    p_label                => p_label,
    p_project_ref          => p_project_ref,
    p_connect_mode         => 'SIGNED',
    p_is_test              => COALESCE(p_is_test, false),
    p_secret_name          => v_ca.token_secret_name,
    p_connected_account_id => v_tok.connected_account_id
  );

  UPDATE guardops.pick_token
     SET used_at      = clock_timestamp(),
         claimed_ref  = p_project_ref,
         result_db_id = v_db_id
   WHERE id = v_tok.id;

  RETURN jsonb_build_object('ok', true, 'database_id', v_db_id);
END;
$function$;

-- ============================================================
-- 5. shape_ask_signed_result: NEW jsonb function.
-- guardops.shape_ask_signed(bigint, text) is left as-is (returns bigint).
-- Postgres refuses a return-type change via CREATE OR REPLACE, so the new
-- behaviour ships under a new name. The watch leg calls this function;
-- existing bigint callers keep working untouched.
-- ============================================================
CREATE OR REPLACE FUNCTION guardops.shape_ask_signed_result(p_database_id bigint, p_kind text DEFAULT 'WATCH'::text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'guardops', 'public', 'pg_temp'
AS $function$
DECLARE
  v_req         bigint;
  v_picture     bigint;
  v_signin      bigint;
  v_kind        text;
  v_account_id  bigint;
  v_state       text;
BEGIN
  v_kind := upper(COALESCE(nullif(btrim(p_kind), ''), 'WATCH'));

  -- account_id must be passed explicitly: the DEFAULT calls current_account()
  -- which is unavailable in a service-role context.
  SELECT account_id INTO v_account_id
    FROM guardops.watched_database
   WHERE id = p_database_id;

  -- Reuse any existing snapshot row (PENDING = already dispatched;
  -- FAILED = nobody was signed in last time, worth retrying in-place).
  SELECT id, state INTO v_picture, v_state
    FROM guardops.shape_picture
   WHERE database_id = p_database_id
     AND source      = 'SIGNED'
     AND state       IN ('PENDING', 'FAILED')
     AND kind        = v_kind
   ORDER BY id DESC
   LIMIT 1;

  IF v_picture IS NOT NULL AND v_state = 'PENDING' THEN
    RETURN jsonb_build_object('picture_id', v_picture, 'dispatched', true);
  END IF;

  -- Either no row yet, or an existing FAILED row to retry in-place.
  IF v_picture IS NULL THEN
    INSERT INTO guardops.shape_picture(account_id, database_id, source, state, kind)
         VALUES (v_account_id, p_database_id, 'SIGNED', 'PENDING', v_kind)
      RETURNING id INTO v_picture;
  ELSE
    UPDATE guardops.shape_picture
       SET state = 'PENDING', failed_why = NULL
     WHERE id = v_picture;
  END IF;

  v_signin := guardops.live_signin(p_database_id);
  IF v_signin IS NULL THEN
    UPDATE guardops.shape_picture
       SET state      = 'FAILED',
           failed_why = 'nobody is signed in for this database right now, so GuardOps could not look. Signing in again puts it back exactly as it was.'
     WHERE id = v_picture;
    RETURN jsonb_build_object('picture_id', v_picture, 'dispatched', false);
  END IF;

  v_req := guardops.signed_call(p_database_id, 'look', $q$
      select n.nspname::text as schema_name,
             c.relname::text as object_name,
             (case c.relkind
                when 'r' then 'table' when 'p' then 'table'
                when 'v' then 'view'  when 'm' then 'view' end)::text as object_kind,
             coalesce((select jsonb_agg(jsonb_build_object(
                                 'name', a.attname,
                                 'type', pg_catalog.format_type(a.atttypid, a.atttypmod))
                               order by a.attnum)
                         from pg_catalog.pg_attribute a
                        where a.attrelid = c.oid
                          and a.attnum > 0
                          and not a.attisdropped), '[]'::jsonb) as column_shape,
             c.reltuples::bigint as row_estimate,
             pg_catalog.pg_total_relation_size(c.oid) as bytes
        from pg_catalog.pg_class c
        join pg_catalog.pg_namespace n on n.oid = c.relnamespace
       where c.relkind in ('r','p','v','m')
         and n.nspname not in ('pg_catalog','information_schema','pg_toast',
                               'cron','net','extensions','vault','pgsodium',
                               'auth','storage','realtime','graphql',
                               'graphql_public','supabase_migrations')
      union all
      select n.nspname::text as schema_name,
             (c.relname || '.' || t.tgname)::text as object_name,
             'trigger'::text as object_kind,
             jsonb_build_object(
               'on_table', c.relname,
               'trigger',  t.tgname,
               'ours',     exists(select 1 from pg_catalog.pg_proc pr
                                     join pg_catalog.pg_namespace pn on pn.oid = pr.pronamespace
                                    where pr.oid = t.tgfoid and pn.nspname = 'guardops_watch')
             ) as column_shape,
             0::bigint as row_estimate,
             0::bigint as bytes
        from pg_catalog.pg_trigger t
        join pg_catalog.pg_class c on c.oid = t.tgrelid
        join pg_catalog.pg_namespace n on n.oid = c.relnamespace
       where not t.tgisinternal
         and n.nspname not in ('pg_catalog','information_schema','pg_toast',
                               'cron','net','extensions','vault','pgsodium',
                               'auth','storage','realtime','graphql',
                               'graphql_public','supabase_migrations')
    $q$);

  UPDATE guardops.shape_picture
     SET request_id = v_req, dispatched_signin_id = v_signin
   WHERE id = v_picture;

  RETURN jsonb_build_object('picture_id', v_picture, 'dispatched', true);
END;
$function$;

REVOKE EXECUTE ON FUNCTION guardops.shape_ask_signed_result(bigint, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.shape_ask_signed_result(bigint, text) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.shape_ask_signed_result(bigint, text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.shape_ask_signed_result(bigint, text) TO service_role;

-- ============================================================
-- 6. public.shape_ask_signed_result wrapper.
-- Points at the new jsonb core. public.shape_ask_signed (bigint) from 0153
-- is left in place for existing bigint callers.
-- ============================================================
CREATE OR REPLACE FUNCTION public.shape_ask_signed_result(
    p_database_id bigint,
    p_kind        text DEFAULT 'WATCH'
)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.shape_ask_signed_result(p_database_id, p_kind); $$;

REVOKE EXECUTE ON FUNCTION public.shape_ask_signed_result(bigint, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.shape_ask_signed_result(bigint, text) FROM anon;
REVOKE EXECUTE ON FUNCTION public.shape_ask_signed_result(bigint, text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.shape_ask_signed_result(bigint, text) TO service_role;
