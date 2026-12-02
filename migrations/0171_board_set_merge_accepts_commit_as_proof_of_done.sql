-- 0171: board_set_merge + merge_commit column + relax NO PR gate (board 12678)
-- The build line never opens a pull request; it merges straight to master.
-- Accept a recorded merge commit as equivalent proof before marking DONE.

-- 1. Add merge_commit column
ALTER TABLE guardops.board_item ADD COLUMN IF NOT EXISTS merge_commit text;

-- 2. Create board_set_merge (style matches board_set_pr)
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
     set merge_commit = btrim(p_commit),
         pr_merged_at = now(),
         last_actor   = coalesce(v_seat, last_actor),
         updated_at   = now()
   where id = p_id and account_id = guardops.current_account();
end
$function$;

-- 3. Rewrite board_update: add v_merge_commit, fetch it in DONE block,
--    relax NO PR check to also pass when merge_commit is set,
--    update both refusal texts to name both routes.
--    The second check (pr_number set but no pr_merged_at) is untouched.
CREATE OR REPLACE FUNCTION guardops.board_update(p_id bigint, p_actor text, p_status text DEFAULT NULL::text, p_turn text DEFAULT NULL::text, p_priority integer DEFAULT NULL::integer)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'guardops', 'pg_temp'
AS $function$
declare
  v_seat           text := case session_user when 'code_builder' then 'CODE' when 'postgres' then 'OPUS' when 'firing_seat' then 'OPUS' end;
  v_turn           text;
  v_status         text;
  v_finished_by    text;
  v_pr_number      integer;
  v_pr_merged      timestamptz;
  v_merge_commit   text;
  v_close_declared boolean := false;
  v_rows           integer;
begin
  if p_status is null and p_turn is null and p_priority is null then raise exception 'board_update: nothing to update'; end if;
  if p_status is null and p_turn is not null and upper(p_turn) <> 'CODE' then
    select bi.turn into v_turn from guardops.board_item bi where bi.id = p_id and bi.account_id = guardops.current_account();
    if upper(coalesce(v_turn, '')) = 'CODE' then
      perform guardops.note_refusal_oob(guardops.current_account(), 'guardops.board_update', session_user, upper(coalesce(p_actor, '')), 'board ' || p_id || ': turn change away from CODE attempted — this is the workaround hole 426 closes (board 3565)', 'call board_declare_done(' || p_id || ') to declare the work done; the closing seat then marks FINISHED');
      raise exception '[HOLE 426] board_update refused: turn may not be changed away from CODE via board_update — call board_declare_done(%) to declare the work done; the closing seat then marks FINISHED. Turning away from CODE directly is the workaround hole 426 closes (board 3565).', p_id;
    end if;
  end if;
  if upper(coalesce(p_status, '')) = 'FINISHED' then
    select bi.turn, bi.status, bi.finished_by, bi.close_declared into v_turn, v_status, v_finished_by, v_close_declared from guardops.board_item bi where bi.id = p_id and bi.account_id = guardops.current_account() for update;
    if not found then raise exception 'board %: no such item', p_id; end if;
    if v_status in ('DONE', 'KILLED') then raise exception '[FINISHED] board_update refused: board % has status=% — only OPEN, IN_PROGRESS, BLOCKED or FINISHED boards may be marked FINISHED (board 3326).', p_id, v_status; end if;
    if v_status = 'FINISHED' and v_finished_by is distinct from v_seat then raise exception '[FINISHED] board_update refused: board % is already FINISHED by % (board 3326).', p_id, v_finished_by; end if;
    if v_seat is null or (upper(coalesce(v_turn, '')) <> v_seat and not (upper(coalesce(v_turn, '')) = 'CODE' and v_seat = 'OPUS' and v_close_declared)) then
      raise exception '[FINISHED] board_update refused: board % has turn=%, caller seat=% — only the seat holding the turn may mark it FINISHED, or call board_declare_done(%) first if the work is CODE''s and you are closing as OPUS (board 3565).', p_id, v_turn, v_seat, p_id;
    end if;
    if p_turn is not null and upper(p_turn) <> upper(coalesce(v_turn, '')) then raise exception '[FINISHED] board_update refused on board %: marking FINISHED must not change the turn (board 3326). Omit p_turn or repeat the current turn.', p_id; end if;
  end if;
  if upper(coalesce(p_status, '')) = 'DONE' then
    select bi.status, bi.turn, bi.finished_by, bi.pr_number, bi.pr_merged_at, bi.merge_commit
      into v_status, v_turn, v_finished_by, v_pr_number, v_pr_merged, v_merge_commit
      from guardops.board_item bi where bi.id = p_id and bi.account_id = guardops.current_account() for update;
    if not found then raise exception 'board %: no such item', p_id; end if;
    if v_status <> 'FINISHED' then raise exception '[SELF CLOSE] board_update refused: board % has status=% — the working seat must mark it FINISHED before another seat closes it DONE (board 3326). Call board_update(%, NULL, ''FINISHED'') first.', p_id, v_status, p_id; end if;
    if v_seat is null or upper(coalesce(v_finished_by, '')) = v_seat then raise exception '[SELF CLOSE] board_update refused: board % finished_by=%, caller seat=% — the seat that marked FINISHED may not close it DONE; a different seat must read the FINISHED mark and close it (board 3326).', p_id, v_finished_by, v_seat; end if;
    if upper(coalesce(v_finished_by, '')) = 'CODE' and v_pr_number is null and v_merge_commit is null then
      perform guardops.note_refusal_oob(guardops.current_account(), 'guardops.board_update', session_user, upper(coalesce(p_actor, '')), 'board ' || p_id || ': CODE-finished board has no PR or merge commit — call board_set_pr or board_set_merge first (board 3102)', 'call board_set_pr(' || p_id || ', <pr_number>, ''CODE'') to link the pull request, or board_set_merge(' || p_id || ', <commit>, ''CODE'') to record the merge commit, then retry');
      raise exception '[NO PR] board_update refused on board %: code work finished by CODE must link a pull request via board_set_pr or a merge commit via board_set_merge before it is marked DONE. (board 3102)', p_id;
    end if;
    if v_pr_number is not null and v_pr_merged is null then
      perform guardops.note_refusal_oob(guardops.current_account(), 'guardops.board_update', session_user, upper(coalesce(p_actor, '')), 'board ' || p_id || ': PR ' || v_pr_number || ' is not merged — a board cannot be marked DONE while its pull request is unmerged (board 3102)', 'call board_pr_merged(' || p_id || ') once PR ' || v_pr_number || ' lands in master, then retry');
      raise exception '[DONE MEANS MERGED] board_update refused on board %: PR % is not merged — it must land in master before this board can be marked DONE. Call board_pr_merged(%) once PR % lands. (board 3102)', p_id, v_pr_number, p_id, v_pr_number;
    end if;
    perform guardops.check_verify_before_done(p_id, guardops.current_account());
  end if;
  declare
    v_cap_turn   text; v_cap_status text; v_cap_parent bigint;
    v_open_cap   integer; v_oldest_cap bigint; v_oldest_ttl text;
  begin
    if (p_turn is not null and upper(p_turn) = 'CODE') or (p_status is not null and upper(p_status) not in ('DONE','FINISHED','KILLED')) then
      select bi.turn, bi.status, bi.parent_board_id into v_cap_turn, v_cap_status, v_cap_parent from guardops.board_item bi where bi.id = p_id and bi.account_id = guardops.current_account();
      if v_cap_parent is null and coalesce(upper(p_turn), v_cap_turn) = 'CODE' and coalesce(upper(p_status), v_cap_status) not in ('DONE','FINISHED','KILLED') and not (upper(coalesce(v_cap_turn,'')) = 'CODE' and v_cap_status not in ('DONE','FINISHED','KILLED')) then
        perform pg_advisory_xact_lock(hashtext('guardops.dupgate'));
        select count(*), min(id) into v_open_cap, v_oldest_cap from guardops.board_item where turn = 'CODE' and status not in ('DONE','FINISHED','KILLED') and parent_board_id is null and account_id = guardops.current_account();
        if v_open_cap >= 50 then
          select title into v_oldest_ttl from guardops.board_item where id = v_oldest_cap;
          perform guardops.note_refusal_oob(guardops.current_account(), 'guardops.board_update', session_user, upper(btrim(coalesce(p_actor,''))), 'OPEN_WORK_CAP: ' || v_open_cap || ' CODE boards open (ceiling 50); oldest board ' || v_oldest_cap || ' (' || v_oldest_ttl || ')', 'close board ' || v_oldest_cap || ' first');
          raise exception '[OPEN_WORK_CAP] board_update refused: % CODE boards are open (ceiling 50). Oldest open CODE board: % (%). Close it first (law OPEN_WORK_CAP, board 3705).', v_open_cap, v_oldest_cap, v_oldest_ttl;
        end if;
      end if;
    end if;
  end;
  perform set_config('guardops.via_door', 'board_update', true);
  update guardops.board_item set
    status       = coalesce(upper(p_status), status),
    finished_by  = case
                     when upper(coalesce(p_status, '')) = 'FINISHED' then
                       case when upper(coalesce(v_turn, '')) = 'CODE' and v_seat = 'OPUS' and v_close_declared then 'CODE' else v_seat end
                     else finished_by
                   end,
    turn         = coalesce(upper(p_turn), turn),
    priority     = coalesce(p_priority, priority),
    last_actor   = coalesce(v_seat, session_user),
    updated_at   = now()
  where id = p_id and account_id = guardops.current_account();
  get diagnostics v_rows = row_count;
  if v_rows = 0 then
    raise exception 'board_update: 0 rows changed — board %, status ''%'', login %, seat %. Either the board does not exist under this account, or a trigger cancelled the write silently.', p_id, p_status, session_user, v_seat;
  end if;
end
$function$;
