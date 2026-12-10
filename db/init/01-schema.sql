-- Hot-row bench: schema shared by all strategies.
-- Executed once by the postgres image entrypoint on an empty data directory.

CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pageinspect;
CREATE EXTENSION IF NOT EXISTS pgstattuple;

-- ---------------------------------------------------------------------------
-- wallet: pessimistic, pessimistic-nokey, optimistic, atomic, ledger-running
-- fillfactor 50 leaves room on every page for HOT updates (no index on
-- balance/updated_at, so every UPDATE of a live row can stay HOT).
-- CHECK is the second line of defence: no strategy may drive a balance < 0.
-- ---------------------------------------------------------------------------
CREATE TABLE wallet (
    id         bigint      PRIMARY KEY,
    balance    bigint      NOT NULL CONSTRAINT wallet_balance_non_negative CHECK (balance >= 0),
    version    bigint      NOT NULL DEFAULT 0,
    updated_at timestamptz NOT NULL DEFAULT now()
) WITH (fillfactor = 50);

-- ---------------------------------------------------------------------------
-- ledger: append-only journal (strategies ledger, ledger-running).
-- No FK to wallet on purpose: an FK makes every INSERT take FOR KEY SHARE on
-- the hot wallet row and turns the journal back into a hot-row (MultiXact)
-- problem. xid8 records the inserting transaction; the rollup boundary is a
-- transaction horizon, never max(id).
-- ---------------------------------------------------------------------------
CREATE TABLE ledger (
    id         bigint      GENERATED ALWAYS AS IDENTITY,
    wallet_id  bigint      NOT NULL,
    amount     bigint      NOT NULL,
    xid        xid8        NOT NULL DEFAULT pg_current_xact_id(),
    created_at timestamptz NOT NULL DEFAULT now()
) PARTITION BY RANGE (created_at);

CREATE TABLE ledger_default PARTITION OF ledger DEFAULT;

-- Tail sum per wallet: index-only scan over (wallet_id, xid >= boundary).
CREATE INDEX ledger_wallet_xid_idx ON ledger (wallet_id, xid) INCLUDE (amount);
-- Rollup scans a global xid window.
CREATE INDEX ledger_xid_idx ON ledger (xid);

-- Append-only snapshots: rollup INSERTs a new row, never UPDATEs.
-- balance(wallet) = latest snapshot.balance + SUM(ledger.amount WHERE xid >= snapshot.upto_xid)
CREATE TABLE wallet_snapshot (
    wallet_id  bigint      NOT NULL,
    upto_xid   xid8        NOT NULL,
    balance    bigint      NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (wallet_id, upto_xid)
);

-- Single-row state of the rollup worker (updated once per rollup, ~1/s).
CREATE TABLE ledger_rollup_state (
    id             int         PRIMARY KEY CHECK (id = 1),
    last_x         xid8        NOT NULL,
    rolled_at      timestamptz,
    rolled_wallets int
);

-- ---------------------------------------------------------------------------
-- Helper schema: partitions, reset, balance, probes for the observers.
-- ---------------------------------------------------------------------------
CREATE SCHEMA bench;

-- Daily partitions for [today, today + p_days] (default: today and tomorrow, so a run that
-- crosses midnight still lands in a daily partition; anything else goes to ledger_default).
CREATE OR REPLACE FUNCTION bench.ensure_ledger_partitions(p_days int DEFAULT 1)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    d date;
    part text;
BEGIN
    FOR d IN SELECT generate_series(current_date, current_date + p_days, interval '1 day')::date LOOP
        part := format('ledger_%s', to_char(d, 'YYYYMMDD'));
        -- Schema-qualified: the role is called "bench" and so is the helper schema, so an
        -- unqualified CREATE would land in schema bench via search_path "$user", public.
        IF to_regclass('public.' || quote_ident(part)) IS NULL THEN
            EXECUTE format('CREATE TABLE public.%I PARTITION OF public.ledger FOR VALUES FROM (%L) TO (%L)',
                           part, d, d + 1);
        END IF;
    END LOOP;
END $$;

SELECT bench.ensure_ledger_partitions();

-- Full data reset. Wallet 1 is the hot wallet, 2..(p_cold+1) are cold.
-- Call with no open transactions from the apps (they may stay connected).
-- Retention: daily partitions outside [today, today + 1] are dropped, so a run made
-- days after the first one does not pay for extra partitions in every tail lookup (the tail
-- queries have no created_at predicate, i.e. no partition pruning).
CREATE OR REPLACE FUNCTION bench.reset(p_hot_initial bigint, p_cold_initial bigint, p_cold int DEFAULT 100000)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    x xid8;
    r record;
BEGIN
    FOR r IN SELECT c.relname
             FROM pg_inherits i
             JOIN pg_class c ON c.oid = i.inhrelid
             JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE i.inhparent = 'public.ledger'::regclass
               AND n.nspname = 'public'
               AND c.relname ~ '^ledger_[0-9]{8}$'
    LOOP
        IF to_date(substr(r.relname, 8), 'YYYYMMDD') NOT BETWEEN current_date AND current_date + 1 THEN
            EXECUTE format('DROP TABLE public.%I', r.relname);
        END IF;
    END LOOP;
    -- TRUNCATE before creating partitions: a new partition cannot be attached while
    -- ledger_default still holds rows of its range.
    TRUNCATE public.wallet, public.ledger, public.wallet_snapshot, public.ledger_rollup_state;
    PERFORM bench.ensure_ledger_partitions();

    INSERT INTO public.wallet (id, balance)
    SELECT g, CASE WHEN g = 1 THEN p_hot_initial ELSE p_cold_initial END
    FROM generate_series(1, p_cold + 1) AS g;

    -- Everything below the current horizon is finished; the ledger is empty,
    -- so the initial snapshot boundary can be the current snapshot xmin.
    x := pg_snapshot_xmin(pg_current_snapshot());

    INSERT INTO public.wallet_snapshot (wallet_id, upto_xid, balance)
    SELECT id, x, balance FROM public.wallet;

    INSERT INTO public.ledger_rollup_state (id, last_x, rolled_at, rolled_wallets)
    VALUES (1, x, now(), 0);
END $$;

-- Balance of a wallet under the ledger model (oracle + observers).
CREATE OR REPLACE FUNCTION bench.ledger_balance(p_id bigint)
RETURNS bigint LANGUAGE sql STABLE AS $$
    WITH s AS (
        SELECT upto_xid, balance
        FROM public.wallet_snapshot
        WHERE wallet_id = p_id
        ORDER BY upto_xid DESC
        LIMIT 1
    )
    SELECT s.balance + COALESCE((SELECT sum(l.amount)
                                 FROM public.ledger l
                                 WHERE l.wallet_id = p_id AND l.xid >= s.upto_xid), 0)::bigint
    FROM s
$$;

-- Ledger debit in ONE round trip, called as an autocommit
-- "SELECT bench.ledger_debit(:id, :d)": the advisory lock is held only for the server-side
-- execution plus the commit, like the row lock of the atomic UPDATE.
-- Returns the new balance, or NULL when funds are insufficient (or the wallet has no
-- snapshot, impossible after bench.reset); then nothing is written, the transaction gets no
-- xid and its commit needs no WAL flush.
--
-- Why two statements and not one: under READ COMMITTED a statement's snapshot is taken when
-- the statement starts, i.e. BEFORE it waits for the lock. A single
-- "SELECT pg_advisory_xact_lock(...), <balance check>" would check the balance with a
-- snapshot that does not see the debit committed by the previous lock holder while we were
-- waiting: a double spend. In a VOLATILE plpgsql function every statement gets a new
-- snapshot, so the check below (taken after PERFORM returned, i.e. after the previous holder
-- committed and released the lock - locks are released after the ProcArray update) sees it.
-- Concurrent uncommitted credits are not counted: the check is conservative and safe.
-- The lock wait is bounded by the session lock_timeout, the whole call by statement_timeout.
CREATE OR REPLACE FUNCTION bench.ledger_debit(p_id bigint, p_d bigint)
RETURNS bigint LANGUAGE plpgsql VOLATILE AS $$
DECLARE
    v bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(p_id);
    WITH s AS (SELECT upto_xid, balance FROM public.wallet_snapshot
               WHERE wallet_id = p_id ORDER BY upto_xid DESC LIMIT 1),
    b AS (SELECT (s.balance + COALESCE((SELECT sum(l.amount) FROM public.ledger l
                                         WHERE l.wallet_id = p_id AND l.xid >= s.upto_xid), 0))::bigint AS bal
          FROM s)
    INSERT INTO public.ledger (wallet_id, amount)
    SELECT p_id, p_d FROM b WHERE b.bal + p_d >= 0
    RETURNING (SELECT bal FROM b) + amount INTO v;
    RETURN v;
END $$;

-- Cost of finding the live version of one wallet row, without taking a lock
-- (so the probe does not queue behind writers and creates no versions).
CREATE OR REPLACE FUNCTION bench.probe_wallet(p_id bigint)
RETURNS TABLE (shared_hit bigint, shared_read bigint, exec_ms numeric)
LANGUAGE plpgsql AS $$
DECLARE
    j json;
BEGIN
    EXECUTE format('EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) SELECT balance FROM public.wallet WHERE id = %s', p_id) INTO j;
    RETURN QUERY SELECT (j->0->'Plan'->>'Shared Hit Blocks')::bigint,
                        (j->0->'Plan'->>'Shared Read Blocks')::bigint,
                        (j->0->>'Execution Time')::numeric;
END $$;

-- Cost of the ledger tail sum for one wallet (Heap Fetches show up here
-- when the visibility map is not all-visible, e.g. under a held horizon).
CREATE OR REPLACE FUNCTION bench.probe_ledger_tail(p_id bigint)
RETURNS TABLE (shared_hit bigint, shared_read bigint, heap_fetches bigint, tail_rows bigint, exec_ms numeric)
LANGUAGE plpgsql AS $$
DECLARE
    j json;
    b xid8;
BEGIN
    SELECT upto_xid INTO b FROM public.wallet_snapshot WHERE wallet_id = p_id ORDER BY upto_xid DESC LIMIT 1;
    EXECUTE format('EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) SELECT sum(amount) FROM public.ledger WHERE wallet_id = %s AND xid >= %L::xid8', p_id, b) INTO j;
    RETURN QUERY
    WITH RECURSIVE nodes(n) AS (
        SELECT j->0->'Plan'
        UNION ALL
        SELECT p FROM nodes, json_array_elements(COALESCE(n->'Plans', '[]'::json)) AS p
    )
    SELECT (j->0->'Plan'->>'Shared Hit Blocks')::bigint,
           (j->0->'Plan'->>'Shared Read Blocks')::bigint,
           COALESCE((SELECT sum((n->>'Heap Fetches')::bigint) FROM nodes WHERE n->>'Heap Fetches' IS NOT NULL), 0)::bigint,
           COALESCE((SELECT sum((n->>'Actual Rows')::numeric * COALESCE((n->>'Actual Loops')::numeric, 1)) FROM nodes WHERE n->>'Node Type' IN ('Index Only Scan', 'Index Scan', 'Seq Scan', 'Bitmap Heap Scan')), 0)::bigint,
           (j->0->>'Execution Time')::numeric;
END $$;

-- Number of index tuples (TIDs) that point at versions of one key in wallet_pkey.
-- Under a held xmin horizon non-HOT updates add a new TID per version.
-- Walks every leaf page: run it at checkpoints, not every second.
-- Leaf high keys (item 1 on a non-rightmost page) are pivot copies of the
-- right sibling's first key, not TIDs: they are excluded, otherwise a key that
-- spans many leaf pages would be over-counted by one per page.
-- Posting-list tuples (deduplication) count as cardinality(tids).
CREATE OR REPLACE FUNCTION bench.wallet_pkey_tids(p_id bigint)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    -- bt_page_items prints the key bytes in on-disk (little-endian) order.
    le_key text := (SELECT string_agg(substr(h, i, 2), ' ' ORDER BY i DESC)
                    FROM (SELECT encode(int8send(p_id), 'hex') AS h) s,
                         generate_series(1, 15, 2) AS i);
    total bigint := 0;
    pg record;
BEGIN
    FOR pg IN SELECT blkno, btpo_next
              FROM bt_multi_page_stats('wallet_pkey', 1, -1)
              WHERE type = 'l'
    LOOP
        total := total + COALESCE((
            SELECT sum(COALESCE(cardinality(tids), 1))
            FROM bt_page_items('wallet_pkey', pg.blkno::int)
            WHERE data = le_key
              AND NOT (pg.btpo_next <> 0 AND itemoffset = 1)
        ), 0);
    END LOOP;
    RETURN total;
END $$;
