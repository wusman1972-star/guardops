-- Board 12942 (hole 1021): replay branch of pick_token_consume_and_make
-- must return a pass, not bare {ok:true}.
-- If the first call committed but its reply was lost, the retry enters the
-- replay branch (used_at is set, pick_token row exists).  The old code
-- returned {ok:true} with no pass, leaving the customer unable to reach the
-- report page.

CREATE OR REPLACE FUNCTION guardops.pick_token_consume_and_make(p_code_hash text, p_pick_code_hash text, p_allowed_refs text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_hand record;
  v_ca   record;
  v_pass text;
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

  IF v_hand.used_at IS NOT NULL THEN
    IF EXISTS (
      SELECT 1 FROM guardops.pick_token
       WHERE code_hash            = p_pick_code_hash
         AND connected_account_id = v_hand.connected_account_id
    ) THEN
      -- Replay branch: first call committed but its reply was lost.
      -- Safe to return a pass here because reaching this branch requires the
      -- correct derived pick hash, which only the edge function can produce;
      -- it is an HMAC under a server-side key the browser never sees.
      SELECT ca.customer_id, ca.account_id
        INTO v_ca
        FROM guardops.connected_account ca
       WHERE ca.id     = v_hand.connected_account_id
         AND ca.status = 'ACTIVE';

      IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
      END IF;

      SELECT pass INTO v_pass
        FROM guardops.report_pass
       WHERE customer_id = v_ca.customer_id
         AND account_id  = v_ca.account_id
         AND expires_at  > clock_timestamp()
       ORDER BY expires_at DESC
       LIMIT 1;

      IF v_pass IS NULL THEN
        v_pass := pg_catalog.encode(extensions.gen_random_bytes(24), 'hex');
        INSERT INTO guardops.report_pass (customer_id, account_id, pass, expires_at)
        VALUES (v_ca.customer_id, v_ca.account_id, v_pass, clock_timestamp() + interval '4 hours');
      END IF;

      RETURN jsonb_build_object('ok', true, 'customer_id', v_ca.customer_id, 'account_id', v_ca.account_id, 'pass', v_pass);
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

  v_pass := pg_catalog.encode(extensions.gen_random_bytes(24), 'hex');

  INSERT INTO guardops.report_pass (customer_id, account_id, pass, expires_at)
  VALUES (v_ca.customer_id, v_ca.account_id, v_pass, clock_timestamp() + interval '4 hours');

  RETURN jsonb_build_object('ok', true, 'customer_id', v_ca.customer_id, 'account_id', v_ca.account_id, 'pass', v_pass);
END;
$function$;

NOTIFY pgrst, 'reload schema';
