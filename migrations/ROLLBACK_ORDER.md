# Rollback Order — Pass Chain (migrations 0192–0195)

Migrations 0192, 0193, 0194 and 0195, together with the connect-supabase edge function, are one unit. They must be rolled back as a unit and in the order written here.

## Step 1 — Revert the edge function first

Before running any rollback SQL, revert connect-supabase to the version that does not read a pass. The function is deployed separately from the database, so nothing enforces this order but what is written here.

## Step 2 — Run the rollback files newest first

Roll back in this order:

1. `0195_a_pass_belongs_to_its_own_connection_rollback.sql`
2. `0194_a_revoked_account_cannot_use_its_pass_rollback.sql`
3. `0193_a_retried_signin_still_gets_its_pass_rollback.sql`
4. `0192_one_consume_hands_back_the_pass_rollback.sql`

Each file is beside its forward migration.

## Do not skip the 0195 step

The 0195 rollback expires every report_pass row whose issuing connection is no longer ACTIVE before the older function is restored. Do not skip that step.

## Why this order matters

The deployed function reads a pass out of the database reply, and a database that no longer returns one makes a sign-in that looks like it worked and goes nowhere.
