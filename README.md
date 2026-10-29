# Migrations Tooling

A Discourse plugin with the v2 migration tools. It also works on its own, without a Discourse install.

The code is split into four path gems in `gems/`:

- `core/` — `Migrations::*`: SQLite schemas, DB infrastructure, IntermediateDB models, and the
  conversion framework (`Migrations::Conversion::*`).
- `tooling/` — `Migrations::Tooling::*`: the schema DSL, `disco schema` commands, benchmarks.
- `converters/` — `Migrations::Converters::*`: public converter implementations + source adapters.
- `importer/` — `Migrations::Importer::*`: the row importer and the uploads importer.

The command framework comes from the `discourse-disco-cli` gem and the progress output from
`mini_progress`.

## Command line interface

`bin/disco` is the only launcher. Run it without arguments, or with `--help`, for the list of
commands:

```bash
bin/disco --help
```

It runs in one of two modes, depending on where the plugin is:

- **Inside Discourse** (`<discourse>/plugins/migrations-tooling`): it boots Rails with core's
  Gemfile first, which also loads the plugin's gems. All commands work.
- **Standalone** (anywhere else, or with `DISCO_STANDALONE=1`): it uses the plugin's Gemfile and
  doesn't boot Rails. Commands that need Rails (`import`, `upload`, `schema`, `check`) and
  converters that need Discourse's files (`convert discourse`) refuse to run.

The commands are registered in `disco/register.rb`.

## Converters

Public converters live in `gems/converters/lib/migrations/converters/`. To run a private
(closed-source) converter, put its code in a subdirectory of `private/converters/` in the plugin
(or point `MIGRATIONS_PRIVATE_CONVERTERS_PATH` at it).

A converter that reads files from a Discourse install declares `requires_discourse!`. The
Discourse converter does, because its markdown engine builds its parser bundle from core's sources
(it caches the bundle under `<discourse>/tmp/migrations/`).

### Database ownership and fork safety

All database handles in migrations tooling must be opened through
`Database::ManagedConnection.open(driver)`. The converter and importer share
`Database::Drivers::Postgres`; SQLite uses `Database::Drivers::Sqlite` through
`Database::Connection`. `Connection.open_database` also returns a managed wrapper,
not a native SQLite handle. Close connections explicitly or use a block-scoped factory.

A driver implements `open`, `configure(handle)`, and `close(handle)`. Its constructor
must clean up native allocations if it raises before returning a handle. The manager
owns registration, configuration failure cleanup, operation leases, and removal after
successful close. A failed close retains the registration so a live handle cannot become
invisible to the fork coordinator. Adapter code uses `with { |handle| ... }` internally;
do not retain or expose the native handle outside that operation.

Drivers without an explicit policy prohibit forks while their connections are open.
There is no fallback worker backend. To support forks, implement and test one of:

| Policy | Driver contract | Current use |
| --- | --- | --- |
| `:forbid` (default) | Close the connection before starting workers. | General SQLite connections, including importer databases and schema tooling. |
| `:discard` | `discard(handle)` must neutralize inherited native cleanup without affecting the parent. | PostgreSQL; redirect its socket before libpq can send Terminate. |
| `:close_reopen` | `validate_fork!(handle)` must reject state that cannot be restored by `open` and `configure`. | Only explicitly reopenable SQLite connections, such as the converter's run database. |

SQLite connections require `reopenable: true` to opt in. Active transactions, attached
schemas, and temporary schema objects prevent a fork. The caller must finish its work
explicitly; forking does not commit transactions. This mode is for run connections whose
session configuration is defined by the driver, not arbitrary user-managed SQLite
sessions. Worker shards are opened in their worker and do not opt in. Do not use or call
SQLite's close API on an inherited live connection; see
[SQLite's fork guidance](https://www.sqlite.org/howtocorrupt.html#_carrying_an_open_database_connection_across_a_fork_).

`ForkManager` remains the sole worker-fork entry point. `Database::Lifecycle` owns the
registry and barrier. Construction and destruction hold shared leases; SQLite operations
also hold them. The entire prepare/fork-batch/restore interval holds exclusive access.
Concurrent PostgreSQL queries can continue while workers fork. Reentrant shared leases
follow threads so SQLite streaming fibers can nest operations, while PostgreSQL operation
leases prevent another fiber from reusing an active protocol stream. Forking inside an
active database operation or opening a connection inside a fork batch raises an error.

Ordinary forks and batches use the same protocol. All policies are validated before
connections are closed. If preparation or forking fails, every successfully suspended
connection is restored. Restoration attempts continue even if one fails; failed resources
remain unavailable. Partially started batches terminate and reap their unreaped workers.
If child-side discard or another child initialization hook fails, the child exits immediately
without running worker code or inherited exit handlers. PID checks also reject accidental
use of inherited connections and streams.

`Database::PostgresStream` is single-pass. `each` releases its lease and drains pending
results on exhaustion, early block exit, or an exception. When manually using `next`,
call `close` if stopping early. Closing a connection with an active operation raises
`BusyError`; an abandoned stream must not silently release protection while its query is
still in progress. The source adapter and importer both use this stream implementation.

#### Testing and enforcing adapter contracts

New drivers must pass the shared `a managed database driver` examples and add tests for
their native discard or restoration strategy. The lifecycle tests force construction,
close, and fork interleavings with queues, and exercise failure recovery for ordinary
forks and batches. Every fork test must reap its child and check its status or transport
its failure to the parent; assertions raised only in a child do not fail the parent runner.

The core boundary spec parses production Ruby files to restrict known native connection
constructors to their driver files and raw forks to `ForkManager`. Extend its constructor
list when adding a database library. This catches accidental bypasses; arbitrary native
libraries cannot be made fork-safe by inspecting their Ruby wrappers alone. Database
drivers must not implement their own independent fork hooks.

Real PostgreSQL lifecycle tests run without Rails against a disposable session in an
existing database (only temporary objects may be created):

```bash
cd gems/core
PGHOST=/var/run/postgresql MIGRATIONS_POSTGRES_DB=discourse_development ../../bin/rspec --tag postgres
```

The migration CI job enables these tests against the `postgres` database, alongside the
real SQLite tests. Verify that removing protection makes regression tests fail. Repeated
full conversions supplement these deterministic tests; they cannot prove all possible
interleavings safe.

#### Performance baseline

Local measurements comparing `943af8b6a13` with `b33564c4b9e` used Ruby 4.0.9,
pg 1.7.0, a Unix socket, and six measured iterations after warmup. PostgreSQL
stream comparisons used the same session and type map, alternating the previous
Enumerator loop with `PostgresStream`. These are throughput microbenchmarks, not
predictions for a large production conversion.

| Workload | Previous median | Managed median |
| --- | --- | --- |
| 1M single-integer hash rows (`generate_series`) | 386 ms | 451 ms (+17%) |
| 500k hash rows with an ID, username, 500-byte body, category ID, timestamp | 563 ms | 612 ms (+9%) |
| 1M two-column array rows (ID and username) | 360 ms | 387 ms (+8%) |
| 200k cached-statement SQLite inserts, 3 columns, 1,000-row transactions, journal off | 170 ms | 232 ms (+37%) |
| Small local conversion, 32 steps and 7 posts, warm markdown bundle | 1.203 s | 1.194 s |

Allocations per row were unchanged in the streaming and insert benchmarks. The
stream adds a Fiber handoff and ownership checks per row; SQLite inserts add lifecycle
and operation synchronization. The small conversion cannot establish that these costs
are negligible at scale. Potential optimizations are direct block iteration while
retaining the stream lease, and avoiding the global operation barrier for connections
whose policy already prohibits forks. Both require retaining the lifecycle regression
tests and measuring representative larger conversions.

### Partitioning large steps

Most steps run in a single worker. A handful are large enough that it's worth
splitting them across CPU cores, so the framework can run one worker per chunk of
the source. A step opts in from its `source` block:

```ruby
source do
  reads_table "topic_users", where: "user_id > 0"
  partition_by :topic_id
end
```

`reads_table` is the part that reads a whole table: it defines `items`
(`SELECT * FROM topic_users WHERE …`) and `max_progress` (the row count), filtered
by `where`. It works on its own, without partitioning — a plain table-copy step
declares just `reads_table` and writes neither method. `partition_by` adds the
split: it takes the key (normally a single indexed column, so each chunk is an
index range scan; pass an array for a composite key) and reuses the table and
filter from `reads_table`, so it only needs the column. When both are present the
generated queries add the chunk to their `WHERE` automatically.

Override `items` when you need specific columns, a join, or a particular order —
and then add `partition_slice` to its `WHERE` yourself:

```ruby
def items
  @source_db.query("SELECT id, name FROM topic_users WHERE #{partition_slice} AND name IS NOT NULL")
end
```

The framework does the rest. Before forking, it asks the adapter for the chunk
boundaries — evenly sized chunks over a numeric key, or a sorted-key scan for a
text/UUID/composite key. It then forks one worker per chunk; each worker reads
its `[lower, upper)` slice (that's what `partition_slice` expands to), writes its
own SQLite shard, and the shards are merged back into the run database.

Two things to get right:

- **In a custom query, add `partition_slice` to the `WHERE`.** Miss it and each
  worker reads the whole source instead of its slice — duplicated work and wrong
  counts.
- **Only partition order-independent steps.** Workers run concurrently and their
  output is merged, so there is no global order across the step. A running total
  or a sequence number across all rows can't be partitioned. Deduplication can,
  but do it in the source query (`DISTINCT ON`, a window function, a view) and
  partition on the dedup key, rather than keeping state in `process`.

## Schema DSL

The schema DSL lives in `gems/tooling/lib/migrations/tooling/schema/dsl/`. Config sources
are in `gems/tooling/config/schema/`. Generated artifacts (SQL, models, enums) are written
into `gems/core/`. See [docs/schema-configuration.md](docs/schema-configuration.md).

Key files:
- `table_builder.rb` - DSL for defining table configs
- `schema_resolver.rb` - Resolves DSL config + DB introspection into final schema
- `conventions_builder.rb` - Global column conventions (renames, type overrides)
- `generator.rb` - Generates SQL, models, and enums from resolved schema
- `validator.rb` - Validates DSL config
- `resolved_schema_validator.rb` - Validates resolved schema before generation

## Development

### Installing gems

```bash
bundle install
```

Inside Discourse, the plugin's `Gemfile` and `Gemfile.lock` are installed when Discourse boots
(`# gemfile: true` in `plugin.rb`). After changing the Gemfile, run `bundle lock --add-checksums`
and commit the lock.

### Running tests

`bin/rspec` runs a gem's specs with the plugin's Gemfile. Run it from the gem directory:

```bash
cd gems/core       && ../../bin/rspec
cd gems/tooling    && ../../bin/rspec
cd gems/converters && ../../bin/rspec
cd gems/importer   && ../../bin/rspec
```

Specs tagged `:discourse` read files from a Discourse install and run only when the plugin is
inside one. Specs tagged `:rails` also need a booted Rails environment; they run inside Discourse
with `MIGRATIONS_RAILS=1`:

```bash
cd gems/<gem> && MIGRATIONS_RAILS=1 ../../bin/rspec --tag rails
```

### Linting

```bash
bin/lint
```

Runs RuboCop with autocorrect and formats with Syntax Tree. `bundle exec rubocop` and
`bundle exec stree check Gemfile '**/*.rb' '**/*.rake'` check without changing files.
