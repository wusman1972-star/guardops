-- migrations/0148_token_name_carries_a_collision_suffix.sql
-- Board 12496.
--
-- The edge function now names vault secrets as:
--   SUPABASE_OAUTH_TOKEN_<ms-timestamp>_<8-char-base64url>
-- (the suffix prevents two simultaneous callbacks colliding on the same name).
--
-- Migrations 0143 (secret_seal) and 0143 (secret_read) were deployed with the
-- old pattern '^SUPABASE_OAUTH_TOKEN_[0-9]+$', which rejects the new suffix.
-- This migration widens both guards to allow the optional suffix.

-- ========================================================================
-- FUNCTION: secret_seal  (widens name guard)
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.secret_seal(p_name text, p_value text, p_note text)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
BEGIN
  IF p_name !~ '^SUPABASE_OAUTH_TOKEN_[0-9]+(_[A-Za-z0-9_-]+)?$' THEN
    RAISE EXCEPTION 'secret_seal: this door only seals sign-in tokens';
  END IF;
  PERFORM vault.create_secret(p_value, p_name, p_note);
END;
$$;
REVOKE ALL     ON FUNCTION guardops.secret_seal(text, text, text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.secret_seal(text, text, text) TO service_role;

-- ========================================================================
-- FUNCTION: secret_read  (widens name guard)
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.secret_read(p_name text)
  RETURNS text
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
  SELECT s.decrypted_secret
    FROM vault.decrypted_secrets s
   WHERE s.name = p_name
     AND (    p_name IN ('SUPABASE_OAUTH_CLIENT_ID',
                         'SUPABASE_OAUTH_CLIENT_SECRET',
                         'GUARDOPS_REFRESH_KEY')
           OR p_name ~ '^SUPABASE_OAUTH_TOKEN_[0-9]+(_[A-Za-z0-9_-]+)?$');
$$;
REVOKE ALL     ON FUNCTION guardops.secret_read(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.secret_read(text) TO service_role;

-- ========================================================================
-- PROOF
-- 1. secret_seal accepts old format    SUPABASE_OAUTH_TOKEN_<digits>
-- 2. secret_seal accepts new format    SUPABASE_OAUTH_TOKEN_<digits>_<suffix>
-- 3. secret_seal rejects an arbitrary name
-- 4. secret_read reads back the new-format secret
-- ========================================================================
DO $proof$
DECLARE
  v_old_name text := 'SUPABASE_OAUTH_TOKEN_9030001';
  v_new_name text := 'SUPABASE_OAUTH_TOKEN_9030002_abcd1234';
  v_bad_name text := 'ARBITRARY_SECRET_NAME';
  v_raised   boolean;
  v_why      text;
  v_val      text;
  v_n        bigint;
BEGIN
  BEGIN

    -- proof 1: old format accepted
    v_raised := false;
    BEGIN
      PERFORM guardops.secret_seal(v_old_name, '{"t":"proof1"}', 'proof-0148-old');
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof1 old_format_seal raised=% want_raised=false pass=%',
        v_raised, (NOT v_raised);
    IF v_raised THEN
      RAISE EXCEPTION '0148 proof1: old-format name rejected by secret_seal: %', v_why;
    END IF;

    -- proof 2: new format accepted
    v_raised := false;
    BEGIN
      PERFORM guardops.secret_seal(v_new_name, '{"t":"proof2"}', 'proof-0148-new');
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof2 new_format_seal raised=% want_raised=false pass=%',
        v_raised, (NOT v_raised);
    IF v_raised THEN
      RAISE EXCEPTION '0148 proof2: new-format name rejected by secret_seal: %', v_why;
    END IF;

    -- proof 3: arbitrary name rejected
    v_raised := false;
    BEGIN
      PERFORM guardops.secret_seal(v_bad_name, '{"t":"proof3"}', 'proof-0148-bad');
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof3 bad_name_seal raised=% want_raised=true pass=%',
        v_raised, v_raised;
    IF NOT v_raised THEN
      RAISE EXCEPTION '0148 proof3: arbitrary name must be rejected by secret_seal';
    END IF;

    -- proof 4: new-format name is readable back
    v_val := guardops.secret_read(v_new_name);
    RAISE NOTICE 'proof4 new_format_read val_len=% want_gt_0 pass=%',
        length(COALESCE(v_val, '')), (length(COALESCE(v_val, '')) > 0);
    IF v_val IS NULL OR length(v_val) = 0 THEN
      RAISE EXCEPTION '0148 proof4: new-format secret read returned empty';
    END IF;

    RAISE NOTICE '0148 all proof items passed — cleaning up sealed secrets';
    RAISE EXCEPTION 'proof/0148/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0148/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  -- Clean up vault secrets (rollback doesn't reach vault.create_secret).
  DELETE FROM vault.secrets WHERE name IN (v_old_name, v_new_name);

  SELECT count(*) INTO v_n FROM vault.secrets WHERE name LIKE 'SUPABASE_OAUTH_TOKEN_903000%';
  ASSERT v_n = 0, 'proof-0148: ' || v_n || ' vault secrets remain after cleanup';
  RAISE NOTICE 'proof/0148: nothing left behind';
END
$proof$;
