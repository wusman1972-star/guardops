-- Rollback for board 12748 / 0185_the_database_knows_who_is_asking.sql

DROP FUNCTION IF EXISTS guardops.caller_customer();

DROP INDEX IF EXISTS guardops.connected_account_auth_user_id_uidx;

ALTER TABLE guardops.connected_account DROP COLUMN IF EXISTS auth_user_id;
