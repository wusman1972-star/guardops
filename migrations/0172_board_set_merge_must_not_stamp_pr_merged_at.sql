-- 0172: board_set_merge must not touch pr_merged_at (CodeRabbit Major, board 12681)
-- pr_merged_at belongs to the pull-request route; direct merges get merge_commit_at.

-- 1. Add the direct-merge timestamp column
ALTER TABLE guardops.board_item
  ADD COLUMN IF NOT EXISTS merge_commit_at timestamptz;

-- 2. Replace board_set_merge: stamp merge_commit_at, never pr_merged_at
CREATE OR REPLACE FUNCTION guardops.board_set_merge(p_id bigint, p_commit text, p_actor text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'guardops', 'pg_catalog', 'pg_temp'
AS $function$
declare
  v_seat   text := case session_user
                     when 'code_builder' then 'CODE'
                     when 'postgres'     then 'OPUS'
                     when 'firing_seat'  then 'OPUS'
                   end;
  v_status text;
begin
  if p_commit is null or btrim(p_commit) !~ '^[0-9a-f]{7,40}$' then
    raise exception '[BOARD SET MERGE] p_commit must be 7 to 40 hexadecimal characters (got %)', p_commit;
  end if;
  select status into v_status
    from guardops.board_item
   where id = p_id and account_id = guardops.current_account()
   for update;
  if not found then
    raise exception '[BOARD SET MERGE] board %: no such item', p_id;
  end if;
  perform set_config('guardops.via_door', 'board_set_merge', true);
  update guardops.board_item
     set merge_commit    = btrim(p_commit),
         merge_commit_at = now(),
         last_actor      = coalesce(v_seat, last_actor),
         updated_at      = now()
   where id = p_id and account_id = guardops.current_account();
end
$function$;
