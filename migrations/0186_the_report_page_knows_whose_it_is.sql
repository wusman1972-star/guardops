-- 0186: page_for_customer signed-in path now reads the customer from the
-- sign-in (caller_customer) instead of trusting the caller-supplied p_customer,
-- calls act_as_house before any current_account() call on every signed-in route,
-- and falls back to service-role path when caller_customer() is null.
-- The pass path is unchanged byte-for-byte.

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
    -- Pass path: validate the report pass for this exact customer.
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

    -- Record first use for audit.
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

    -- Mint the house so act_as_house (called by page_lines) can short-circuit
    -- without a JWT. Without this call page_lines would see role=anon, no JWT
    -- subject, and refuse with [NO HOUSE].
    PERFORM guardops.mint_house(v_cust_account);

  ELSE
    v_caller := guardops.caller_customer();

    IF v_caller IS NOT NULL THEN
      -- Signed-in JWT path: bind to the customer that owns this JWT.
      IF p_customer IS DISTINCT FROM v_caller THEN
        RAISE EXCEPTION
          '[NOT YOURS] customer % does not belong to the signed-in user',
          p_customer;
      END IF;

      -- Set the house BEFORE any current_account() call.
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
      -- Service-role / no-JWT path: pre-0186 behaviour exactly.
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

GRANT EXECUTE ON FUNCTION guardops.page_for_customer(bigint, bigint, text) TO anon, authenticated, postgres, service_role;
