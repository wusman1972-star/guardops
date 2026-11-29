-- shape_picture: guards that protect identity, not every write.
-- Board 12370 rewrote the update guard so workflow columns remain freely writable.
-- Identity columns (account_id, id, database_id, taken_at, taken_by, source,
-- kind, watched_schema) are locked once written.
-- Workflow columns (state, object_count, failed_why, judged_at, request_id,
-- dispatched_signin_id) may be updated normally by take_shape, shape_judge,
-- shape_sweep, shape_ask_signed, shape_take_signed and signin_dead.

CREATE OR REPLACE FUNCTION guardops.a_record_cannot_be_changed()
    RETURNS trigger LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION '% rows are append-only; UPDATE and DELETE are not permitted', TG_TABLE_NAME;
END;
$$;

CREATE OR REPLACE FUNCTION guardops.a_record_cannot_be_wiped()
    RETURNS trigger LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION '%: the recorded fact cannot be wiped; TRUNCATE is not permitted', TG_TABLE_NAME;
END;
$$;

CREATE OR REPLACE FUNCTION guardops.shape_picture_identity_guard()
    RETURNS trigger LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.account_id     IS DISTINCT FROM OLD.account_id     THEN RAISE EXCEPTION 'shape_picture: account_id cannot be altered once a picture is taken';     END IF;
    IF NEW.id             IS DISTINCT FROM OLD.id             THEN RAISE EXCEPTION 'shape_picture: id cannot be altered once a picture is taken';             END IF;
    IF NEW.database_id    IS DISTINCT FROM OLD.database_id    THEN RAISE EXCEPTION 'shape_picture: database_id cannot be altered once a picture is taken';    END IF;
    IF NEW.taken_at       IS DISTINCT FROM OLD.taken_at       THEN RAISE EXCEPTION 'shape_picture: taken_at cannot be altered once a picture is taken';       END IF;
    IF NEW.taken_by       IS DISTINCT FROM OLD.taken_by       THEN RAISE EXCEPTION 'shape_picture: taken_by cannot be altered once a picture is taken';       END IF;
    IF NEW.source         IS DISTINCT FROM OLD.source         THEN RAISE EXCEPTION 'shape_picture: source cannot be altered once a picture is taken';         END IF;
    IF NEW.kind           IS DISTINCT FROM OLD.kind           THEN RAISE EXCEPTION 'shape_picture: kind cannot be altered once a picture is taken';           END IF;
    IF NEW.watched_schema IS DISTINCT FROM OLD.watched_schema THEN RAISE EXCEPTION 'shape_picture: watched_schema cannot be altered once a picture is taken'; END IF;
    RETURN NEW;
END;
$$;

-- shape_picture

-- Delete guard: nothing in the product deletes a picture; refuse it.
DROP TRIGGER IF EXISTS shape_picture_cannot_be_deleted ON guardops.shape_picture;
CREATE TRIGGER shape_picture_cannot_be_deleted
    BEFORE DELETE ON guardops.shape_picture
    FOR EACH ROW EXECUTE FUNCTION guardops.a_record_cannot_be_changed();

-- Update guard: only identity columns are locked; workflow columns pass through.
DROP TRIGGER IF EXISTS shape_picture_cannot_be_changed ON guardops.shape_picture;
CREATE TRIGGER shape_picture_cannot_be_changed
    BEFORE UPDATE ON guardops.shape_picture
    FOR EACH ROW EXECUTE FUNCTION guardops.shape_picture_identity_guard();

DROP TRIGGER IF EXISTS shape_picture_cannot_be_wiped ON guardops.shape_picture;
CREATE TRIGGER shape_picture_cannot_be_wiped
    BEFORE TRUNCATE ON guardops.shape_picture
    FOR EACH STATEMENT EXECUTE FUNCTION guardops.a_record_cannot_be_wiped();
