-- Board 12748: connected_account gets auth_user_id; caller_customer() reads it.
-- Doors (page_for_customer, report_pass_renew, site_handoff_take) are not changed here.

-- ============================================================
-- STEP 1 -- bind a Supabase auth user to a connected_account row.
-- ============================================================

ALTER TABLE guardops.connected_account ADD COLUMN auth_user_id uuid;

-- One auth user may not be bound to two rows.
CREATE UNIQUE INDEX connected_account_auth_user_id_uidx
    ON guardops.connected_account (auth_user_id)
 WHERE auth_user_id IS NOT NULL;

-- ============================================================
-- STEP 2 -- one door: who is the caller's customer?
-- Returns customer_id when the caller has an ACTIVE connected_account,
-- null otherwise.  Never callable by anon.
-- ============================================================

CREATE OR REPLACE FUNCTION guardops.caller_customer()
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_customer_id bigint;
BEGIN
  SELECT customer_id INTO v_customer_id
    FROM guardops.connected_account
   WHERE auth_user_id = auth.uid()
     AND status = 'ACTIVE'
   LIMIT 1;
  RETURN v_customer_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.caller_customer() FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION guardops.caller_customer()
    TO authenticated;
