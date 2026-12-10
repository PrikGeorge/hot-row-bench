-- Control for the hot-row ceiling: the same statement on a uniformly random
-- cold wallet (2..100001). No row conflicts, so throughput is bounded by WAL
-- flush with group commit and CPU, not by the row lock.
\set id random(2, 100001)
\set d (random(0, 1) * 2 - 1) * 100
UPDATE wallet SET balance = balance + :d, updated_at = now()
WHERE id = :id AND balance + :d >= 0
RETURNING old.balance, new.balance;
