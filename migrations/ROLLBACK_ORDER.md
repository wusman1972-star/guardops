# Rollback Order — Pass Chain (migration 0192)

Migration 0192 and the connect-supabase edge function are one unit. They must be rolled back in the order written here.

## Step 1 — Revert the edge function first

Before running any rollback SQL, revert connect-supabase to the version that does not read a pass. The function is deployed separately from the database, so nothing enforces this order but what is written here.

## Step 2 — Run the rollback file

1. `0192_one_consume_hands_back_the_pass_rollback.sql`

## Why this order matters

The deployed function reads a pass out of the database reply, and a database that no longer returns one makes a sign-in that looks like it worked and goes nowhere. Revert the function first so it stops expecting a pass, then roll back 0192.
