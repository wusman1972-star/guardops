-- 0188 rollback: drop the bind door, its index, and member_email.

DROP FUNCTION  IF EXISTS guardops.signin_bind();
DROP INDEX     IF EXISTS guardops.connected_account_account_email_uniq;
ALTER TABLE guardops.connected_account DROP COLUMN IF EXISTS member_email;
