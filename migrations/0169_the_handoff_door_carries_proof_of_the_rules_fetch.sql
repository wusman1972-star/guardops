-- Hole 968: replace look_names badge with md5 proof that the filing seat fetched board 12654.
-- look_names matched on login (postgres), so any seat's look satisfied the check for all seats.
-- p_rules_proof is proof of fetch, not part of the handoff text.

DROP FUNCTION IF EXISTS guardops.handoff_file(text,text,text,text,text,text,text,text,text,text,text);

CREATE OR REPLACE FUNCTION guardops.handoff_file(
    p_actor          text,
    p_running_now    text,
    p_product        text,
    p_whose_turn     text,
    p_where_we_are   text,
    p_tools          text,
    p_refused        text,
    p_previous_window text,
    p_queued_next    text,
    p_his_hand       text,
    p_how_he_talks   text,
    p_rules_proof    text
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'guardops', 'pg_temp'
AS $$
DECLARE
    v_text         text;
    v_id           bigint;
    v_rules_detail text;
BEGIN
    -- Rules-proof check: caller must supply md5 of board 12654's detail.
    SELECT detail INTO v_rules_detail
    FROM guardops.board_item
    WHERE id = 12654;

    IF v_rules_detail IS NULL THEN
        RAISE EXCEPTION 'handoff refused: the rules board (12654) is gone. The handoff door cannot open without it.';
    END IF;

    IF lower(btrim(p_rules_proof)) <> lower(md5(v_rules_detail)) THEN
        RAISE EXCEPTION 'handoff refused: you have not read the handoff rules. Read board 12654 and pass md5 of its detail as p_rules_proof.';
    END IF;

    IF p_actor IS NULL OR btrim(p_actor) = '' THEN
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
        btrim(p_actor),
        btrim(p_actor)
    )
    RETURNING id INTO v_id;

    RETURN v_id;
END;
$$;
