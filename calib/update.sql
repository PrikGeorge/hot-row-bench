-- Ceiling C of one hot row without Java: exactly the statement of the "atomic"
-- strategy, one statement = one transaction (pgbench -n,
-- autocommit), synchronous_commit = on. Credits and debits 50/50 by 100
-- (the k6 AMOUNT default); the hot wallet starts at 10^12, so the check never
-- refuses and every transaction writes a new row version.
\set d (random(0, 1) * 2 - 1) * 100
UPDATE wallet SET balance = balance + :d, updated_at = now()
WHERE id = 1 AND balance + :d >= 0
RETURNING old.balance, new.balance;
