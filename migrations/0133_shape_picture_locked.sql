-- shape_picture: append-only guards, same pattern as shape_object (migration 0103).
-- Board 12363 added these triggers directly to the product database; this file
-- puts them in the repository so a fresh install creates them too.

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

-- shape_picture

DROP TRIGGER IF EXISTS shape_picture_cannot_be_changed ON guardops.shape_picture;
CREATE TRIGGER shape_picture_cannot_be_changed
    BEFORE DELETE OR UPDATE ON guardops.shape_picture
    FOR EACH ROW EXECUTE FUNCTION guardops.a_record_cannot_be_changed();

DROP TRIGGER IF EXISTS shape_picture_cannot_be_wiped ON guardops.shape_picture;
CREATE TRIGGER shape_picture_cannot_be_wiped
    BEFORE TRUNCATE ON guardops.shape_picture
    FOR EACH STATEMENT EXECUTE FUNCTION guardops.a_record_cannot_be_wiped();
