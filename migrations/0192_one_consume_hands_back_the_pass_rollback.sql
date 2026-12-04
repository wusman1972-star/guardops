-- See ROLLBACK_ORDER.md before running this file. Revert the connect-supabase edge function FIRST.
-- Rollback for 0192: restore pick_token_consume_and_make without pass minting

CREATE OR REPLACE FUNCTION guardops.pick_token_consume_and_make(p_code_hash text, p_pick_code_hash text, p_allowed_refs text[])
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

NOTIFY pgrst, 'reload schema';
