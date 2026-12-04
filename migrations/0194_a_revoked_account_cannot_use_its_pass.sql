-- Board 12944: a revoked account must not be served a report via its pass.
-- The minting window (pick_token_consume_and_make checks status then mints
-- in a later statement) means a revoke between the two leaves a usable pass
-- for up to four hours.  Fix at the point of use: page_for_customer now
-- refuses any pass whose account has connected_account rows but none active.
-- A customer with no connected_account row at all still passes (email-only).

CREATE OR REPLACE FUNCTION guardops.page_for_customer(p_customer bigint, p_job_id bigint, p_pass text DEFAULT NULL::text)
 RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_cust_account bigint;
  v_job_account  bigint;
  v_caller       bigint;
BEGIN
  IF p_pass IS NOT NULL THEN
    SELECT rp.account_id INTO v_cust_account
      FROM guardops.report_pass rp
     WHERE rp.pass        = p_pass
       AND rp.customer_id = p_customer
       AND clock_timestamp() < rp.expires_at;

    IF NOT FOUND THEN
      RAISE EXCEPTION
        '[PASS REFUSED] pass is invalid, expired, or not issued for customer %',
        p_customer;
    END IF;

    IF EXISTS (
      SELECT 1 FROM guardops.connected_account WHERE account_id = v_cust_account
    ) AND NOT EXISTS (
      SELECT 1 FROM guardops.connected_account WHERE account_id = v_cust_account AND status = 'ACTIVE'
    ) THEN
      RAISE EXCEPTION
        '[PASS REFUSED] pass is invalid, expired, or not issued for customer %',
        p_customer;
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
