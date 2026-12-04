-- Board 12949: a pass must belong to the connection that issued it.
-- Part a: add connected_account_id to report_pass (nullable; existing rows have no connection recorded).
-- Part b: site_handoff_take and both branches of pick_token_consume_and_make
--         now write the issuing connected_account_id into the new column.
-- Part c: page_for_customer tightens: when a pass carries a connected_account_id,
--         refuse unless that exact row is ACTIVE; NULL passes keep the 0194 guard.

ALTER TABLE guardops.report_pass
  ADD COLUMN IF NOT EXISTS connected_account_id bigint
    REFERENCES guardops.connected_account(id);

CREATE OR REPLACE FUNCTION guardops.site_handoff_take(p_code_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_hand record;
  v_cust bigint;
  v_acct bigint;
  v_pass text;
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RETURN jsonb_build_object('ok', false, 'why', 'invalid code');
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
    INTO v_cust, v_acct
    FROM guardops.connected_account ca
   WHERE ca.id     = v_hand.connected_account_id
     AND ca.status = 'ACTIVE';

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  UPDATE guardops.site_handoff
     SET used_at = clock_timestamp()
   WHERE id = v_hand.id;

  v_pass := pg_catalog.encode(extensions.gen_random_bytes(24), 'hex');

  INSERT INTO guardops.report_pass (customer_id, account_id, pass, expires_at, connected_account_id)
  VALUES (v_cust, v_acct, v_pass, clock_timestamp() + interval '4 hours', v_hand.connected_account_id);

  RETURN jsonb_build_object(
    'ok',          true,
    'customer_id', v_cust,
    'account_id',  v_acct,
    'pass',        v_pass
  );
END;
$function$;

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
       WHERE customer_id          = v_ca.customer_id
         AND account_id           = v_ca.account_id
         AND connected_account_id = v_hand.connected_account_id
         AND expires_at           > clock_timestamp()
       ORDER BY expires_at DESC
       LIMIT 1;

      IF v_pass IS NULL THEN
        v_pass := pg_catalog.encode(extensions.gen_random_bytes(24), 'hex');
        INSERT INTO guardops.report_pass (customer_id, account_id, pass, expires_at, connected_account_id)
        VALUES (v_ca.customer_id, v_ca.account_id, v_pass, clock_timestamp() + interval '4 hours', v_hand.connected_account_id);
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

  INSERT INTO guardops.report_pass (customer_id, account_id, pass, expires_at, connected_account_id)
  VALUES (v_ca.customer_id, v_ca.account_id, v_pass, clock_timestamp() + interval '4 hours', v_hand.connected_account_id);

  RETURN jsonb_build_object('ok', true, 'customer_id', v_ca.customer_id, 'account_id', v_ca.account_id, 'pass', v_pass);
END;
$function$;

CREATE OR REPLACE FUNCTION guardops.page_for_customer(p_customer bigint, p_job_id bigint, p_pass text DEFAULT NULL::text)
 RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_cust_account   bigint;
  v_conn_acct_id   bigint;
  v_job_account    bigint;
  v_caller         bigint;
BEGIN
  IF p_pass IS NOT NULL THEN
    SELECT rp.account_id, rp.connected_account_id
      INTO v_cust_account, v_conn_acct_id
      FROM guardops.report_pass rp
     WHERE rp.pass        = p_pass
       AND rp.customer_id = p_customer
       AND clock_timestamp() < rp.expires_at;

    IF NOT FOUND THEN
      RAISE EXCEPTION
        '[PASS REFUSED] pass is invalid, expired, or not issued for customer %',
        p_customer;
    END IF;

    IF v_conn_acct_id IS NOT NULL THEN
      IF NOT EXISTS (
        SELECT 1 FROM guardops.connected_account
         WHERE id = v_conn_acct_id AND status = 'ACTIVE'
      ) THEN
        RAISE EXCEPTION
          '[PASS REFUSED] pass is invalid, expired, or not issued for customer %',
          p_customer;
      END IF;
    ELSE
      IF EXISTS (
        SELECT 1 FROM guardops.connected_account WHERE account_id = v_cust_account
      ) AND NOT EXISTS (
        SELECT 1 FROM guardops.connected_account WHERE account_id = v_cust_account AND status = 'ACTIVE'
      ) THEN
        RAISE EXCEPTION
          '[PASS REFUSED] pass is invalid, expired, or not issued for customer %',
          p_customer;
      END IF;
    END IF;

    UPDATE guardops.report_pass
       SET used_at = clock_timestamp()
     WHERE pass = p_pass AND used_at IS NULL;

    SELECT j.account_id INTO v_job_account
      FROM guardops.job j
     WHERE j.id = p_job_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'job % not found', p_job_id;
    END IF;

    IF v_job_account IS DISTINCT FROM v_cust_account THEN
      RAISE EXCEPTION
        '[NOT YOURS] job % does not belong to customer %''s account',
        p_job_id, p_customer;
    END IF;

    PERFORM guardops.mint_house(v_cust_account);

  ELSE
    v_caller := guardops.caller_customer();

    IF v_caller IS NOT NULL THEN
      IF p_customer IS DISTINCT FROM v_caller THEN
        RAISE EXCEPTION
          '[NOT YOURS] customer % does not belong to the signed-in user',
          p_customer;
      END IF;

      PERFORM guardops.act_as_house(v_caller);

      SELECT j.account_id INTO v_job_account
        FROM guardops.job j
       WHERE j.id = p_job_id;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'job % not found', p_job_id;
      END IF;

      IF v_job_account IS DISTINCT FROM guardops.current_account() THEN
        RAISE EXCEPTION
          '[NOT YOURS] job % does not belong to the signed-in account',
          p_job_id;
      END IF;

    ELSE
      PERFORM guardops.act_as_house(p_customer);

      SELECT c.account_id INTO v_cust_account
        FROM guardops.customer c
       WHERE c.id = p_customer;

      IF v_cust_account IS DISTINCT FROM guardops.current_account() THEN
        RAISE EXCEPTION
          '[NOT YOURS] customer % does not belong to the signed-in account',
          p_customer;
      END IF;

      SELECT j.account_id INTO v_job_account
        FROM guardops.job j
       WHERE j.id = p_job_id;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'job % not found', p_job_id;
      END IF;

      IF v_job_account IS DISTINCT FROM guardops.current_account() THEN
        RAISE EXCEPTION
          '[NOT YOURS] job % does not belong to the signed-in account',
          p_job_id;
      END IF;
    END IF;
  END IF;

  RETURN QUERY SELECT * FROM guardops.page_lines(p_customer, p_job_id);
END
$function$;

NOTIFY pgrst, 'reload schema';
