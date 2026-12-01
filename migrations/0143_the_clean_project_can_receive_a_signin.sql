-- migrations/0143_the_clean_project_can_receive_a_signin.sql
-- Board 12473. The seven sign-in doors and the tables they need.
--
-- Two tables the board names: connect_request (handshake in flight),
-- site_handoff (handoff code, stored hashed).
-- Third table: customer_org — needed by signin_who, absent from both
-- projects (gops_signin_who references it but it was never migrated there).
--
-- Seven doors (gops_ prefix dropped; names say what they do):
--   secret_read, secret_seal, connect_start, connect_take,
--   connect_finish, signin_who, site_handoff_make.
--
-- Eight known holes — addressed per-door below.

-- ========================================================================
-- TABLE: connect_request  (hole 3: expires_at; hole 1: UNIQUE state)
-- ========================================================================
CREATE TABLE IF NOT EXISTS guardops.connect_request (
    id            bigserial    PRIMARY KEY,
    state         text         NOT NULL,
    code_verifier text,
    account_id    bigint,
    created_at    timestamptz  NOT NULL DEFAULT now(),
    expires_at    timestamptz  NOT NULL DEFAULT now() + interval '10 minutes',
    taken_at      timestamptz,
    finished_at   timestamptz,
    outcome       text,
    CONSTRAINT connect_request_state_unique UNIQUE (state)
);
CREATE INDEX IF NOT EXISTS connect_request_expires_idx
    ON guardops.connect_request (expires_at)
    WHERE finished_at IS NULL;
REVOKE ALL ON TABLE guardops.connect_request FROM PUBLIC, anon, authenticated;

-- ========================================================================
-- TABLE: site_handoff  (hole 4: code_hash only, never the plain code)
-- ========================================================================
CREATE TABLE IF NOT EXISTS guardops.site_handoff (
    id                   bigserial    PRIMARY KEY,
    code_hash            text         NOT NULL,
    connected_account_id bigint       NOT NULL
        REFERENCES guardops.connected_account (id),
    created_at           timestamptz  NOT NULL DEFAULT now(),
    expires_at           timestamptz  NOT NULL DEFAULT now() + interval '10 minutes',
    used_at              timestamptz
);
CREATE INDEX IF NOT EXISTS site_handoff_expires_idx
    ON guardops.site_handoff (expires_at)
    WHERE used_at IS NULL;
REVOKE ALL ON TABLE guardops.site_handoff FROM PUBLIC, anon, authenticated;

-- ========================================================================
-- TABLE: customer_org  (org membership; consumed by signin_who)
-- ========================================================================
CREATE TABLE IF NOT EXISTS guardops.customer_org (
    id          bigserial  PRIMARY KEY,
    account_id  bigint     NOT NULL,
    customer_id bigint     NOT NULL REFERENCES guardops.customer (id),
    org_id      text       NOT NULL,
    org_name    text,
    CONSTRAINT customer_org_account_org UNIQUE (account_id, org_id)
);
REVOKE ALL ON TABLE guardops.customer_org FROM PUBLIC, anon, authenticated;

-- ========================================================================
-- FUNCTION: secret_read
-- Hole 5: token never leaves db as a plain column value.
-- Hole 8: SECURITY DEFINER; only service_role may execute.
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
           OR p_name ~ '^SUPABASE_OAUTH_TOKEN_[0-9]+$');
$$;
REVOKE ALL     ON FUNCTION guardops.secret_read(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.secret_read(text) TO service_role;

-- ========================================================================
-- FUNCTION: secret_seal
-- Hole 5: seals a sign-in token in vault by name; name pattern enforced.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.secret_seal(p_name text, p_value text, p_note text)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
BEGIN
  IF p_name !~ '^SUPABASE_OAUTH_TOKEN_[0-9]+$' THEN
    RAISE EXCEPTION 'secret_seal: this door only seals sign-in tokens';
  END IF;
  PERFORM vault.create_secret(p_value, p_name, p_note);
END;
$$;
REVOKE ALL     ON FUNCTION guardops.secret_seal(text, text, text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.secret_seal(text, text, text) TO service_role;

-- ========================================================================
-- FUNCTION: connect_start
-- Hole 1: state length guard (table UNIQUE constraint closes replay).
-- Hole 2: verifier stored server-side only; never returned anywhere.
-- Hole 3: expires_at set at insert via column default (10 min).
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.connect_start(p_state text, p_verifier text)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
BEGIN
  IF p_state    IS NULL OR length(p_state)    < 32 THEN
    RAISE EXCEPTION 'connect_start: state must be at least 32 characters';
  END IF;
  IF p_verifier IS NULL OR length(p_verifier) < 32 THEN
    RAISE EXCEPTION 'connect_start: verifier must be at least 32 characters';
  END IF;
  INSERT INTO guardops.connect_request (state, code_verifier)
  VALUES (p_state, p_verifier);
END;
$$;
REVOKE ALL     ON FUNCTION guardops.connect_start(text, text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.connect_start(text, text) TO service_role;

-- ========================================================================
-- FUNCTION: connect_take
-- Hole 1: FOR UPDATE + taken_at check → second caller gets NULL.
-- Hole 2: code_verifier nulled in same UPDATE; verifier deleted when taken.
-- Hole 3: expires_at > now() checked before taking.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.connect_take(p_state text)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_id       bigint;
  v_verifier text;
BEGIN
  -- Lock the row; a concurrent caller blocks here, then finds taken_at set.
  SELECT id, code_verifier
    INTO v_id, v_verifier
    FROM guardops.connect_request
   WHERE state       = p_state
     AND taken_at    IS NULL
     AND finished_at IS NULL
     AND expires_at  > now()
   FOR UPDATE;

  IF v_id IS NULL THEN
    RETURN NULL;
  END IF;

  -- Atomically mark taken and destroy the verifier.
  UPDATE guardops.connect_request
     SET taken_at      = now(),
         code_verifier = NULL
   WHERE id = v_id;

  RETURN v_verifier;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.connect_take(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.connect_take(text) TO service_role;

-- ========================================================================
-- FUNCTION: connect_finish
-- Hole 3: refuses if handshake is expired (expires_at > now() check).
-- Hole 5: stores token_secret_name only; token value never touches a column.
-- Hole 7: signin_retire_others keeps at most one ACTIVE row.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.connect_finish(
    p_state       text,
    p_outcome     text,
    p_secret_name text,
    p_expires_at  timestamptz DEFAULT NULL
) RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_new bigint;
BEGIN
  UPDATE guardops.connect_request
     SET finished_at = now(),
         outcome     = p_outcome
   WHERE state       = p_state
     AND finished_at IS NULL
     AND expires_at  > now();

  IF NOT FOUND THEN
    RAISE EXCEPTION 'connect_finish: handshake not found, already finished, or expired';
  END IF;

  IF p_outcome = 'APPROVED' AND p_secret_name IS NOT NULL THEN
    INSERT INTO guardops.connected_account
        (provider, approved_at, token_secret_name, status, expires_at)
    VALUES (
        'supabase',
        now(),
        p_secret_name,
        'ACTIVE',
        COALESCE(p_expires_at, now() + interval '1 day')
    )
    RETURNING id INTO v_new;

    BEGIN
      PERFORM guardops.signin_retire_others(v_new);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING '[ONE SIGN-IN] could not retire earlier sign-ins behind %: %',
          v_new, left(SQLERRM, 200);
    END;
  END IF;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.connect_finish(text, text, text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.connect_finish(text, text, text, timestamptz) TO service_role;

-- ========================================================================
-- FUNCTION: signin_who
-- Hole 6: PARTIAL — connect_finish creates the connected_account row before
--   this call; if signin_who raises, that row's customer_id stays NULL.
--   The two-call design is structural in the edge-function flow; both calls
--   must succeed for a clean handshake. Orphan rows are retired by
--   signin_retire_others on the next successful sign-in by the same customer.
-- Hole 7: house_from_signin finds existing customer by external_id;
--   signin_retire_others retires older ACTIVE rows.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.signin_who(
    p_secret_name text,
    p_external_id text,
    p_email       text,
    p_orgs        jsonb
) RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_customer bigint;
  o          record;
  v_slug     text;
  v_new      bigint;
  v_acctname text;
  v_house    bigint;
BEGIN
  -- 1. do we already know one of these organisations?
  SELECT co.customer_id INTO v_customer
    FROM guardops.customer_org co
    JOIN jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
      ON co.org_id = e->>'id'
   ORDER BY co.id LIMIT 1;

  -- S4 guard: a shared-org match must not file a different provider user into
  -- this house. When external_id looks like a generated signin- token,
  -- org match is the only identity signal and this guard must not fire.
  IF v_customer IS NOT NULL
     AND btrim(COALESCE(p_external_id, '')) NOT LIKE 'signin-%'
     AND NOT EXISTS (
           SELECT 1 FROM guardops.customer
            WHERE id          = v_customer
              AND provider    = 'supabase'
              AND external_id = btrim(COALESCE(p_external_id, ''))
         )
  THEN
    v_customer := NULL;
  END IF;

  -- 2. no match → new sign-in, mint a house
  IF v_customer IS NULL THEN
    IF COALESCE(btrim(p_external_id), '') = '' THEN
      RAISE EXCEPTION 'a customer needs something to be filed under';
    END IF;
    SELECT COALESCE(NULLIF(btrim(e->>'name'), ''), NULLIF(btrim(e->>'id'), ''))
      INTO v_acctname
      FROM jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
     WHERE COALESCE(e->>'id', '') <> ''
     LIMIT 1;
    v_customer := guardops.house_from_signin(
        COALESCE(v_acctname, p_external_id), p_external_id, p_email);
  ELSE
    UPDATE guardops.customer
       SET last_seen = now(),
           email     = COALESCE(email, NULLIF(btrim(p_email), ''))
     WHERE id = v_customer;
  END IF;

  -- 3. customer's house
  SELECT account_id INTO v_house FROM guardops.customer WHERE id = v_customer;

  -- 4. remember every org, homed to this house
  FOR o IN
    SELECT e->>'id'   AS id,
           e->>'name' AS name
      FROM jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
     WHERE COALESCE(e->>'id', '') <> ''
  LOOP
    INSERT INTO guardops.customer_org (account_id, customer_id, org_id, org_name)
         VALUES (v_house, v_customer, o.id, o.name)
    ON CONFLICT (account_id, org_id) DO NOTHING;
  END LOOP;

  -- 5. stamp the connected_account and re-home it to the customer's house
  WITH stamped AS (
    UPDATE guardops.connected_account
       SET customer_id = v_customer,
           account_id  = v_house
     WHERE token_secret_name = p_secret_name
    RETURNING id, status, approved_at
  )
  SELECT s.id INTO v_new
    FROM stamped s
   WHERE s.status = 'ACTIVE'
   ORDER BY s.approved_at DESC, s.id DESC
   LIMIT 1;

  -- 6. record org_slug on the connected_account
  SELECT e->>'id' INTO v_slug
    FROM jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
   WHERE COALESCE(e->>'id', '') <> ''
   LIMIT 1;
  IF v_slug IS NOT NULL AND v_new IS NOT NULL THEN
    UPDATE guardops.connected_account
       SET org_slug = v_slug
     WHERE id = v_new AND org_slug IS NULL;
  END IF;

  -- 7. retire older sign-ins
  IF v_new IS NOT NULL THEN
    BEGIN
      PERFORM guardops.signin_retire_others(v_new);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING '[ONE SIGN-IN] could not retire earlier sign-ins behind %: %',
          v_new, left(SQLERRM, 200);
    END;
  END IF;

  RETURN v_customer;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.signin_who(text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.signin_who(text, text, text, jsonb) TO service_role;

-- ========================================================================
-- FUNCTION: site_handoff_make
-- Hole 4: p_code_hash is what the caller hashed; plain code never touches db.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.site_handoff_make(p_code_hash text, p_secret_name text)
  RETURNS boolean
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_account bigint;
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RAISE EXCEPTION 'site_handoff_make: a handoff needs a proper code hash';
  END IF;
  SELECT id INTO v_account
    FROM guardops.connected_account
   WHERE token_secret_name = p_secret_name
     AND status = 'ACTIVE'
   ORDER BY id DESC LIMIT 1;
  IF v_account IS NULL THEN
    RAISE EXCEPTION 'site_handoff_make: no live sign-in behind that approval';
  END IF;
  INSERT INTO guardops.site_handoff (code_hash, connected_account_id)
       VALUES (p_code_hash, v_account);
  RETURN true;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.site_handoff_make(text, text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.site_handoff_make(text, text) TO service_role;

-- ========================================================================
-- PROOF
-- 1. All 7 doors read back live with pg_get_functiondef.
-- 2. connect_take once → verifier; second time → NULL.
-- 3. Expired handshake cannot be taken.
-- 4. site_handoff row holds a hash, not the code.
-- 5. anon has no EXECUTE on any new door.
-- ========================================================================
DO $proof$
DECLARE
  v_fndef  text;
  v_count  bigint;
  v_v1     text;
  v_v2     text;
  v_state1 text := 'proof0143state_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  v_state2 text := 'proof0143state_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
  v_hash   text := 'proof0143hash_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  v_acct   bigint;
  v_cust   bigint;
  v_conn   bigint;
  v_n      bigint;
BEGIN
  BEGIN

    -- proof 1: all 7 doors readable via pg_get_functiondef
    SELECT count(*) INTO v_count
      FROM pg_proc
     WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops')
       AND proname IN ('secret_read','secret_seal','connect_start','connect_take',
                       'connect_finish','signin_who','site_handoff_make');
    RAISE NOTICE 'proof1 door_count=%', v_count;
    IF v_count <> 7 THEN
      RAISE EXCEPTION '0143 proof1: expected 7 doors, found %', v_count;
    END IF;
    FOR v_fndef IN
      SELECT pg_get_functiondef(oid)
        FROM pg_proc
       WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops')
         AND proname IN ('secret_read','secret_seal','connect_start','connect_take',
                         'connect_finish','signin_who','site_handoff_make')
       ORDER BY proname
    LOOP
      IF v_fndef IS NULL OR length(v_fndef) < 50 THEN
        RAISE EXCEPTION '0143 proof1: a door body is missing or too short';
      END IF;
    END LOOP;
    RAISE NOTICE 'proof1 all_7_doors_read pass=true';

    -- fixture
    INSERT INTO guardops.account (name) VALUES ('proof-0143') RETURNING id INTO v_acct;
    INSERT INTO guardops.customer (account_id, external_id)
         VALUES (v_acct, 'proof-0143-ext') RETURNING id INTO v_cust;
    INSERT INTO guardops.connected_account
        (account_id, customer_id, token_secret_name, status)
    VALUES (v_acct, v_cust, 'SUPABASE_OAUTH_TOKEN_9000001', 'ACTIVE')
    RETURNING id INTO v_conn;

    -- proof 2a: first connect_take returns the verifier
    PERFORM guardops.connect_start(v_state1,
        'proof0143verifier_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');
    v_v1 := guardops.connect_take(v_state1);
    RAISE NOTICE 'proof2a first_take="%"', left(v_v1, 20);
    IF v_v1 IS NULL OR v_v1 NOT LIKE 'proof0143verifier%' THEN
      RAISE EXCEPTION '0143 proof2a: first connect_take must return verifier, got %', v_v1;
    END IF;
    -- verify verifier is now NULL in the row (deleted when taken — hole 2)
    PERFORM 1 FROM guardops.connect_request
     WHERE state = v_state1 AND code_verifier IS NULL AND taken_at IS NOT NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION '0143 proof2a: verifier must be nulled and taken_at set after take';
    END IF;
    RAISE NOTICE 'proof2a verifier_nulled pass=true';

    -- proof 2b: second connect_take returns NULL
    v_v2 := guardops.connect_take(v_state1);
    RAISE NOTICE 'proof2b second_take="%"', v_v2;
    IF v_v2 IS NOT NULL THEN
      RAISE EXCEPTION '0143 proof2b: second connect_take must return NULL, got %', v_v2;
    END IF;
    RAISE NOTICE 'proof2b one_time_use pass=true';

    -- proof 3: expired handshake cannot be taken
    INSERT INTO guardops.connect_request (state, code_verifier, expires_at)
    VALUES (v_state2, 'proof0143verifier_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
            now() - interval '1 second');
    v_v1 := guardops.connect_take(v_state2);
    RAISE NOTICE 'proof3 expired_take="%"', v_v1;
    IF v_v1 IS NOT NULL THEN
      RAISE EXCEPTION '0143 proof3: expired connect_take must return NULL';
    END IF;
    RAISE NOTICE 'proof3 expiry_enforced pass=true';

    -- proof 4: site_handoff_make stores hash; row holds hash not code
    PERFORM guardops.site_handoff_make(v_hash, 'SUPABASE_OAUTH_TOKEN_9000001');
    PERFORM 1 FROM guardops.site_handoff
     WHERE code_hash = v_hash AND connected_account_id = v_conn;
    IF NOT FOUND THEN
      RAISE EXCEPTION '0143 proof4: site_handoff row not found by hash';
    END IF;
    RAISE NOTICE 'proof4 handoff_holds_hash pass=true';

    -- proof 5: anon has no EXECUTE on any of the 7 doors
    IF has_function_privilege('anon',
        'guardops.secret_read(text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0143 proof5: anon must not execute secret_read';
    END IF;
    IF has_function_privilege('anon',
        'guardops.secret_seal(text,text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0143 proof5: anon must not execute secret_seal';
    END IF;
    IF has_function_privilege('anon',
        'guardops.connect_start(text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0143 proof5: anon must not execute connect_start';
    END IF;
    IF has_function_privilege('anon',
        'guardops.connect_take(text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0143 proof5: anon must not execute connect_take';
    END IF;
    IF has_function_privilege('anon',
        'guardops.connect_finish(text,text,text,timestamp with time zone)', 'EXECUTE') THEN
      RAISE EXCEPTION '0143 proof5: anon must not execute connect_finish';
    END IF;
    IF has_function_privilege('anon',
        'guardops.signin_who(text,text,text,jsonb)', 'EXECUTE') THEN
      RAISE EXCEPTION '0143 proof5: anon must not execute signin_who';
    END IF;
    IF has_function_privilege('anon',
        'guardops.site_handoff_make(text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0143 proof5: anon must not execute site_handoff_make';
    END IF;
    RAISE NOTICE 'proof5 anon_no_execute pass=true';

    RAISE NOTICE '0143 all proof items passed — fixture rolled back; tables and doors stand';
    RAISE EXCEPTION 'proof/0143/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0143/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0143%';
  ASSERT v_n = 0, 'proof-0143: ' || v_n || ' account rows remain after rollback';
  RAISE NOTICE 'proof/0143: nothing left behind';
END
$proof$;
