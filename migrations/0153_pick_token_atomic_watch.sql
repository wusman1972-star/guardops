-- migrations/0153_pick_token_atomic_watch.sql
-- Board 12553. Six review fixes for the SIGNED database pick flow.
--
--   Finding 1 (code only): projects leg sends p.ref not p.id.
--   Finding 2: pick_token_take_and_add — redeem token and register DB atomically.
--   Finding 3: allowed_refs stored with token; watch leg validates ref against list.
--   Finding 4: public.shape_ask_signed wrapper so the edge function can start
--              a real request the sweep will collect.
--   Finding 5 (code only): pick.html carries database_id to start.html.
--   Finding 6: REVOKE EXECUTE on the three guardops.pick_token_* internal functions
--              from PUBLIC/anon/authenticated; grant to service_role and postgres.

-- ============================================================
-- Step 1: Extend pick_token with allowed_refs, claimed_ref, result_db_id
-- ============================================================
ALTER TABLE guardops.pick_token
  ADD COLUMN IF NOT EXISTS allowed_refs  text[],
  ADD COLUMN IF NOT EXISTS claimed_ref   text,
  ADD COLUMN IF NOT EXISTS result_db_id  bigint;

-- ============================================================
-- Step 2: Finding 6 — REVOKE on existing guardops internal functions.
-- PostgreSQL grants EXECUTE to PUBLIC by default; migration 0152 omitted
-- these REVOKEs on the guardops internals, leaving them reachable by any
-- role with USAGE on the schema (authenticated via migration 0102).
-- ============================================================
REVOKE EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_consume_handoff(text) TO postgres;

REVOKE EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_make(text, bigint) TO postgres;

REVOKE EXECUTE ON FUNCTION guardops.pick_token_take(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_take(text) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_take(text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_take(text) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_take(text) TO postgres;

-- ============================================================
-- Step 3: Finding 3 — New overload of pick_token_make that stores allowed_refs.
-- The old two-argument overload is kept for any existing callers; the edge
-- function will call this three-argument form going forward.
-- ============================================================
CREATE OR REPLACE FUNCTION guardops.pick_token_make(
    p_code_hash            text,
    p_connected_account_id bigint,
    p_allowed_refs         text[] DEFAULT NULL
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

-- Public wrapper for the new three-argument form
CREATE OR REPLACE FUNCTION public.pick_token_make(
    p_code_hash            text,
    p_connected_account_id bigint,
    p_allowed_refs         text[] DEFAULT NULL
)
RETURNS boolean
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_make(p_code_hash, p_connected_account_id, p_allowed_refs); $$;

REVOKE EXECUTE ON FUNCTION public.pick_token_make(text, bigint, text[]) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.pick_token_make(text, bigint, text[]) FROM anon;
REVOKE EXECUTE ON FUNCTION public.pick_token_make(text, bigint, text[]) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.pick_token_make(text, bigint, text[]) TO service_role;

-- ============================================================
-- Step 4: Findings 2 + 3 — pick_token_take_and_add.
-- Atomically consumes the pick token and registers the SIGNED database in a
-- single transaction.  On a retry with the same token and ref it returns the
-- original database_id without writing a second row (idempotent).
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

  -- Idempotent replay: same token + same ref + result already stored.
  IF v_tok.used_at IS NOT NULL THEN
    IF v_tok.claimed_ref = p_project_ref AND v_tok.result_db_id IS NOT NULL THEN
      RETURN jsonb_build_object('ok', true, 'database_id', v_tok.result_db_id);
    END IF;
    RETURN jsonb_build_object('ok', false, 'why', 'already used');
  END IF;

  IF clock_timestamp() >= v_tok.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too late');
  END IF;

  -- Finding 3: reject a ref that was not in the list offered to this customer.
  IF v_tok.allowed_refs IS NOT NULL
     AND array_length(v_tok.allowed_refs, 1) > 0
     AND NOT (p_project_ref = ANY(v_tok.allowed_refs))
  THEN
    RETURN jsonb_build_object('ok', false, 'why', 'ref not in list');
  END IF;

  SELECT ca.account_id, ca.token_secret_name
    INTO v_ca
    FROM guardops.connected_account ca
   WHERE ca.id = v_tok.connected_account_id AND ca.status = 'ACTIVE';

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  -- Register the database in the same transaction as the token redemption
  -- (Finding 2: no window where the token is spent but the row does not exist).
  v_db_id := guardops.watched_database_add(
    p_label                => p_label,
    p_project_ref          => p_project_ref,
    p_connect_mode         => 'SIGNED',
    p_is_test              => COALESCE(p_is_test, false),
    p_secret_name          => v_ca.token_secret_name,
    p_connected_account_id => v_tok.connected_account_id
  );

  -- Stamp the token with the result so a retry returns the same database_id.
  UPDATE guardops.pick_token
     SET used_at      = clock_timestamp(),
         claimed_ref  = p_project_ref,
         result_db_id = v_db_id
   WHERE id = v_tok.id;

  RETURN jsonb_build_object('ok', true, 'database_id', v_db_id);
END;
$function$;

REVOKE EXECUTE ON FUNCTION guardops.pick_token_take_and_add(text, text, text, boolean) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_take_and_add(text, text, text, boolean) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_take_and_add(text, text, text, boolean) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_take_and_add(text, text, text, boolean) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_take_and_add(text, text, text, boolean) TO postgres;

-- Public wrapper
CREATE OR REPLACE FUNCTION public.pick_token_take_and_add(
    p_code_hash   text,
    p_project_ref text,
    p_label       text,
    p_is_test     boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_take_and_add(p_code_hash, p_project_ref, p_label, p_is_test); $$;

REVOKE EXECUTE ON FUNCTION public.pick_token_take_and_add(text, text, text, boolean) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.pick_token_take_and_add(text, text, text, boolean) FROM anon;
REVOKE EXECUTE ON FUNCTION public.pick_token_take_and_add(text, text, text, boolean) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.pick_token_take_and_add(text, text, text, boolean) TO service_role;

-- ============================================================
-- Step 5: Finding 4 — Public wrapper for shape_ask_signed.
-- The edge function calls this via clean.rpc() to start a real snapshot
-- request that the shape_sweep can collect, replacing the placeholder
-- take_shape path that the sweep never collected for SIGNED databases.
-- ============================================================
CREATE OR REPLACE FUNCTION public.shape_ask_signed(
    p_database_id bigint,
    p_kind        text DEFAULT 'WATCH'
)
RETURNS bigint
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.shape_ask_signed(p_database_id, p_kind); $$;

REVOKE EXECUTE ON FUNCTION public.shape_ask_signed(bigint, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.shape_ask_signed(bigint, text) FROM anon;
REVOKE EXECUTE ON FUNCTION public.shape_ask_signed(bigint, text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.shape_ask_signed(bigint, text) TO service_role;
