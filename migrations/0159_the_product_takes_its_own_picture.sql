-- 0159: the product takes its own picture. It no longer calls the floor.

create or replace function guardops.read_vault_secret(p_name text)
returns text
language sql
security definer
set search_path to 'guardops', 'pg_temp'
as $fn$
  select decrypted_secret from vault.decrypted_secrets
   where name = p_name
     and (p_name in ('SUPABASE_OAUTH_CLIENT_ID','SUPABASE_OAUTH_CLIENT_SECRET')
          or p_name ~ '^SUPABASE_OAUTH_TOKEN_[0-9]+(_[A-Za-z0-9_-]{1,32})?$');
$fn$;

revoke all on function guardops.read_vault_secret(text) from public;
revoke all on function guardops.read_vault_secret(text) from anon;
revoke all on function guardops.read_vault_secret(text) from authenticated;
grant execute on function guardops.read_vault_secret(text) to service_role;

create or replace function public.gops_secret_read(p_name text)
returns text
language plpgsql
security definer
set search_path to 'guardops', 'public', 'pg_temp'
as $fn$
begin
  return guardops.read_vault_secret(p_name);
end
$fn$;

revoke all on function public.gops_secret_read(text) from public;
revoke all on function public.gops_secret_read(text) from anon;
revoke all on function public.gops_secret_read(text) from authenticated;
grant execute on function public.gops_secret_read(text) to service_role;

create table if not exists guardops.call_ticket (
  id          bigserial primary key,
  token       text not null unique,
  database_id bigint not null,
  secret_name text not null,
  project_ref text not null,
  kind        text not null check (kind in ('look','place')),
  ask         text not null,
  state       text not null default 'NEW' check (state in ('NEW','TAKEN')),
  created_at  timestamptz not null default now()
);
alter table guardops.call_ticket enable row level security;
revoke all on table guardops.call_ticket from public, anon, authenticated;

create or replace function public.gops_ticket_take(p_token text)
returns jsonb
language plpgsql
security definer
set search_path to 'guardops', 'public', 'pg_temp'
as $fn$
declare r record;
begin
  update guardops.call_ticket set state = 'TAKEN'
   where token = p_token and state = 'NEW'
   returning * into r;
  if not found then return null; end if;
  return jsonb_build_object('secret_name', r.secret_name, 'project_ref', r.project_ref, 'kind', r.kind, 'ask', r.ask);
end
$fn$;

revoke all on function public.gops_ticket_take(text) from public, anon, authenticated;
grant execute on function public.gops_ticket_take(text) to service_role;

create or replace function guardops.signed_call(p_database_id bigint, p_kind text, p_sql text)
returns bigint
language plpgsql
security definer
set search_path to 'guardops', 'extensions', 'pg_temp'
as $fn$
declare
  v_db    record;
  v_ca    record;
  v_token text;
  v_req   bigint;
begin
  if p_kind not in ('look','place') then
    raise exception 'kind must be look or place, not %', p_kind;
  end if;

  select * into v_db from guardops.watched_database
   where id = p_database_id and status = 'ACTIVE';
  if not found then raise exception 'no active watched database with id %', p_database_id; end if;
  if v_db.connect_mode <> 'SIGNED' then
    raise exception 'watched database % is not a signed-in connection', p_database_id;
  end if;

  select * into v_ca from guardops.connected_account
   where id = guardops.live_signin(p_database_id);
  if not found then raise exception 'no live sign-in behind watched database %', p_database_id; end if;

  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  insert into guardops.call_ticket (token, database_id, secret_name, project_ref, kind, ask)
  values (v_token, p_database_id, v_ca.token_secret_name, v_db.project_ref, p_kind, p_sql);

  select net.http_post(
    url := 'https://mfysxqhediepzohzhufp.supabase.co/functions/v1/database-call',
    headers := jsonb_build_object('Content-Type','application/json'),
    body := jsonb_build_object('ticket', v_token),
    timeout_milliseconds := 60000
  ) into v_req;

  return v_req;
end
$fn$;
