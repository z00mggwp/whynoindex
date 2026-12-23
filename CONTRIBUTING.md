# Contributing

Everything is in `whynoindex.sql`:

- `plan` gets the plan of a query, with other settings if needed
- `try` puts indexes on an empty copy of the table and asks whether Postgres can search with them
- `reason` says in words why it can not
- `advice` looks for an index that works
- `why` puts it together

The cases are in `tests/test.sql`, one line each: a query and what the answer has to contain. A query with a wrong answer is a very good first contribution. Please add the `CREATE TABLE` and `CREATE INDEX`.

To run the tests: `psql -f whynoindex.sql && psql -f tests/test.sql` in an empty database.
