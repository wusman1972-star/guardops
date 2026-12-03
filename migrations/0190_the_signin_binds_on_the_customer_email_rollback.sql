-- 0190 rollback: remove what this migration added to customer.
-- If 0185 was applied before 0190, re-run 0185 after this to restore
-- connected_account.auth_user_id and the original caller_customer.
DROP INDEX    IF EXISTS guardops.customer_auth_user_id_uidx;
ALTER TABLE   guardops.customer DROP COLUMN IF EXISTS auth_user_id;
DROP FUNCTION IF EXISTS guardops.signin_bind();
DROP FUNCTION IF EXISTS guardops.caller_customer();
