-- hole 967 / hole 976 (board 12691): a board that deliberately changes no file
-- stopped the build line at two gates. proof_only boards must pass both gates
-- and reach review and close. This column is the signal the line reads.
ALTER TABLE guardops.board_item
    ADD COLUMN IF NOT EXISTS proof_only boolean NOT NULL DEFAULT false;
