-- whynoindex 0.1.0: why does Postgres not use my index?
-- Install:  psql -f whynoindex.sql
-- Ask:      SELECT whynoindex.why($$ SELECT * FROM orders WHERE lower(email) = 'a@b.c' $$);
-- Remove:   DROP SCHEMA whynoindex CASCADE;
-- MIT License, https://github.com/z00mggwp/whynoindex

BEGIN;
DROP SCHEMA IF EXISTS whynoindex CASCADE;
CREATE SCHEMA whynoindex;

-- The plan of a query, with other settings if wanted. The query does not run.
-- Everything happens in a block that is rolled back, read only, so a second statement
-- that was pasted by mistake can not change anything.
CREATE FUNCTION whynoindex.plan(query text, settings text[] DEFAULT '{}') RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE
    result json;
    answer text;
    one text;
    generic text := '';
BEGIN
    IF query ~ '\$\d' AND current_setting('server_version_num')::int >= 160000 THEN generic := ', GENERIC_PLAN'; END IF;
    BEGIN
        FOREACH one IN ARRAY settings LOOP
            PERFORM set_config(split_part(one, '=', 1), split_part(one, '=', 2), true);
        END LOOP;
        PERFORM set_config('transaction_read_only', 'on', true);
        EXECUTE 'EXPLAIN (VERBOSE, FORMAT JSON' || generic || ') ' || query INTO result;
        RAISE EXCEPTION USING ERRCODE = 'WHYNI', MESSAGE = coalesce(result::text, 'null');
    EXCEPTION WHEN SQLSTATE 'WHYNI' THEN
        GET STACKED DIAGNOSTICS answer = MESSAGE_TEXT;
    END;
    RETURN answer::jsonb;
END $f$;

-- Could Postgres search with this index for this condition? Tried out on an empty
-- temporary copy of the table, which is rolled back. 'yes', 'no' or an error message.
CREATE FUNCTION whynoindex.try(rel regclass, alias text, condition text, VARIADIC indexes text[]) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE
    result json;
    answer text;
    one text;
    generic text := '';
BEGIN
    IF condition ~ '\$\d' AND current_setting('server_version_num')::int >= 160000 THEN generic := ', GENERIC_PLAN'; END IF;
    BEGIN
        PERFORM set_config('enable_seqscan', 'off', true), set_config('enable_indexscan', 'on', true),
                set_config('enable_bitmapscan', 'on', true);
        EXECUTE format('CREATE TEMP TABLE whynoindex_copy (LIKE %s)', rel);
        FOREACH one IN ARRAY indexes LOOP
            EXECUTE 'CREATE INDEX ON pg_temp.whynoindex_copy ' || one;
        END LOOP;
        EXECUTE format('EXPLAIN (FORMAT JSON%s) SELECT 1 FROM pg_temp.whynoindex_copy AS %I WHERE %s', generic, alias, condition) INTO result;
        RAISE EXCEPTION USING ERRCODE = 'WHYNI',
            MESSAGE = CASE WHEN jsonb_path_exists(result::jsonb, '$.**."Index Cond"') THEN 'yes' ELSE 'no' END;
    EXCEPTION
        WHEN SQLSTATE 'WHYNI' THEN GET STACKED DIAGNOSTICS answer = MESSAGE_TEXT;
        WHEN OTHERS THEN GET STACKED DIAGNOSTICS answer = MESSAGE_TEXT;
    END;
    RETURN answer;
END $f$;

-- '((a = 1) AND (b = 2))' becomes {(a = 1),(b = 2)}. With a null word, splits at every space.
CREATE FUNCTION whynoindex.split(expression text, word text) RETURNS text[] LANGUAGE plpgsql IMMUTABLE AS $f$
DECLARE
    e text := btrim(expression);
    gap text := CASE WHEN word IS NULL THEN ' ' ELSE ' ' || word || ' ' END;
    parts text[];
    depth int;
    quoted text;
    start int;
    i int;
    c text;
    wrapped boolean;
BEGIN
    LOOP
        parts := '{}'; depth := 0; quoted := NULL; start := 1; i := 1;
        wrapped := left(e, 1) = '(';
        WHILE i <= length(e) LOOP
            c := substr(e, i, 1);
            IF quoted IS NOT NULL THEN
                IF c = quoted THEN quoted := NULL; END IF;
            ELSIF c IN ('''', '"') THEN quoted := c;
            ELSIF c IN ('(', '[') THEN depth := depth + 1;
            ELSIF c IN (')', ']') THEN
                depth := depth - 1;
                IF depth = 0 AND i < length(e) THEN wrapped := false; END IF;
            ELSIF depth = 0 AND c = ' ' AND substr(e, i, length(gap)) = gap THEN
                parts := parts || substr(e, start, i - start);
                i := i + length(gap) - 1;
                start := i + 1;
            END IF;
            i := i + 1;
        END LOOP;
        EXIT WHEN NOT wrapped;
        e := btrim(substr(e, 2, length(e) - 2));
    END LOOP;
    RETURN parts || substr(e, start);
END $f$;

-- Left side, operator and right side of a comparison. The side with the column comes first.
CREATE FUNCTION whynoindex.sides(condition text, alias text, OUT lhs text, OUT op text, OUT rhs text) LANGUAGE plpgsql IMMUTABLE AS $f$
DECLARE
    words text[] := whynoindex.split(condition, NULL);
    flip jsonb := '{"<": ">", ">": "<", "<=": ">=", ">=": "<="}';
    keep text;
BEGIN
    lhs := array_to_string(words, ' ');
    FOR i IN 2 .. coalesce(array_length(words, 1), 0) - 1 LOOP
        IF words[i] ~ '^[-+*/<>=~!@#%^&|`?]+$' THEN
            lhs := array_to_string(words[: i - 1], ' ');
            op := words[i];
            rhs := array_to_string(words[i + 1 :], ' ');
            EXIT;
        END IF;
    END LOOP;
    IF op IS NOT NULL AND position(quote_ident(alias) || '.' IN lhs) = 0 AND position(quote_ident(alias) || '.' IN rhs) > 0 THEN
        keep := lhs; lhs := rhs; rhs := keep;
        op := coalesce(flip ->> op, op);
    END IF;
END $f$;

-- Which columns of the table are in this piece of a condition?
CREATE FUNCTION whynoindex.columns(rel regclass, alias text, condition text) RETURNS smallint[] LANGUAGE sql STABLE AS $f$
    SELECT coalesce(array_agg(attnum), '{}')
    FROM pg_attribute, regexp_replace(condition, '''[^'']*''', '', 'g') AS bare,
         regexp_replace(quote_ident(alias) || '.' || quote_ident(attname), '([^[:alnum:]_ ])', '\\\1', 'g') AS pattern
    WHERE attrelid = rel AND attnum > 0 AND NOT attisdropped
      AND bare ~ ('(^|[^[:alnum:]_".])' || pattern || '($|[^[:alnum:]_"$])')
$f$;

-- An index that Postgres can use for the condition, tried out, or null
CREATE FUNCTION whynoindex.advice(rel regclass, alias text, condition text) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE
    s record;
    expression text;
    tail text;
    trigrams text;
    -- An index belongs on the whole table, not on one partition
    place regclass := (SELECT CASE WHEN relispartition THEN pg_partition_root(rel) ELSE rel END FROM pg_class WHERE oid = rel);
BEGIN
    SELECT * INTO s FROM whynoindex.sides(condition, alias);
    IF s.op IN ('<>', '!~~', '!~~*', '!~', '!~*') OR s.lhs IS NULL THEN RETURN NULL; END IF;
    IF s.op IS NULL THEN s.lhs := regexp_replace(s.lhs, ' IS (NOT )?(NULL|TRUE|FALSE)$', ''); END IF;
    -- The index does not know the alias
    expression := replace(s.lhs, quote_ident(alias) || '.', '');
    SELECT quote_ident(nspname) || '.gin_trgm_ops' INTO trigrams
        FROM pg_opclass JOIN pg_namespace n ON n.oid = opcnamespace WHERE opcname = 'gin_trgm_ops';
    FOREACH tail IN ARRAY ARRAY[
        '((' || expression || '))',
        '((' || expression || ') text_pattern_ops)',
        'USING gin ((' || expression || ') ' || coalesce(trigrams, 'gin_trgm_ops') || ')',
        'USING gin ((' || expression || '))',
        'USING gist ((' || expression || '))'] LOOP
        IF whynoindex.try(rel, alias, condition, tail) = 'yes' THEN
            -- ((email)) can be written (email)
            tail := regexp_replace(tail, '\(\(((?:[a-z_][a-z0-9_.]*\([^()]*\)|[a-z_][a-z0-9_]*|"[^"]+"))\)', '(\1');
            RETURN format('CREATE INDEX ON %s %s;', place, tail);
        END IF;
    END LOOP;
    IF trigrams IS NULL AND s.op IN ('~~', '~~*', '~', '~*') THEN
        IF expression !~ '^([a-z_][a-z0-9_]*|"[^"]+")$' THEN expression := '(' || expression || ')'; END IF;
        RETURN format('CREATE EXTENSION pg_trgm; CREATE INDEX ON %s USING gin (%s gin_trgm_ops);', place, expression);
    END IF;
    RETURN NULL;
END $f$;

-- Why can this index not be searched with this condition?
CREATE FUNCTION whynoindex.reason(rel regclass, alias text, condition text, key text, tail text, method text, OUT why text, OUT fix text) LANGUAGE plpgsql AS $f$
DECLARE
    s record;
    columns smallint[] := whynoindex.columns(rel, alias, condition);
    asked text;
    kind text;
    other text;
BEGIN
    IF array_length(whynoindex.split(condition, 'OR'), 1) > 1 THEN
        FOREACH other IN ARRAY whynoindex.split(condition, 'OR') LOOP
            IF whynoindex.try(rel, alias, other, tail) <> 'yes' THEN
                why := format('With OR, every side needs an index. This one does not help with %s', replace(array_to_string(whynoindex.split(other, 'OR'), ' OR '), quote_ident(alias) || '.', ''));
                RETURN;
            END IF;
        END LOOP;
    END IF;
    SELECT * INTO s FROM whynoindex.sides(condition, alias);
    asked := replace(s.lhs, quote_ident(alias) || '.', '');
    IF array_length(columns, 1) = 1 THEN
        SELECT format_type(atttypid, atttypmod) INTO kind FROM pg_attribute WHERE attrelid = rel AND attnum = columns[1];
    END IF;

    IF s.op = '<>' OR s.op LIKE '!%' THEN
        why := format('An index finds what is there. It can not search for what is not (%s)', s.op);
    ELSIF asked ~ '^\(?("[^"]+"|[a-z_][a-z0-9_]*)\)?::date$' OR asked ~ '^date\(("[^"]+"|[a-z_][a-z0-9_]*)\)$' THEN
        why := format('The query asks for %s, the index has %s', asked, key);
        IF s.op = '=' THEN
            other := format('%s >= %s AND %s < (%s + 1)', key, s.rhs, key, s.rhs);
            IF whynoindex.try(rel, alias, other, tail) = 'yes' THEN fix := 'WHERE ' || other; END IF;
        END IF;
    ELSIF asked ~ '^\(("[^"]+"|[a-z_][a-z0-9_]*)\)::' AND kind IS NOT NULL THEN
        why := format('The column is %s, but the query compares it as %s', kind, regexp_replace(asked, '^.*?\)::', ''));
        -- Numbers, dates and the like. Texts can be equal as numbers and still be different texts
        IF kind !~ '^(text|character|"char"|citext)' THEN fix := 'give the value as ' || kind; END IF;
        IF fix IS NOT NULL AND s.rhs ~ '^''?-?\d+\.0*''?(::numeric|::double precision)?$' THEN
            other := format('%s %s %s', key, s.op, substring(s.rhs FROM '-?\d+'));
            IF whynoindex.try(rel, alias, other, tail) = 'yes' THEN fix := 'WHERE ' || other; END IF;
        ELSIF fix IS NOT NULL AND s.rhs ~ '^''[^'']*''::[a-z ]+$' THEN
            other := format('%s %s %s::%s', key, s.op, regexp_replace(s.rhs, '::[a-z ]+$', ''), kind);
            IF whynoindex.try(rel, alias, other, tail) = 'yes' THEN fix := 'WHERE ' || other; END IF;
        END IF;
    ELSIF asked IS DISTINCT FROM key AND '(' || asked || ')' IS DISTINCT FROM key AND asked !~ ' IS (NOT )?NULL$' THEN
        why := format('The query asks for %s, the index has %s', asked, key);
    ELSIF s.op IN ('~~', '~~*', '~', '~*') THEN
        IF s.op = '~~' AND s.rhs ~ '^''[^%_]' AND method = 'btree' THEN
            why := 'The index is sorted by the rules of a language. LIKE needs one sorted by plain characters';
        ELSIF s.op = '~~' AND method = 'btree' THEN
            why := 'The pattern starts with a wildcard, so there is no place in the index to start at';
        ELSE
            why := format('A %s index can not search with %s', method, CASE s.op WHEN '~~*' THEN 'ILIKE' WHEN '~~' THEN 'LIKE' ELSE s.op END);
        END IF;
    ELSE
        why := format('A %s index can not search for %s', method, replace(array_to_string(whynoindex.split(condition, 'AND'), ' '), quote_ident(alias) || '.', ''));
    END IF;
END $f$;

CREATE FUNCTION whynoindex.why(query text) RETURNS SETOF text LANGUAGE plpgsql AS $f$
DECLARE
    now_plan jsonb;
    off_plan jsonb;
    node jsonb;
    rel regclass;
    alias text;
    filter text;
    parts text[];
    part text;
    info record;
    idx record;
    r record;
    asked smallint[];
    first smallint[];
    verdict text;
    pred text;
    fix text;
    usable boolean;
    fixed boolean;
    found_one boolean := false;
    seen text[] := '{}';
    mark text;
    leads boolean;
BEGIN
    query := regexp_replace(query, '[;\s]+$', '');
    now_plan := whynoindex.plan(query);
    IF jsonb_typeof(now_plan) <> 'array' THEN RAISE EXCEPTION 'This has no plan. Give one SELECT, INSERT, UPDATE or DELETE'; END IF;

    FOR node IN SELECT jsonb_path_query(now_plan, '$.** ? (@."Node Type" == "Seq Scan")') LOOP
        -- Lax paths can show the same node twice
        CONTINUE WHEN node ->> 'Relation Name' IS NULL OR node ->> 'Schema' LIKE 'pg_temp%';
        rel := format('%I.%I', node ->> 'Schema', node ->> 'Relation Name')::regclass;
        alias := node ->> 'Alias';
        filter := node ->> 'Filter';
        -- Partitions of one table have the same answer
        SELECT coalesce((SELECT inhparent::text FROM pg_inherits WHERE inhrelid = rel LIMIT 1), rel::oid::text)
            || coalesce(replace(filter, quote_ident(alias) || '.', ''), '') INTO mark;
        CONTINUE WHEN mark = ANY (seen);
        seen := seen || mark;
        IF found_one THEN RETURN NEXT ''; END IF;
        found_one := true;

        SELECT c.relpages, c.reltuples, s.n_live_tup, s.n_mod_since_analyze,
               s.last_analyze IS NULL AND s.last_autoanalyze IS NULL AS never
            INTO info FROM pg_class c LEFT JOIN pg_stat_all_tables s ON s.relid = c.oid WHERE c.oid = rel;
        IF filter IS NULL THEN
            RETURN NEXT format('%s: reads the whole table, because no condition in WHERE is about this table alone', rel);
            CONTINUE;
        END IF;
        RETURN NEXT format('%s: reads the whole table%s to find about %s', rel,
            CASE WHEN info.reltuples > 0 THEN format(' (%s rows)', round(info.reltuples::numeric)) ELSE '' END, node ->> 'Plan Rows');
        parts := whynoindex.split(filter, 'AND');
        -- The result of a subquery is only a name in the plan. Any other value of its type will do
        FOR i IN 1 .. array_length(parts, 1) LOOP
            IF parts[i] ~ '\$0|\((Init|Sub)Plan \d+\)' AND array_length(whynoindex.columns(rel, alias, parts[i]), 1) = 1 THEN
                parts[i] := regexp_replace(parts[i], '\(InitPlan \d+\)\.col\d+|\((Init|Sub)Plan \d+\)|\$\d+',
                    (SELECT format('(SELECT NULL::%s)', format_type(atttypid, atttypmod)) FROM pg_attribute
                     WHERE attrelid = rel AND attnum = (whynoindex.columns(rel, alias, parts[i]))[1]), 'g');
            END IF;
        END LOOP;
        filter := '(' || array_to_string(parts, ') AND (') || ')';
        verdict := whynoindex.try(rel, alias, filter, VARIADIC '{}'::text[]);
        IF verdict NOT IN ('yes', 'no') THEN
            RETURN NEXT format('  Can not tell, this condition does not stand alone: %s', verdict);
            CONTINUE;
        END IF;
        asked := whynoindex.columns(rel, alias, filter);
        usable := false;
        fixed := false;

        FOR idx IN
            SELECT i.indexrelid::regclass AS name, i.indisvalid AND i.indisready AS valid, i.indkey::smallint[] AS keys,
                   pg_get_indexdef(i.indexrelid, 1, true) AS key, am.amname AS method,
                   substr(d, position(' USING ' IN d)) AS tail, pg_get_expr(i.indpred, i.indrelid) AS pred,
                   (SELECT array_agg(DISTINCT refobjsubid::smallint) FROM pg_depend
                    WHERE classid = 'pg_class'::regclass AND objid = i.indexrelid AND refobjid = i.indrelid AND refobjsubid > 0) AS used
            FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_am am ON am.oid = c.relam, pg_get_indexdef(i.indexrelid) AS d
            WHERE i.indrelid = rel ORDER BY i.indexrelid
        LOOP
            CONTINUE WHEN NOT (coalesce(idx.used, '{}') || idx.keys) && asked;
            RETURN NEXT format('  %s', idx.name);
            verdict := whynoindex.try(rel, alias, filter, idx.tail);
            -- The columns in the first part of the index
            IF idx.keys[0] > 0 THEN first := ARRAY[idx.keys[0]];
            ELSE SELECT coalesce(array_agg(attnum), '{}') INTO first FROM pg_attribute
                 WHERE attrelid = rel AND attnum > 0 AND NOT attisdropped AND idx.key ~ ('\m' || attname || '\M');
            END IF;
            -- Postgres can also use the second column alone, but then it reads the whole index
            IF verdict = 'yes' AND idx.method = 'btree' THEN
                leads := false;
                FOREACH part IN ARRAY parts LOOP
                    leads := leads OR whynoindex.columns(rel, alias, part) && first
                        AND whynoindex.try(rel, alias, '(' || part || ')' || coalesce(' AND ' || idx.pred, ''), idx.tail) = 'yes';
                END LOOP;
                IF NOT leads THEN verdict := 'no'; END IF;
            END IF;

            IF verdict = 'yes' AND NOT idx.valid THEN
                RETURN NEXT '    It is broken. CREATE INDEX CONCURRENTLY did not finish';
                RETURN NEXT format('    Try: REINDEX INDEX %s;', idx.name);
                fixed := true;
            ELSIF verdict = 'yes' THEN
                usable := true;
                off_plan := whynoindex.plan(query, ARRAY['enable_seqscan=off', 'enable_indexscan=on', 'enable_bitmapscan=on']);
                RETURN NEXT format('    It fits, but Postgres expects the whole table to be cheaper (cost %s, with an index %s)',
                    now_plan -> 0 -> 'Plan' ->> 'Total Cost', off_plan -> 0 -> 'Plan' ->> 'Total Cost');
                IF current_setting('enable_indexscan') = 'off' OR current_setting('enable_bitmapscan') = 'off' THEN
                    RETURN NEXT '    enable_indexscan or enable_bitmapscan is off here';
                ELSIF info.never OR info.n_mod_since_analyze > greatest(info.n_live_tup, 1000) * 0.2 THEN
                    RETURN NEXT CASE WHEN info.never THEN '    It guesses, because the table was never analyzed'
                        ELSE format('    It counts with old numbers: %s rows changed since the last ANALYZE', info.n_mod_since_analyze) END;
                    RETURN NEXT format('    Try: ANALYZE %s;', rel);
                ELSIF info.relpages <= 20 THEN
                    RETURN NEXT format('    That is right. The table is small, only %s kB', info.relpages * current_setting('block_size')::int / 1024);
                ELSIF current_setting('random_page_cost')::float > 1.1 AND EXISTS (
                    SELECT FROM jsonb_path_query(whynoindex.plan(query, ARRAY['random_page_cost=1.1']), '$.**."Index Name"') n
                    JOIN pg_class c ON c.relname = n #>> '{}' WHERE c.oid = idx.name) THEN
                    RETURN NEXT format('    random_page_cost is %s, which is meant for spinning disks. With 1.1 it would use the index', current_setting('random_page_cost'));
                    RETURN NEXT '    Try: SET random_page_cost = 1.1;';
                ELSIF info.reltuples > 0 AND (node ->> 'Plan Rows')::float / info.reltuples > 0.05 THEN
                    RETURN NEXT format('    The query wants %s %% of all rows. For that many, reading everything is often faster',
                        round(((node ->> 'Plan Rows')::float / info.reltuples * 100)::numeric));
                END IF;
            ELSIF verdict <> 'no' THEN
                RETURN NEXT format('    Can not tell: %s', verdict);
                usable := true;
            ELSE
                pred := idx.pred;
                IF pred IS NOT NULL AND whynoindex.try(rel, alias, filter, left(idx.tail, position(' WHERE ' IN idx.tail) - 1)) = 'yes' THEN
                    RETURN NEXT format('    It has only the rows with %s, and the query may want others', pred);
                    IF whynoindex.try(rel, alias, format('(%s) AND %s', filter, pred), idx.tail) = 'yes' THEN
                        RETURN NEXT format('    Try: AND %s', pred);
                        RETURN NEXT '    if that is what you mean';
                    END IF;
                    CONTINUE;
                END IF;
                IF NOT first && asked THEN
                    RETURN NEXT format('    It is sorted by %s first, and the query does not ask for that', idx.key);
                    CONTINUE;
                END IF;
                FOREACH part IN ARRAY parts LOOP
                    CONTINUE WHEN NOT whynoindex.columns(rel, alias, part) && first;
                    SELECT * INTO r FROM whynoindex.reason(rel, alias, part, idx.key, idx.tail, idx.method);
                    RETURN NEXT '    ' || r.why;
                    IF r.fix IS NOT NULL THEN
                        RETURN NEXT '    Try: ' || r.fix;
                        fixed := true;
                    END IF;
                END LOOP;
            END IF;
        END LOOP;

        -- No index and no other way of writing it: is there an index that would work?
        IF NOT usable AND NOT fixed THEN
            fix := NULL;
            -- With OR, the sides that have no index yet
            IF array_length(parts, 1) = 1 AND array_length(whynoindex.split(filter, 'OR'), 1) > 1 THEN
                SELECT string_agg(DISTINCT a, ' ') INTO fix FROM (
                    SELECT whynoindex.advice(rel, alias, side) AS a FROM unnest(whynoindex.split(filter, 'OR')) side
                    WHERE NOT EXISTS (SELECT FROM pg_index i, pg_get_indexdef(i.indexrelid) d WHERE i.indrelid = rel AND i.indisvalid
                        AND whynoindex.try(rel, alias, side, substr(d, position(' USING ' IN d))) = 'yes')) x;
            ELSE
                FOR part IN SELECT p FROM unnest(parts) WITH ORDINALITY u(p, n) ORDER BY (whynoindex.sides(p, alias)).op IS DISTINCT FROM '=', n LOOP
                    fix := whynoindex.advice(rel, alias, part);
                    EXIT WHEN fix IS NOT NULL;
                END LOOP;
            END IF;
            IF fix IS NOT NULL THEN RETURN NEXT '  An index that fits: ' || fix;
            ELSE RETURN NEXT '  No index can help with this condition';
            END IF;
        END IF;
    END LOOP;
    IF NOT found_one THEN RETURN NEXT 'No table is read from start to end. Postgres uses an index everywhere'; END IF;
END $f$;

COMMIT;
