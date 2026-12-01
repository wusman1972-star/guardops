-- Sign-in is recorded before anyone is known.
-- connected_account.account_id is nullable until gops_signin_who stamps it.

-- 1. Drop the default and NOT NULL on account_id (both are no-ops if already absent).
ALTER TABLE guardops.connected_account ALTER COLUMN account_id DROP DEFAULT;
ALTER TABLE guardops.connected_account ALTER COLUMN account_id DROP NOT NULL;

-- 2. Guard: add the check constraint only if absent.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'guardops.connected_account'::regclass
      AND conname = 'connected_account_active_has_account'
  ) THEN
    ALTER TABLE guardops.connected_account
      ADD CONSTRAINT connected_account_active_has_account
      CHECK ((status <> 'ACTIVE'::text) OR (account_id IS NOT NULL));
  END IF;
END $$;

-- 3. gops_connect_finish (3-arg): inserts with account_id NULL, status PENDING_SIGNIN.
CREATE OR REPLACE FUNCTION public.gops_connect_finish(p_state text, p_outcome text, p_secret_name text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'guardops', 'public', 'pg_temp'
AS $function$
declare v_new bigint;
begin
  update guardops.connect_request
     set finished_at = now(), outcome = p_outcome
   where state = p_state and finished_at is null;

  if p_outcome = 'APPROVED' and p_secret_name is not null then
    insert into guardops.connected_account (account_id, provider, approved_at, token_secret_name, status)
    values (NULL, 'supabase', now(), p_secret_name, 'PENDING_SIGNIN')
    returning id into v_new;

    begin
      perform guardops.signin_retire_others(v_new);
    exception when others then
      raise warning '[ONE SIGN-IN] could not retire the earlier sign-ins behind %: %', v_new, left(sqlerrm, 200);
    end;
  end if;
end $function$;

-- 4. gops_connect_finish (4-arg): same, with expires_at.
CREATE OR REPLACE FUNCTION public.gops_connect_finish(p_state text, p_outcome text, p_secret_name text, p_expires_at timestamp with time zone DEFAULT NULL::timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'guardops', 'public', 'pg_temp'
AS $function$
declare v_new bigint;
begin
  update guardops.connect_request
     set finished_at = now(), outcome = p_outcome
   where state = p_state and finished_at is null;

  if p_outcome = 'APPROVED' and p_secret_name is not null then
    insert into guardops.connected_account
      (account_id, provider, approved_at, token_secret_name, status, expires_at)
    values (NULL, 'supabase', now(), p_secret_name, 'PENDING_SIGNIN',
            coalesce(p_expires_at, now() + interval '1 day'))
    returning id into v_new;

    begin
      perform guardops.signin_retire_others(v_new);
    exception when others then
      raise warning '[ONE SIGN-IN] could not retire the earlier sign-ins behind %: %', v_new, left(sqlerrm, 200);
    end;
  end if;
end
$function$;

-- 5. gops_signin_who: stamps account_id and transitions to ACTIVE.
CREATE OR REPLACE FUNCTION public.gops_signin_who(p_secret_name text, p_external_id text, p_email text, p_orgs jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'guardops', 'public', 'pg_temp'
AS $function$
declare
  v_customer bigint;
  o          record;
  v_slug     text;
  v_new      bigint;
  v_acctname text;
  v_house    bigint;
begin
  -- 1. do we already know one of these organisations?
  select co.customer_id into v_customer
    from guardops.customer_org co
    join jsonb_array_elements(coalesce(p_orgs, '[]'::jsonb)) e
      on co.org_id = e->>'id'
   order by co.id limit 1;

  -- S4 guard: a shared-org match must not file one provider user into a
  -- different provider user's house. Only applies when p_external_id is a
  -- real stable provider user ID. When it is our own 'signin-<token>'
  -- (Supabase OAuth gives no stable user ID, so we generate one) the org
  -- match is the only identity signal we have and the guard must not fire.
  if v_customer is not null
     and btrim(coalesce(p_external_id, '')) not like 'signin-%'
     and not exists (select 1 from guardops.customer
                      where id = v_customer and provider = 'supabase'
                        and external_id = btrim(coalesce(p_external_id, ''))) then
    v_customer := null;
  end if;

  -- 2. no match → new sign-in, mint a house of its own.
  if v_customer is null then
    if coalesce(btrim(p_external_id), '') = '' then
      raise exception 'a customer needs something to be filed under';
    end if;
    select coalesce(nullif(btrim(e->>'name'), ''), nullif(btrim(e->>'id'), ''))
      into v_acctname
      from jsonb_array_elements(coalesce(p_orgs, '[]'::jsonb)) e
     where coalesce(e->>'id', '') <> ''
     limit 1;
    v_customer := guardops.house_from_signin(coalesce(v_acctname, p_external_id), p_external_id, p_email);
  else
    update guardops.customer
       set last_seen = now(),
           email = coalesce(email, nullif(btrim(p_email), ''))
     where id = v_customer;
  end if;

  -- ORDER 122 S3: the house this customer belongs to.
  select account_id into v_house from guardops.customer where id = v_customer;

  -- 3. remember every organisation this approval reaches, homed to this house.
  for o in select e->>'id' as id, e->>'name' as name
             from jsonb_array_elements(coalesce(p_orgs, '[]'::jsonb)) e
             where coalesce(e->>'id', '') <> ''
  loop
    insert into guardops.customer_org (account_id, customer_id, org_id, org_name)
         values (v_house, v_customer, o.id, o.name)
    on conflict (account_id, org_id) do nothing;
  end loop;

  -- Stamp the connected_account with the real account_id and transition to ACTIVE.
  with stamped as (
    update guardops.connected_account
       set customer_id = v_customer, account_id = v_house, status = 'ACTIVE'
     where token_secret_name = p_secret_name
    returning id, status, approved_at)
  select s.id into v_new
    from stamped s
   where s.status = 'ACTIVE'
   order by s.approved_at desc, s.id desc
   limit 1;

  -- ORDER 0140 F5: record the org on the connected_account.
  select e->>'id' into v_slug
    from jsonb_array_elements(coalesce(p_orgs, '[]'::jsonb)) e
   where coalesce(e->>'id', '') <> ''
   limit 1;
  if v_slug is not null and v_new is not null then
    update guardops.connected_account
       set org_slug = v_slug
     where id = v_new and org_slug is null;
  end if;

  -- ORDER 0140 F1: retire older sign-ins now that the customer is known.
  if v_new is not null then
    begin
      perform guardops.signin_retire_others(v_new);
    exception when others then
      raise warning '[ONE SIGN-IN] could not retire the earlier sign-ins behind %: %', v_new, left(sqlerrm, 200);
    end;
  end if;

  return v_customer;
end
$function$;
