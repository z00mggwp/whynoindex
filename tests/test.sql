-- Every case: the question, and what the answer has to contain
\set ON_ERROR_STOP on
SET client_min_messages = warning;
DROP SCHEMA IF EXISTS shop CASCADE;
CREATE SCHEMA shop;
CREATE TABLE shop.orders (
    id int PRIMARY KEY, email text NOT NULL, status text NOT NULL, "Total Sum" numeric,
    created_at timestamptz NOT NULL, day timestamp NOT NULL, tags text[] NOT NULL, note text, country text);
INSERT INTO shop.orders SELECT i, 'user' || i || '@example.com', CASE WHEN i % 100 = 0 THEN 'open' ELSE 'done' END, i,
    timestamptz '2026-01-01' + i * interval '5 minutes', timestamp '2026-01-01' + i * interval '5 minutes',
    ARRAY['t' || i % 1000], 'note ' || i, 'c' || i % 5000 FROM generate_series(1, 60000) i;
CREATE INDEX orders_email ON shop.orders (email COLLATE "en_US.utf8");
CREATE INDEX orders_created ON shop.orders (created_at);
CREATE INDEX orders_day ON shop.orders (day);
CREATE INDEX orders_country ON shop.orders (status, country);
CREATE INDEX orders_total ON shop.orders ("Total Sum") WHERE status = 'open';
CREATE INDEX orders_status ON shop.orders (status);
CREATE TABLE shop.small AS SELECT i AS id, i AS n FROM generate_series(1, 50) i;
CREATE INDEX small_n ON shop.small (n);
CREATE TABLE shop.fresh WITH (autovacuum_enabled = off) AS SELECT i AS n, repeat('x', 200) AS t FROM generate_series(1, 20000) i;
CREATE INDEX fresh_n ON shop.fresh (n);
CREATE TABLE shop.parts (id int, name text) PARTITION BY RANGE (id);
CREATE TABLE shop.parts_1 PARTITION OF shop.parts FOR VALUES FROM (0) TO (1000);
CREATE TABLE shop.parts_2 PARTITION OF shop.parts FOR VALUES FROM (1000) TO (2000);
CREATE INDEX ON shop.parts (name);
-- The counters of a session arrive a moment later. ANALYZE must come after that
SELECT pg_sleep(1.5) \g /dev/null
ANALYZE shop.orders; ANALYZE shop.small;
CREATE TABLE shop.old WITH (autovacuum_enabled = off) AS SELECT 1 AS n, repeat('x', 200) AS t FROM generate_series(1, 20000) i;
CREATE INDEX old_n ON shop.old (n);
ANALYZE shop.old;
UPDATE shop.old SET n = 2 WHERE ctid NOT IN (SELECT ctid FROM shop.old LIMIT 5);
CREATE TABLE shop.visits AS SELECT i AS a, repeat(md5(i::text), 4) AS b, i % 300 AS c FROM generate_series(1, 20000) i;
CREATE INDEX visits_b_c ON shop.visits (b, c);
ANALYZE shop.visits;
-- Before Postgres 15, the counters arrive a moment later
SELECT pg_sleep(1.5) \g /dev/null

CREATE TABLE shop.twice AS SELECT i % 9000 AS n, repeat('y', 100) AS t FROM generate_series(1, 20000) i;
\set ON_ERROR_STOP off
\o /dev/null
SET client_min_messages = panic;
CREATE UNIQUE INDEX CONCURRENTLY twice_n ON shop.twice (n);
SET client_min_messages = warning;
\o
\set ON_ERROR_STOP on
CREATE TEMP TABLE cases (n int GENERATED ALWAYS AS IDENTITY, query text, wants text[]);
INSERT INTO cases (query, wants) VALUES
('SELECT * FROM shop.twice WHERE n = 5', '{It is broken,Try: REINDEX INDEX shop.twice_n}'),
('SELECT * FROM shop.orders WHERE lower(email) = ''user5@example.com''', '{asks for lower(email)%index has email,An index that fits: CREATE INDEX ON shop.orders (lower(email))}'),
('SELECT * FROM shop.orders WHERE id = 5.0', '{The column is integer%as numeric,Try: WHERE id = 5}'),
('SELECT * FROM shop.orders WHERE id = 5::numeric;', '{The column is integer%as numeric,Try: WHERE id = ''5''::integer}'),
('SELECT * FROM shop.orders WHERE date(created_at) = ''2026-02-01''', '{asks for date(created_at),Try: WHERE created_at >= ''2026-02-01''::date AND created_at <}'),
('SELECT * FROM shop.orders WHERE day::date = ''2026-02-01''', '{Try: WHERE day >= ''2026-02-01''::date AND day <}'),
('SELECT * FROM shop.orders WHERE email LIKE ''user50%''', '{sorted by the rules of a language,(email text_pattern_ops)}'),
('SELECT * FROM shop.orders WHERE email LIKE ''%50@example.com''', '{starts with a wildcard,gin_trgm_ops}'),
('SELECT * FROM shop.orders o WHERE o.email ILIKE ''user50@%''', '{can not search with ILIKE}'),
('SELECT * FROM shop.orders WHERE email <> ''a''', '{can not search for what is not,No index can help}'),
('SELECT * FROM shop.orders WHERE "Total Sum" = 700', '{only the rows with (status = ''open'',Try: AND (status}'),
('SELECT * FROM shop.orders WHERE status = ''done''', '{expects the whole table to be cheaper,99 % of all rows}'),
('SELECT * FROM shop.orders WHERE id = 5 OR note = ''note 7''', '{every side needs an index%note = ''note 7'',CREATE INDEX ON shop.orders (note)}'),
('SELECT * FROM shop.orders WHERE note = ''it''''s (a AND b'' AND lower(country) = ''c5''', '{CREATE INDEX ON shop.orders (note)}'),
('SELECT * FROM shop.orders WHERE tags @> ARRAY[''t5'']', '{CREATE INDEX ON shop.orders USING gin (tags)}'),
('SELECT * FROM shop.small WHERE n = 5', '{That is right. The table is small, only 8 kB}'),
('SELECT * FROM shop.old WHERE n = 1', '{counts with old numbers,Try: ANALYZE shop.old}'),
('SELECT * FROM shop.visits WHERE c = 5', '{sorted by b first,CREATE INDEX ON shop.visits (c)}'),
('SELECT * FROM shop.orders WHERE id = 5', '{No table is read from start to end}'),
('SELECT * FROM shop.orders o JOIN shop.small s ON s.id = o.id + 1', '{no condition in WHERE}'),
('SELECT * FROM shop.parts WHERE lower(name) = ''x''', '{asks for lower(name),CREATE INDEX ON shop.parts (lower(name))}'),
('UPDATE shop.orders SET note = ''changed'' WHERE lower(email) = ''user5@example.com''', '{lower(email)}'),
('SELECT * FROM shop.orders WHERE note = (SELECT max(t) FROM shop.fresh)', '{CREATE INDEX ON shop.orders (note)}');
INSERT INTO cases (query, wants) SELECT 'SELECT * FROM shop.orders WHERE lower(email) = $1', '{asks for lower(email),CREATE INDEX ON shop.orders (lower(email))}'
WHERE current_setting('server_version_num')::int >= 160000;

CREATE TEMP TABLE before AS SELECT count(*) FROM pg_class;
CREATE TEMP TABLE answers AS SELECT n, query, wants, (SELECT string_agg(l, E'\n') FROM whynoindex.why(query) l) AS answer FROM cases;
\pset format unaligned
\pset tuples_only on
SELECT '---- ' || query || E'\n' || answer FROM answers ORDER BY n;

-- The advice is only good if Postgres really takes the index
CREATE TEMP TABLE proof (query text, advice text, works boolean);
DO $$
DECLARE a record; advice text; BEGIN
    FOR a IN SELECT * FROM answers WHERE answer LIKE '%An index that fits: CREATE INDEX%' AND query !~ '\$1' LOOP
        advice := substring(a.answer FROM 'An index that fits: ([^\n]*)');
        EXECUTE advice;
        INSERT INTO proof SELECT a.query, advice, jsonb_path_exists(whynoindex.plan(regexp_replace(a.query, ';$', ''), ARRAY['enable_seqscan=off']), '$.**."Index Cond"');
    END LOOP;
END $$;
SELECT 'PROOF ' || works || ' ' || advice FROM proof;

SELECT 'FAILED ' || n || ' ' || query || ' wants ' || w || E'\n' || answer FROM answers, unnest(wants) w WHERE position('%' IN w) = 0 AND position(w IN answer) = 0
   OR position('%' IN w) > 0 AND answer NOT LIKE '%' || replace(w, '_', '\_') || '%';
SELECT 'FAILED proof ' || query || ' ' || advice FROM proof WHERE NOT works;
SET random_page_cost = 60;
SELECT 'FAILED never analyzed ' || a FROM (SELECT string_agg(l, E'\n') AS a FROM whynoindex.why('SELECT * FROM shop.fresh WHERE n > 19990') l) x WHERE a NOT LIKE '%never analyzed%ANALYZE shop.fresh%';
RESET random_page_cost;
SELECT 'FAILED something is left behind' WHERE EXISTS (SELECT FROM pg_class WHERE relname LIKE 'whynoindex_copy%');
SELECT 'FAILED the update ran' WHERE EXISTS (SELECT FROM shop.orders WHERE note = 'changed');
-- A second statement must not change anything
DO $$ BEGIN PERFORM whynoindex.why('SELECT 1; DELETE FROM shop.small'); EXCEPTION WHEN OTHERS THEN NULL; END $$;
SELECT 'FAILED the second statement ran' WHERE (SELECT count(*) FROM shop.small) <> 50;
SELECT 'DONE ' || count(*) || ' cases, ' || (SELECT count(*) FROM proof) || ' indexes proven' FROM answers;
