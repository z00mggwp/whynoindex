> **Note:** This project is no longer actively developed. The code and releases stay available.

# whynoindex

You made an index, and Postgres still reads the whole table. This tells you why, and what to do.

```sql
SELECT whynoindex.why($$ SELECT * FROM orders WHERE date(created_at) = '2026-02-01' $$);
```

```text
orders: reads the whole table (60000 rows) to find about 300
  orders_created
    The query asks for date(created_at), the index has created_at
    Try: WHERE created_at >= '2026-02-01'::date AND created_at < ('2026-02-01'::date + 1)
```

## Install

One SQL file. No extension, nothing to compile, no superuser. It works on hosted databases as well.

```sh
curl -sSfLO https://github.com/z00mggwp/whynoindex/releases/latest/download/whynoindex.sql
psql -f whynoindex.sql yourdatabase
```

Postgres 12 to 18. To remove it: `DROP SCHEMA whynoindex CASCADE;`

## What it finds

| Your query | What it says |
|---|---|
| `lower(email) = 'a@b.c'` | The query asks for lower(email), the index has email |
| `id = 5.0` | The column is integer, but the query compares it as numeric |
| `email LIKE 'ann%'` | The index is sorted by the rules of a language. LIKE needs one sorted by plain characters |
| `email LIKE '%.com'` | The pattern starts with a wildcard |
| `country = 'NL'`, index on `(status, country)` | It is sorted by status first, and the query does not ask for that |
| `total = 700`, index with `WHERE status = 'open'` | It has only the rows with status = 'open' |
| `id = 5 OR note = 'x'` | With OR, every side needs an index |
| `status = 'done'` | The query wants 99 % of all rows. Reading everything is often faster |
| the table changed a lot | It counts with old numbers. Try: ANALYZE |
| the disk is an SSD | random_page_cost is 4, which is meant for spinning disks |
| a failed `CREATE INDEX CONCURRENTLY` | The index is broken |

If no index fits, it names one that does.

## It does not guess

It makes an empty temporary copy of the table, puts one index after the other on it, and asks Postgres whether it could search with it. It tries its own advice the same way before it shows it. Then everything is rolled back.

- Your query does not run. Postgres only plans it.
- Nothing stays behind, and your table is not locked for reading or writing.
- It needs the right to make temporary tables, so it does not work on a read replica.

"An index that fits" means that Postgres can use it. Every index also makes writing slower, so whether it is worth it is up to you. The one thing it can not try is an index with `pg_trgm` when that extension is not installed.

Conditions between two tables (`JOIN ... ON`) are not explained yet.

## License

MIT
