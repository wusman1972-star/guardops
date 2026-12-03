-- Board 12782: latest_job_for_caller() — the door that answers "where do I go?"
-- Reads the caller's customer via caller_customer(), walks to their account,
-- returns the most recent job id. Returns null (never an error) when no job exists.

CREATE OR REPLACE FUNCTION guardops.latest_job_for_caller()
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_customer_id bigint;
  v_account_id  bigint;
  v_job_id      bigint;
BEGIN
  v_customer_id := guardops.caller_customer();
  IF v_customer_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT account_id INTO v_account_id
    FROM guardops.customer
   WHERE id = v_customer_id;

  IF v_account_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT id INTO v_job_id
    FROM guardops.job
   WHERE account_id = v_account_id
   ORDER BY id DESC
   LIMIT 1;

  RETURN v_job_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.latest_job_for_caller() FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION guardops.latest_job_for_caller() TO authenticated;
