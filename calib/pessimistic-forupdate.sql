-- Ceiling C_pess_forupdate of one hot row: as pessimistic-nokey.sql, but with
-- the stronger FOR UPDATE row lock (the pessimistic-forupdate strategy).
\set d (random(0, 1) * 2 - 1) * 100
BEGIN;
SELECT balance FROM wallet WHERE id = 1 FOR UPDATE;
UPDATE wallet SET balance = balance + :d, updated_at = now() WHERE id = 1;
END;
