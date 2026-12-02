CREATE OR REPLACE FUNCTION guardops.shape_in_words(p_picture_id bigint)
 RETURNS text
 LANGUAGE plpgsql
 SET search_path TO 'guardops', 'pg_temp'
AS $function$
declare
  v_label text; v_db bigint; v_taken timestamptz;
  v_prev bigint;
  v_tables int; v_views int; v_schemas int; v_cols bigint; v_bytes bigint; v_empty int;
  v_big text; v_added text; v_gone text; v_changed text;
  v_out text;
begin
  select w.label, p.database_id, p.taken_at into v_label, v_db, v_taken
    from guardops.shape_picture p join guardops.watched_database w on w.id = p.database_id
   where p.id = p_picture_id;
  if v_label is null then
    return 'There is no picture with that number.';
  end if;

  select count(*) filter (where object_kind='table'),
         count(*) filter (where object_kind='view'),
         count(distinct schema_name),
         sum(jsonb_array_length(column_shape)) filter (where jsonb_typeof(column_shape) = 'array'),
         sum(bytes),
         count(*) filter (where object_kind='table' and coalesce(row_estimate,0) <= 0)
    into v_tables, v_views, v_schemas, v_cols, v_bytes, v_empty
    from guardops.shape_object where picture_id = p_picture_id;

  select string_agg(line, E'\n') into v_big from (
    select '   - ' || schema_name || '.' || object_name || ' - about ' ||
           to_char(greatest(coalesce(row_estimate,0),0),'FM999,999,999') || ' rows, ' ||
           pg_size_pretty(coalesce(bytes,0)) as line
      from guardops.shape_object
     where picture_id = p_picture_id and object_kind = 'table'
     order by coalesce(bytes,0) desc limit 5) t;

  select max(id) into v_prev from guardops.shape_picture
   where database_id = v_db and id < p_picture_id;

  if v_prev is not null then
    select string_agg(line, E'\n' order by object_kind)
    into v_added
    from (
      select k.object_kind,
        '   - ' ||
        case k.object_kind
          when 'table'      then 'tables'
          when 'view'       then 'views'
          when 'constraint' then 'constraints'
          when 'index'      then 'indexes'
          when 'column'     then 'columns'
          when 'function'   then 'functions'
          when 'sequence'   then 'sequences'
          else k.object_kind
        end || ' added: ' ||
        string_agg(k.schema_name||'.'||k.object_name, ', ' order by k.schema_name, k.object_name) as line
      from (
        select object_kind, schema_name, object_name,
               row_number() over (partition by object_kind order by schema_name, object_name) as rn
        from (
          select object_kind, schema_name, object_name
            from guardops.shape_object where picture_id = p_picture_id
          except
          select object_kind, schema_name, object_name
            from guardops.shape_object where picture_id = v_prev
        ) diff
      ) k
      where k.rn <= 10
      group by k.object_kind
    ) kinds;

    select string_agg(line, E'\n' order by object_kind)
    into v_gone
    from (
      select k.object_kind,
        '   - ' ||
        case k.object_kind
          when 'table'      then 'tables'
          when 'view'       then 'views'
          when 'constraint' then 'constraints'
          when 'index'      then 'indexes'
          when 'column'     then 'columns'
          when 'function'   then 'functions'
          when 'sequence'   then 'sequences'
          else k.object_kind
        end || ' gone: ' ||
        string_agg(k.schema_name||'.'||k.object_name, ', ' order by k.schema_name, k.object_name) as line
      from (
        select object_kind, schema_name, object_name,
               row_number() over (partition by object_kind order by schema_name, object_name) as rn
        from (
          select object_kind, schema_name, object_name
            from guardops.shape_object where picture_id = v_prev
          except
          select object_kind, schema_name, object_name
            from guardops.shape_object where picture_id = p_picture_id
        ) diff
      ) k
      where k.rn <= 10
      group by k.object_kind
    ) kinds;

    select string_agg(line, E'\n' order by object_kind)
    into v_changed
    from (
      select k.object_kind,
        '   - ' ||
        case k.object_kind
          when 'table'      then 'tables'
          when 'view'       then 'views'
          when 'constraint' then 'constraints'
          when 'index'      then 'indexes'
          when 'column'     then 'columns'
          when 'function'   then 'functions'
          when 'sequence'   then 'sequences'
          else k.object_kind
        end || ' changed: ' ||
        string_agg(k.schema_name||'.'||k.object_name, ', ' order by k.schema_name, k.object_name) as line
      from (
        select n.object_kind, n.schema_name, n.object_name,
               row_number() over (partition by n.object_kind order by n.schema_name, n.object_name) as rn
        from guardops.shape_object n
          join guardops.shape_object b on b.picture_id = v_prev
           and b.object_kind  = n.object_kind
           and b.schema_name  = n.schema_name
           and b.object_name  = n.object_name
         where n.picture_id = p_picture_id
           and n.column_shape is distinct from b.column_shape
      ) k
      where k.rn <= 10
      group by k.object_kind
    ) kinds;
  end if;

  v_out := 'Picture ' || p_picture_id || ' of ' || v_label || ', taken ' ||
           to_char(v_taken at time zone 'Asia/Karachi', 'FMDay FMDD FMMonth, FMHH12:MI AM') || E'.\n\n' ||
           'It holds ' || v_tables || ' tables and ' || v_views || ' views across ' || v_schemas ||
           ' areas, with ' || to_char(v_cols,'FM999,999') || ' columns in all, taking up ' ||
           pg_size_pretty(coalesce(v_bytes,0)) || E'.\n' ||
           v_empty || ' of those tables look empty.' || E'\n\n' ||
           'The biggest tables:' || E'\n' || coalesce(v_big,'   - none') || E'\n';

  if v_prev is null then
    v_out := v_out || E'\nThis is the first picture of this database, so there is nothing to compare it against yet.';
  else
    v_out := v_out || E'\nSince picture ' || v_prev || ':' || E'\n' ||
      coalesce(v_added,   '   - nothing added')   || E'\n' ||
      coalesce(v_gone,    '   - nothing gone')    || E'\n' ||
      coalesce(v_changed, '   - nothing changed');
  end if;

  return v_out;
end
$function$
;
