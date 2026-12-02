-- guardops.handoff_file: structured handoff door — 11 required boxes, no defaults.
-- Companion trigger aac_no_raw_handoff blocks any HANDOFF-titled insert that
-- does not come through this function.

CREATE OR REPLACE FUNCTION guardops.handoff_file(
    p_actor           text,
    p_running_now     text,
    p_product         text,
    p_whose_turn      text,
    p_where_we_are    text,
    p_tools           text,
    p_refused         text,
    p_previous_window text,
    p_queued_next     text,
    p_his_hand        text,
    p_how_he_talks    text
) RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'guardops', 'pg_temp'
AS $$
DECLARE
    v_text text;
    v_id   bigint;
BEGIN
    IF p_actor IS NULL OR length(btrim(p_actor)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box ACTOR is empty or too short';
    END IF;
    IF p_running_now IS NULL OR length(btrim(p_running_now)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box WHAT IS RUNNING RIGHT NOW is empty or too short';
    END IF;
    IF p_product IS NULL OR length(btrim(p_product)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box THE PRODUCT, END TO END is empty or too short';
    END IF;
    IF p_whose_turn IS NULL OR length(btrim(p_whose_turn)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box WHOSE TURN IT IS is empty or too short';
    END IF;
    IF p_where_we_are IS NULL OR length(btrim(p_where_we_are)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box WHERE WE ARE is empty or too short';
    END IF;
    IF p_tools IS NULL OR length(btrim(p_tools)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box EVERY TOOL THIS WINDOW WAS CONNECTED TO is empty or too short';
    END IF;
    IF p_refused IS NULL OR length(btrim(p_refused)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box WHAT WAS REFUSED AND WHY is empty or too short';
    END IF;
    IF p_previous_window IS NULL OR length(btrim(p_previous_window)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box WHAT THE WINDOW BEFORE DID is empty or too short';
    END IF;
    IF p_queued_next IS NULL OR length(btrim(p_queued_next)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box WHAT IS QUEUED NEXT is empty or too short';
    END IF;
    IF p_his_hand IS NULL OR length(btrim(p_his_hand)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box HIS HAND ONLY is empty or too short';
    END IF;
    IF p_how_he_talks IS NULL OR length(btrim(p_how_he_talks)) < 20 THEN
        RAISE EXCEPTION 'handoff refused: the box HOW HE TALKS is empty or too short';
    END IF;

    v_text :=
        'RUNNING RIGHT NOW - DO NOT TOUCH IT'     || E'\n' || btrim(p_running_now)     || E'\n\n'
     || 'THE PRODUCT, END TO END'                 || E'\n' || btrim(p_product)         || E'\n\n'
     || 'WHOSE TURN IT IS'                        || E'\n' || btrim(p_whose_turn)      || E'\n\n'
     || 'WHERE WE ARE'                            || E'\n' || btrim(p_where_we_are)    || E'\n\n'
     || 'EVERY TOOL THIS WINDOW WAS CONNECTED TO' || E'\n' || btrim(p_tools)           || E'\n\n'
     || 'WHAT WAS REFUSED AND WHY'                || E'\n' || btrim(p_refused)         || E'\n\n'
     || 'WHAT THE WINDOW BEFORE DID'              || E'\n' || btrim(p_previous_window) || E'\n\n'
     || 'WHAT IS QUEUED NEXT'                     || E'\n' || btrim(p_queued_next)     || E'\n\n'
     || 'HIS HAND ONLY'                           || E'\n' || btrim(p_his_hand)        || E'\n\n'
     || 'HOW HE TALKS'                            || E'\n' || btrim(p_how_he_talks)    || E'\n\n'
     || 'The desktop grant needs the full Windows path C:\Users\T480\Desktop and can take three identical calls before it is granted.' || E'\n\n'
     || 'This handoff is written to the next window in the second person and in plain sentences, never as a diary or lettered steps.'  || E'\n\n'
     || 'The fresh window opens with the card and not a speech.';

    PERFORM set_config('guardops.via_handoff_door', '1', true);

    INSERT INTO guardops.board_item (title, detail, turn, priority, created_by, last_actor)
    VALUES (
        'HANDOFF - ' || btrim(p_actor),
        v_text,
        'OPUS',
        1,
        p_actor,
        p_actor
    )
    RETURNING id INTO v_id;

    RETURN v_id;
END;
$$;

CREATE OR REPLACE FUNCTION guardops.trg_no_raw_handoff()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF lower(btrim(NEW.title)) LIKE 'handoff%'
       AND current_setting('guardops.via_handoff_door', true) IS DISTINCT FROM '1'
    THEN
        RAISE EXCEPTION 'handoff refused: use guardops.handoff_file() to file a handoff board — a direct insert is not allowed';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER aac_no_raw_handoff
BEFORE INSERT ON guardops.board_item
FOR EACH ROW EXECUTE FUNCTION guardops.trg_no_raw_handoff();
