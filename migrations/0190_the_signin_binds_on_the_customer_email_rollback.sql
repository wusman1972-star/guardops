-- 0190 rollback: drop the index and function added by 0190.
DROP INDEX    IF EXISTS guardops.customer_account_email_uniq;
DROP FUNCTION IF EXISTS guardops.signin_bind();
