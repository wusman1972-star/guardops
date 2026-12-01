-- migrations/0151_the_signed_database_carries_its_signin.sql
-- Board 12551. guardops.watched_database_add never sets connected_account_id,
-- which the check constraint watched_database_one_way_in requires when
-- connect_mode = SIGNED. Add p_connected_account_id as a trailing parameter
-- and derive account_id from the connected account when it is provided,
-- so the edge function (service_role, no guardops.house) can register a
-- SIGNED database on behalf of the customer it just authenticated.

DROP FUNCTION IF EXISTS guardops.watched_database_add(text, text, text, boolean, text);

CREATE OR REPLACE FUNCTION guardops.watched_database_add(
    p_label                text,
    p_project_ref          text    DEFAULT NULL,
    p_connect_mode         text    DEFAULT 'CONNECTION',
    p_is_test              boolean DEFAULT true,
    p_secret_name          text    DEFAULT NULL,
    p_connected_account_id bigint  DEFAULT NULL
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_id          bigint;
  v_account_id  bigint;
  v_mode        text := COALESCE(p_connect_mode, 'CONNECTION');
  v_secret_name text := CASE
                          WHEN v_mode = 'CONNECTION'
                          THEN COALESCE(p_secret_name, 'pending:' || p_label)
                          ELSE p_secret_name
                        END;
BEGIN
  IF p_connected_account_id IS NOT NULL THEN
    SELECT account_id INTO v_account_id
      FROM guardops.connected_account
     WHERE id = p_connected_account_id AND status = 'ACTIVE';
    IF v_account_id IS NULL THEN
      RAISE EXCEPTION 'watched_database_add: connected account % is not active',
                      p_connected_account_id;
    END IF;
  ELSE
    v_account_id := guardops.current_account();
  END IF;

  INSERT INTO guardops.watched_database
    (account_id, label, project_ref, connect_mode, is_test, secret_name, connected_account_id)
  VALUES
    (v_account_id, p_label, p_project_ref, v_mode, p_is_test, v_secret_name, p_connected_account_id)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$function$;

REVOKE EXECUTE ON FUNCTION guardops.watched_database_add(text, text, text, boolean, text, bigint) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION guardops.watched_database_add(text, text, text, boolean, text, bigint) TO service_role;
GRANT  EXECUTE ON FUNCTION guardops.watched_database_add(text, text, text, boolean, text, bigint) TO postgres;
