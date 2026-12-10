-- Ceiling C_pess_nokey of one hot row for the pessimistic transaction WITHOUT Java
-- What the lock itself costs in Postgres, apart from the app.
-- Same shape as the pessimistic / pessimistic-nokey strategies: lock the row,
-- (check in the client), write, commit - 3 statements + COMMIT per operation,
-- the row lock held across the round trips. Credits / debits 50/50 by 100;
-- the hot wallet starts at 10^12, so the check never refuses.
\set d (random(0, 1) * 2 - 1) * 100
BEGIN;
SELECT balance FROM wallet WHERE id = 1 FOR NO KEY UPDATE;
UPDATE wallet SET balance = balance + :d, updated_at = now() WHERE id = 1;
END;
