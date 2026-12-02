CREATE OR REPLACE FUNCTION guardops.shape_ask_signed_result(p_database_id bigint, p_kind text DEFAULT 'WATCH'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'guardops', 'public', 'pg_temp'
AS $function$
DECLARE v_req bigint; v_picture bigint; v_signin bigint; v_kind text; v_account_id bigint; v_state text;
BEGIN
  v_kind := upper(COALESCE(nullif(btrim(p_kind), ''), 'WATCH'));
  SELECT account_id INTO v_account_id FROM guardops.watched_database WHERE id = p_database_id;
  SELECT id, state INTO v_picture, v_state FROM guardops.shape_picture WHERE database_id = p_database_id AND source = 'SIGNED' AND state IN ('PENDING', 'FAILED') AND kind = v_kind ORDER BY id DESC LIMIT 1;
  IF v_picture IS NOT NULL AND v_state = 'PENDING' THEN RETURN jsonb_build_object('picture_id', v_picture, 'dispatched', true); END IF;
  IF v_picture IS NULL THEN INSERT INTO guardops.shape_picture(account_id, database_id, source, state, kind) VALUES (v_account_id, p_database_id, 'SIGNED', 'PENDING', v_kind) RETURNING id INTO v_picture;
  ELSE UPDATE guardops.shape_picture SET state = 'PENDING', failed_why = NULL WHERE id = v_picture; END IF;
  v_signin := guardops.live_signin(p_database_id);
  IF v_signin IS NULL THEN UPDATE guardops.shape_picture SET state = 'FAILED', failed_why = 'nobody is signed in for this database right now, so GuardOps could not look. Signing in again puts it back exactly as it was.' WHERE id = v_picture; RETURN jsonb_build_object('picture_id', v_picture, 'dispatched', false); END IF;
  v_req := guardops.signed_call(p_database_id, 'look', $q$
    select n.nspname::text as schema_name,
           c.relname::text as object_name,
           (case c.relkind
              when 'r' then 'table' when 'p' then 'table'
              when 'v' then 'view'  when 'm' then 'view' end)::text as object_kind,
           coalesce((select jsonb_agg(jsonb_build_object(
                               'name', a.attname,
                               'type', pg_catalog.format_type(a.atttypid, a.atttypmod),
                               'notnull', a.attnotnull,
                               'default', pg_catalog.pg_get_expr(ad.adbin, ad.adrelid))
                             order by a.attnum)
                       from pg_catalog.pg_attribute a
                       left join pg_catalog.pg_attrdef ad on ad.adrelid = a.attrelid and ad.adnum = a.attnum
                      where a.attrelid = c.oid
                        and a.attnum > 0
                        and not a.attisdropped), '[]'::jsonb) as column_shape,
           c.reltuples::bigint as row_estimate,
           pg_catalog.pg_total_relation_size(c.oid) as bytes
      from pg_catalog.pg_class c
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
     where c.relkind in ('r','p','v','m')
       and n.nspname not in ('pg_catalog','information_schema','pg_toast','cron','net',
                             'extensions','vault','pgsodium','auth','storage','realtime',
                             'graphql','graphql_public','supabase_migrations',
                             'guardops','guardops_watch')
    union all
    select n.nspname::text as schema_name,
           (c.relname || '.' || t.tgname)::text as object_name,
           'trigger'::text as object_kind,
           jsonb_build_object(
             'on_table', c.relname,
             'trigger',  t.tgname,
             'ours',     exists(select 1 from pg_catalog.pg_proc pr
                                   join pg_catalog.pg_namespace pn on pn.oid = pr.pronamespace
                                  where pr.oid = t.tgfoid and pn.nspname = 'guardops_watch')
           ) as column_shape,
           0::bigint as row_estimate,
           0::bigint as bytes
      from pg_catalog.pg_trigger t
      join pg_catalog.pg_class c on c.oid = t.tgrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
     where not t.tgisinternal
       and n.nspname not in ('pg_catalog','information_schema','pg_toast','cron','net',
                             'extensions','vault','pgsodium','auth','storage','realtime',
                             'graphql','graphql_public','supabase_migrations',
                             'guardops','guardops_watch')
    union all
    select n.nspname::text as schema_name,
           (c.relname || '.' || con.conname)::text as object_name,
           'constraint'::text as object_kind,
           jsonb_build_object(
             'on_table', c.relname,
             'name', con.conname,
             'kind', con.contype::text,
             'definition', pg_catalog.pg_get_constraintdef(con.oid)
           ) as column_shape,
           0::bigint as row_estimate,
           0::bigint as bytes
      from pg_catalog.pg_constraint con
      join pg_catalog.pg_class c on c.oid = con.conrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
     where n.nspname not in ('pg_catalog','information_schema','pg_toast','cron','net',
                             'extensions','vault','pgsodium','auth','storage','realtime',
                             'graphql','graphql_public','supabase_migrations',
                             'guardops','guardops_watch')
    union all
    select n.nspname::text as schema_name,
           (c.relname || '.' || ic.relname)::text as object_name,
           'index'::text as object_kind,
           jsonb_build_object(
             'on_table', c.relname,
             'name', ic.relname,
             'unique', ix.indisunique,
             'primary', ix.indisprimary,
             'definition', pg_catalog.pg_get_indexdef(ix.indexrelid)
           ) as column_shape,
           0::bigint as row_estimate,
           0::bigint as bytes
      from pg_catalog.pg_index ix
      join pg_catalog.pg_class c on c.oid = ix.indrelid
      join pg_catalog.pg_class ic on ic.oid = ix.indexrelid
      join pg_catalog.pg_namespace n on n.oid = c.relnamespace
     where n.nspname not in ('pg_catalog','information_schema','pg_toast','cron','net',
                             'extensions','vault','pgsodium','auth','storage','realtime',
                             'graphql','graphql_public','supabase_migrations',
                             'guardops','guardops_watch')
  $q$);
  UPDATE guardops.shape_picture SET request_id = v_req, dispatched_signin_id = v_signin WHERE id = v_picture;
  RETURN jsonb_build_object('picture_id', v_picture, 'dispatched', true);
END;
$function$
