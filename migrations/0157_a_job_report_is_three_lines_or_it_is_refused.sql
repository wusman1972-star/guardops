-- A job report is three single lines or the floor refuses it.
-- Extends guardops.founder_report with three structured columns for JOB-kind rows.

-- 1. Add the three box columns (nullable - existing CLOSE/DAILY rows stay valid).
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'guardops'
      AND table_name   = 'founder_report'
      AND column_name  = 'happened'
  ) THEN
    ALTER TABLE guardops.founder_report ADD COLUMN happened  text;
    ALTER TABLE guardops.founder_report ADD COLUMN next_step text;
    ALTER TABLE guardops.founder_report ADD COLUMN needs_him text;
  END IF;
END $$;

-- 2. Replace kind check to allow JOB (drop then re-add guarded).
ALTER TABLE guardops.founder_report
  DROP CONSTRAINT IF EXISTS founder_report_kind_check;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'guardops.founder_report'::regclass
      AND conname  = 'founder_report_kind_check'
  ) THEN
    ALTER TABLE guardops.founder_report
      ADD CONSTRAINT founder_report_kind_check
      CHECK (kind IN ('CLOSE', 'DAILY', 'JOB')) NOT VALID;

    ALTER TABLE guardops.founder_report
      VALIDATE CONSTRAINT founder_report_kind_check;
  END IF;
END $$;

-- 3. Add box-shape constraint (guarded).
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'guardops.founder_report'::regclass
      AND conname  = 'founder_report_boxes_shape'
  ) THEN
    ALTER TABLE guardops.founder_report
      ADD CONSTRAINT founder_report_boxes_shape CHECK (
        (kind <> 'JOB' AND happened IS NULL AND next_step IS NULL AND needs_him IS NULL)
        OR
        (kind = 'JOB'
          AND happened  IS NOT NULL
          AND btrim(happened)  <> ''
          AND strpos(happened,  chr(10)) = 0
          AND strpos(happened,  chr(13)) = 0
          AND next_step IS NOT NULL
          AND btrim(next_step) <> ''
          AND strpos(next_step, chr(10)) = 0
          AND strpos(next_step, chr(13)) = 0
          AND needs_him IS NOT NULL
          AND btrim(needs_him) <> ''
          AND strpos(needs_him, chr(10)) = 0
          AND strpos(needs_him, chr(13)) = 0
        )
      ) NOT VALID;

    ALTER TABLE guardops.founder_report
      VALIDATE CONSTRAINT founder_report_boxes_shape;
  END IF;
END $$;

-- 4. Door: job_report_boxes - inserts a JOB row; constraint refuses any malformed box.
CREATE OR REPLACE FUNCTION guardops.job_report_boxes(
  p_order_id   bigint,
  p_happened   text,
  p_next       text,
  p_needs      text,
  p_printed_by text
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_id bigint;
BEGIN
  INSERT INTO guardops.founder_report
    (account_id, kind, order_id, happened, next_step, needs_him,
     body, printed_by_reader, reader_digest)
  VALUES
    (1, 'JOB', p_order_id, p_happened, p_next, p_needs,
     p_happened || E'\n' || p_next || E'\n' || p_needs,
     p_printed_by,
     '')
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.job_report_boxes(bigint, text, text, text, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.job_report_boxes(bigint, text, text, text, text) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.job_report_boxes(bigint, text, text, text, text) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.job_report_boxes(bigint, text, text, text, text) TO service_role;
