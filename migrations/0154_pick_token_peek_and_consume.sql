-- migrations/0154_pick_token_peek_and_consume.sql
-- Board 12556. Fixes Finding 1: handoff consumed before the project list is in hand.
--
-- Adds two functions:
--   1. pick_token_peek_handoff: validates without consuming, so a failed project-list
--      fetch leaves the handoff intact and the customer can retry.
--   2. pick_token_consume_and_make: atomically consumes the handoff and creates the
--      pick token after the project list is ready. A row-level lock prevents two
--      concurrent requests from creating independent pick sessions.

-- ============================================================
-- FUNCTION: guardops.pick_token_peek_handoff
-- Reads and validates a site_handoff without consuming it.
-- Returns the same payload as pick_token_consume_handoff but does not
-- set used_at, so a failed project-list fetch does not strand the customer.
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
  IF v_hand.used_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'why', 'already used');
  END IF;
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

REVOKE EXECUTE ON FUNCTION guardops.pick_token_peek_handoff(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_peek_handoff(text) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_peek_handoff(text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_peek_handoff(text) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_peek_handoff(text) TO postgres;

-- ============================================================
-- FUNCTION: guardops.pick_token_consume_and_make
-- Atomically consumes the site_handoff and inserts a pick token.
-- Called after the project list is in hand; the FOR UPDATE lock on the
-- handoff row serializes concurrent calls so only one pick session is created.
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
  IF v_hand.used_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'why', 'already used');
  END IF;
  IF clock_timestamp() >= v_hand.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too late');
  END IF;

  SELECT ca.customer_id, ca.account_id
    INTO v_ca
    FROM guardops.connected_account ca
   WHERE ca.id     = v_hand.connected_account_id
     AND ca.status = 'ACTIVE';

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  -- Consume the handoff and create the pick token in one committed step.
  UPDATE guardops.site_handoff
     SET used_at = clock_timestamp()
   WHERE id = v_hand.id;

  INSERT INTO guardops.pick_token (code_hash, connected_account_id, allowed_refs)
  VALUES (p_pick_code_hash, v_hand.connected_account_id, p_allowed_refs);

  RETURN jsonb_build_object('ok', true);
END;
$function$;

REVOKE EXECUTE ON FUNCTION guardops.pick_token_consume_and_make(text, text, text[]) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_consume_and_make(text, text, text[]) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.pick_token_consume_and_make(text, text, text[]) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_consume_and_make(text, text, text[]) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.pick_token_consume_and_make(text, text, text[]) TO postgres;

-- ============================================================
-- PUBLIC WRAPPERS (called by the edge function via clean.rpc())
-- ============================================================

CREATE OR REPLACE FUNCTION public.pick_token_peek_handoff(p_code_hash text)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_peek_handoff(p_code_hash); $$;

REVOKE EXECUTE ON FUNCTION public.pick_token_peek_handoff(text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.pick_token_peek_handoff(text) FROM anon;
REVOKE EXECUTE ON FUNCTION public.pick_token_peek_handoff(text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.pick_token_peek_handoff(text) TO service_role;

CREATE OR REPLACE FUNCTION public.pick_token_consume_and_make(
    p_code_hash      text,
    p_pick_code_hash text,
    p_allowed_refs   text[]
)
RETURNS jsonb
LANGUAGE sql SECURITY DEFINER SET search_path TO ''
AS $$ SELECT guardops.pick_token_consume_and_make(p_code_hash, p_pick_code_hash, p_allowed_refs); $$;

REVOKE EXECUTE ON FUNCTION public.pick_token_consume_and_make(text, text, text[]) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.pick_token_consume_and_make(text, text, text[]) FROM anon;
REVOKE EXECUTE ON FUNCTION public.pick_token_consume_and_make(text, text, text[]) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.pick_token_consume_and_make(text, text, text[]) TO service_role;
