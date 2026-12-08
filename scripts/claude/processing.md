# HAFBE Processing & Synchronization

This document covers how HAFBE processes blockchain data from HAF.

## Overview

HAFBE processes blocks from HAF (Hive Application Framework) via a main loop that runs continuously. The entry point is `hafbe_app.main()` called by `scripts/process_blocks.sh`.

**Processing pipeline:**
1. `scripts/process_blocks.sh` starts the application (see "Which loop runs" below)
2. `hafbe_app.main()` enters an infinite loop calling `hive.app_next_iteration()`
3. For each block range, `log_and_process_blocks()` orchestrates:
   - Balance Tracker processing (btracker)
   - HAFBE core processing (5 processors)
   - HAF state provider updates

## Which loop runs

haf_block_explorer registers in the HAF application registry (`hafd.applications`, haf#341) as `haf_block_explorer`, the name it locks (`--lock=haf_block_explorer`): HAF's lock helpers (`hive._app_broken_reason`, haf#454; `hive._missing_app_process_procedure` before it, haf#403) find the row by the lock name. Its group holds the context `hafbe_app` (the context name is unchanged) and the embedded balance tracker's. `db/hafbe_app.sql` unregisters whatever other row holds the balance tracker's context (found by context, not by name) before it registers, and refuses (install exits non-zero) a row holding `hafbe_app` under another name, e.g. one left as `hafbe_app` by an install older than the rename: replay from scratch, or `SELECT hive.app_unregister('hafbe_app');` and reinstall. Re-registering over `haf_block_explorer` keeps its `paused` flag.

`scripts/process_blocks.sh` asks the registry before it starts anything; `haf_app_driver.py` being on PATH (the psql base image ships it) is not enough, since the driver exits before its first range when the registry cannot run the app:

| Registry state | process_blocks.sh |
|---|---|
| `haf_block_explorer` registered, `process_procedure` (`hafbe_app.process_blocks`) exists | `exec haf_app_driver.py --app=haf_block_explorer --lock=haf_block_explorer` (the legacy loop when the binary is missing) |
| `haf_block_explorer` registered, procedure NULL or gone | exit 1, "Reinstall haf_block_explorer" |
| a row named `hafbe_app` holds the `hafbe_app` context | exit 1, replay or unregister `hafbe_app` and reinstall |
| another application's `contexts` hold `hafbe_app` | exit 1, no second loop |
| nothing registered for `hafbe_app` (no registry: HAF 1.28.6 and older) | legacy `CALL hafbe_app.main(...)` loop |
| cannot connect | retried `REGISTRY_PROBE_ATTEMPTS` (12) times, `REGISTRY_PROBE_RETRY_SECONDS` (5 s) apart, then exit 1 for the restart policy |
| registry query fails on a live connection | exit 1 |

The driver runs the whole group (`hafbe_app` + the embedded balance tracker context). On a HAF without the registry `db/hafbe_app.sql` skips `hive.app_register` with a WARNING, and `main()` runs without `hive.acquire_app_block_processor_locks` (WARNING) when HAF has no lock helpers. Tested by `tests/process_blocks_selection/run_test.sh` (see tests.md).

### Concurrent balance tracker massive sync (`BTRACKER_SYNC_PARALLELISM`)

Under the driver, `BTRACKER_SYNC_PARALLELISM` above 1 (compose passes it to `backend-block-processing`, default 1) makes `process_blocks.sh` export it with `BTRACKER_SCHEMA=hafbe_bal`, prepend `submodules/btracker/scripts` to `PYTHONPATH` and add `--process-python=btracker_parallel:process_blocks` (btracker's `scripts/btracker_parallel.py`; the image ships that one file at the same path). In massive sync the range processor spreads each batch's btracker processor groups over that many connections, each group committing on its own, then calls `hafbe_app.process_blocks` in the driver's transaction; the `btracker_process_blocks` call in `log_and_process_blocks()` then skips the range the groups applied. Live sync stays on one session. A value that is not a positive integer prints a WARNING and runs serial; the legacy `CALL main()` loop ignores it. `db/parallel_sync.sql` comes with btracker's `install_app.sh --schema=hafbe_bal`. In parallel mode the `btracker` field of `sync_time_logs` drops to about 0: measure by blocks/hour and the driver's `btracker_parallel: blocks A..B: begin/staging/groups/finish` lines.

## Processing Stages

HAFBE uses two synchronization stages defined in `db/hafbe_app.sql`:

### MASSIVE_PROCESSING (Bulk Sync)

- **When**: Initial sync or catching up after downtime
- **Batch size**: 10,000 blocks per iteration
- **Optimization**: `synchronous_commit = OFF` for throughput
- **Behavior**: No cache tables, indexes created after stage completes
- **Not only the initial sync**: HAF re-enters this stage for any catch-up of
  more than 101 blocks (restart, stack switch, slow live processing). Work that
  is only meant for the genesis replay must key off `NOT isIndexesCreated()`,
  not the stage name. `process_blocks()` does this for the `VACUUM` request on
  the `current_*` tables: HAF runs it as `VACUUM FULL ANALYZE` under an ACCESS
  EXCLUSIVE lock, which is fine once over a replay but stalled every
  post-restart catch-up (see balance_tracker#64 for the same pattern)

### LIVE Mode

- **When**: Caught up with blockchain head
- **Batch size**: 1 block per iteration
- **Optimization**: `synchronous_commit = ON` for data safety
- **Behavior**: Updates cache tables, indexes already exist

### Visibility map after the massive sync

hafbe keeps its indexes and never calls `hive.app_restore_indexes()`, so HAF
queues no freeze for it: `request_tables_freeze()` queues one `'freeze'` vacuum
request (`VACUUM (FREEZE, ANALYZE)`, run by hived after the transaction commits)
for every table the massive sync writes except the `current_*` tables (VACUUM
FULLed during the sync) and the LIVE-only caches. `log_and_process_blocks()`
calls it on the first LIVE block, after `finalize_account_ops_count()` and the
balance tracker's finalization; `create_hafbe_indexes()` calls it too, for a sync
finished outside the main loop (CI) and from `prepare_live_switch()` (the second
request then finds most pages all-frozen). Both only while the context is not
forking yet. On a HAF without request kinds (before haf#360) it skips with a
NOTICE.

The insert-only and insert-mostly tables (`block_operations`, the `*_history`
tables, the `*_stats_by_day` tables, `wallet_stats_by_day`,
`account_ops_count`) are created with `autovacuum_vacuum_insert_scale_factor =
0.005` and `autovacuum_freeze_min_age = 0` (`account_ops_count` also with
`autovacuum_vacuum_scale_factor = 0.01`), so autovacuum keeps them all-visible
and frozen while live. Install only: an existing table keeps its reloptions.

**Stage detection:**
```sql
SELECT hive.get_current_stage_name('hafbe_app');  -- Returns 'MASSIVE_PROCESSING' or 'LIVE'
```

### Starting while hived replays (early block processing)

The install opts both contexts of the group (`hafbe_app` and the balance
tracker's `hafbe_bal`) in with `hive.app_context_set_early_block_processing`
(last block of `db/hafbe_app.sql`; skipped with a NOTICE on a HAF before haf#379).
When hived runs with `psql-massive-index-policy = keep-monotonic`,
`hive.app_next_iteration` then delivers irreversible blocks while hived still
replays, with HAF's `defer` core indexes missing. With the default `drop-all`
policy nothing changes.

- **Block processing reads only `keep` indexes**: every `process_*` function
  selects operations by `block_num` plus an operation-id range (`pk_hive_operations`
  / `hive_operations_block_num_id_idx`), transactions by `block_num`
  (`hive_transactions_block_num_trx_in_block_idx`), and blocks by `num` range
  (`pk_hive_blocks`; the per-producer stats group the range by
  `producer_account_id`, they never look a producer up). Nothing reads by
  `trx_hash`, by operation type without a block range, or through an expression
  index on operation bodies. Account names are resolved through `accounts_view`
  (`hafd.accounts` indexes: still `defer` on HAF develop 78c84a95; haf#381 moves
  them to `keep`, hafbe does not wait for them).
- **`hafd.account_operations`** is read only by `finalize_account_ops_count()`, in
  `prepare_live_switch()` (only once `haf_tables_restored()` holds for it and the
  `accounts_view`, a non-blocking `hive.are_core_indexes_created()` per table) or at the first
  LIVE block (and from `create_hafbe_indexes()`). It calls
  `hive.wait_for_core_indexes(<group>, 'hafd.account_operations', NULL, '6 hours')`
  first: hived rebuilds that table with `CLUSTER` when the replay ends.
  `log_and_process_blocks()` calls it first in that transaction, before the
  balance tracker's finalization writes anything.
  `process_account_ops_count()` does nothing until the context is forking or
  `fill_account_ops_count_ahead()` filled the table, and reads `operations_view`
  by block range after it.
- **The massive sync cannot end early**: the stage comes from
  `hive.app_next_iteration`, which compares the context's block with
  `hive.get_estimated_hive_head_block()` (the real chain head), not with hived's
  irreversible head, so the group stays in `MASSIVE_PROCESSING` while hived
  replays. Everything that ends the massive sync runs near the chain head,
  whether or not HAF is ready: see "Switch to LIVE" below.
- **Test**: `tests/early_block_processing/run_test.sh` (see `tests.md`).

### Switch to LIVE

The work that ends the massive sync is split so that no transaction runs long:
a long one delays going live and holds back the xmin horizon of the whole
database (32 min and more on mainnet).

- **While hafbe waits for HAF**: never inside a block range's transaction (a range reads
  HAF's tables, and a step would keep those locks for its whole duration: on 12-07 a
  range that ran the rollup backfill held `hafd.transactions` for over an hour and
  blocked HAF's restore of its primary key, #240). `prepare_live_switch_idle()` calls
  `prepare_live_switch()` with the context's block while there is no range:
  `main()` when `hive.app_next_iteration()` delivers none (committed by the next call), and,
  under `haf_app_driver.py`, which calls nothing between ranges, `process_blocks.sh`'s
  `live_switch_prep` loop beside the driver (every 30 s, at once after a step, one `psql`
  transaction per step, `application_name=block_explorer_live_switch_prep`; it ends when
  `hafbe_app` is forking or the driver is gone, and logs its server messages with a
  `live_switch_prep:` prefix as they arrive, so a step's start line shows while it runs).
  After a replay hafbe reaches HAF's replay head and gets no
  block through HAF's whole index phase (about 2 h on mainnet), so this is where the steps
  run. `prepare_live_switch_idle()` starts no step once `hafbe_app` is forking, once HAF is
  ready (`hive.is_instance_ready()`) with no step left that keeps the contexts non-forking
  (`live_switch_steps_left()`, see "After HAF is ready" below), or unless it has processed
  `hive.app_get_irreversible_block()`. A step and a block range never
  overlap, and an iteration never waits behind a step for HAF's rows (#242): the step takes
  the transaction advisory lock `live_switch_step_lock_key()` (nothing if a range holds it),
  then checks the group's `hafd.contexts` rows `FOR NO KEY UPDATE SKIP LOCKED` (after
  `hive.app_enter_contexts_gate()`) in a subtransaction it rolls back, so it holds neither
  them nor HAF's gate while it runs (an iteration in flight has them locked: nothing then).
  Every range's transaction starts with `wait_for_live_switch_step()`, which takes the same
  lock to its commit and, if a step holds it, logs that step's pid and age and waits for its
  commit (`[LIVE SWITCH] block range waits for the step ...`, then `waited N s`). In the
  driver's parallel balance tracker mode the groups start before that wait; the balance
  tracker's own lock on `period_rollups_backfilled` orders them with a finalize chunk. Once the block is
  within 100,000 blocks of `hive.get_estimated_hive_head_block()` (`is_near_head()`), it does one step per call
  (`prepare_live_switch_step()`), each committed on its own, logged at its start and with
  its duration, the size of the schema it writes and the step's change of it, and
  whether HAF was ready:
  `fill_account_ops_count_ahead(last_block)`, then `create_hafbe_indexes()`, then the
  balance tracker's `finalize_massive_sync_before_forking_step()`, one chunk per call:
  the key-order rewrite of `account_balance_history`, then of
  `account_savings_history` (each staged by page range into key-range partitions,
  truncated, copied back one key range per call, then the rows inserted meanwhile
  appended), the balance rollups one account range per call, the savings
  ones, then the freeze request and marker (chunk size
  `custom.btracker_rollup_backfill_chunk_rows`, default 10M history rows). The rewrite
  is chunked only while the balance tracker context is non-forking, which hafbe keeps it
  until these steps are done; in a forking context the balance tracker `CLUSTER`s the
  table in one call. The monolithic call below logs a `WARNING` that a range arriving
  meanwhile waits for it. Each call is logged under the phase it runs and, for a
  rollup chunk, the account it starts after; for a rewrite chunk, its stage
  (`prepare`, `stage from page N of M`, `truncate`, `copy back key range N of M`,
  `finish`) (`finalize_step_name()`, from the balance
  tracker's `period_rollups_backfill_progress`); done once its
  `period_rollups_maintained()`, which only the last chunk turns true. A balance tracker
  without the step function gets its monolithic `finalize_massive_sync_before_forking()`
  in one call instead. Then its
  `finalize_massive_sync_restore_indexes()` (done once its `isIndexesCreated()`; the
  context stays non-forking), then `create_rowid_indexes()`: the `hive_rowid`
  indexes of the registered tables of `hafbe_app` and the balance tracker context,
  largest first (`pg_total_relation_size`), through HAF's
  `hive.app_create_rowid_index()`, as many per iteration as start within
  `__rowid_budget` (60 s, beside `__distance` in `prepare_live_switch()`; at least
  one), until every one has a valid index (`hive.get_rowid_index_name()`,
  `pg_index.indisvalid`). It logs each index and then how many are left. The later
  massive ranges keep all of it current
  (`process_account_ops_count()` adds them, the indexes are maintained, the balance
  tracker upserts its rollups per batch). The balance tracker steps are looked up
  in `<btracker context>.` with `to_regproc`: a balance tracker without
  `finalize_massive_sync_restore_indexes` leaves them to the first LIVE block.
  They are `SECURITY DEFINER`, executable by `btracker_owner`, of which
  `hafbe_owner` is a member. Their locks would send a range processed later in the
  same transaction to the balance tracker's serial path; none is, as they run after
  the iteration's range. The rowid index step is looked up with `to_regprocedure`:
  a HAF without `hive.app_create_rowid_index` (hive/haf#625), or the lite schema,
  leaves the indexes to `hive.app_context_set_forking()`. It skips contexts whose
  owner the caller (`hafbe_owner`, a member of `btracker_owner`) cannot act as.
  A step runs only while it holds no lock HAF's index phase still needs
  (`haf_tables_restored(<what it reads>)`): every `hafd` table it reads, directly or
  through a view (resolved through `pg_rewrite`/`pg_depend`), and every `hafd` table
  the transaction has locked before it (`pg_locks` of the backend: the caller's checks
  read `hafd.blocks`, `hafd.hive_state`, `hafd.contexts`) must have its core indexes
  and PK/UNIQUE constraints restored (`haf_core_indexes_created()`,
  `hive.are_core_indexes_created()`; on a HAF without it, `hive.is_instance_ready()`):
  restoring a primary key takes an `ACCESS EXCLUSIVE` lock, which a step's read would
  hold off until it commits. A step that cannot run yet does not wait: the call goes
  on with the later steps and the step runs in a later call. The fill (and
  `create_hafbe_indexes()` after it) reads `hafd.account_operations` and the
  `accounts_view` (`hafd.accounts`); the balance tracker's backfill joins its
  `blocks_view` (`hafd.blocks`); the other steps read only app tables.
  So in the index phase the balance tracker steps and the rowid indexes come first.
  The balance tracker's backfill is one statement series in its function and runs
  as one transaction (25+ min on mainnet); chunking it needs a balance tracker change.
  `create_hafbe_indexes()` registers the comment search indexes only once
  `hive.is_instance_ready()`, so that the index phase does not build them; the first
  LIVE block registers them otherwise.
- **After HAF is ready, while steps are left** (#243): `live_switch_steps_left()` is true
  while `prepare_live_switch_step()` has any step left, whether or not it can run now
  (the fill, hafbe's indexes, the balance tracker's finalize chunks and index restore,
  a registered table without a rowid index, `tables_without_rowid_index()`). A LIVE range
  of the still non-forking contexts is then not the first LIVE block: HAF gives a
  non-forking context near the head only irreversible blocks, and `log_and_process_blocks()`
  processes the range as a massive one (`btracker_massive_processing()` and
  `hafbe_app.massive_processing()`, logged as `[LIVE SWITCH] block range <a, b> before LIVE:
  steps left, processed as massive, not forking yet`). It does not call
  `btracker_process_blocks()`, which on a non-forking LIVE range with HAF ready would run the
  balance tracker's whole `finalize_massive_sync()` in the range. Between those ranges
  `prepare_live_switch_idle()` keeps running the steps (one committed step per call, the
  same advisory lock), each time hafbe has caught up with HAF's irreversible block. The
  range that finds the last step committed (checked after `wait_for_live_switch_step()`)
  is the first LIVE block, which then only switches to forking. A step that keeps failing
  keeps the contexts non-forking, still processing irreversible blocks. Exception: a balance
  tracker with `finalize_massive_sync_restore_indexes` but without
  `finalize_massive_sync_before_forking_step` has only the monolithic call;
  `live_switch_steps_left()` is false while that is left, so no step starts once HAF is
  ready and the first LIVE block runs it with the `WARNING`, as before.
- **First LIVE block** (the context not forking, no step left), in one transaction:
  `finalize_account_ops_count()` (no-op when done), the balance tracker's
  `finalize_massive_sync_before_forking()` (a `WARNING` naming the phase it starts from when
  the steps before LIVE left part of it), `request_tables_freeze()`,
  `hive.app_context_set_forking()` (HAF builds the `hive_rowid` index of every
  registered table of both contexts that has no valid one yet; on an older HAF,
  all of them, with a plain `CREATE INDEX`), `register_comment_search_indexes()`, then
  `btracker_process_blocks()` (the balance tracker restores its indexes there),
  `process_blocks()` (`create_hafbe_indexes()` when not done) and the state
  providers. Each step logs a `[LIVE SWITCH] <step>: <seconds> s` NOTICE; the
  steps of `prepare_live_switch()` log the same prefix.
- After the rowid index steps, `hive.app_context_set_forking()` only checks that
  each index exists. After the balance tracker steps,
  its `finalize_massive_sync_before_forking()` and the `finalize_massive_sync()` in
  `btracker_process_blocks()` only check their markers (the latter still switches
  the context to forking, already done by then).

### HAF table indexes (`hafd.operations`, `hafd.blocks`)

`register_haf_indexes()` registers `uq_blocks_hash` and, when
`app_status.blocksearch_indexes` is set, the block search indexes, with
`hive.app_register_index_dependency`. hived builds them; when it registers decides how:

- **Install, HAF not ready** (`install_app.sh` calls
  `register_haf_indexes_before_index_phase()`, which registers only while
  `hive.is_instance_ready()` is false): hived's index phase (`hive.restore_indexes`
  at the end of its replay) builds every `missing` index of the table, these
  included, with a plain `CREATE INDEX`. Early-start apps keep processing blocks
  meanwhile (they read only `keep` indexes).
- **Install onto a ready HAF**: nothing at install. `create_hafbe_indexes()`
  registers them at hafbe's first LIVE iteration and hived's
  `poll_and_create_indexes()` builds them with `CREATE INDEX CONCURRENTLY`, whose
  long builds (expression/partial indexes) hold back the xmin horizon of every
  other app until they finish.

`create_hafbe_indexes()` always calls `register_haf_indexes()`; re-registering is a
no-op.

The three `hive_operations_comment_search_*` indexes (35, 6.3 and 4.9 GB on mainnet,
over an hour each) are registered only by `register_comment_search_indexes()`, which
only `create_hafbe_indexes()` calls, never the install: in HAF's index phase they
were its critical path. hived's poller builds them with `CREATE INDEX CONCURRENTLY`
after HAF is live (deferred while any context finalizes its sync;
`hive.missing_index_builds` shows them waiting). Until they exist,
`get_comment_operations` / `get_comment_permlinks` fail in
`validate_comment_search_indexes()` with a "not created yet ... retry later" error.
A database that registered them at install with an older hafbe keeps that
registration; one where they exist is left as is. `isIndexesCreated()` probes a hafbe_app index, never one of these, so the
LIVE gate does not depend on when they were built. Nothing in block processing
reads them (see the bullets above), so their presence during the massive sync does
not change its plans. An install that lands while `hive.restore_indexes` is already
past `hafd.operations` leaves them to the poller.

A freshly synced test database must have them before the comment patterns run:
CI's `wait-for-haf-be-startup.sh` (step 4), after `create_hafbe_indexes()` and
`hive.app_restore_indexes('hafbe_app')`, waits while an index build runs on
`hafd.operations` (hived's poller) and, when none has run for two 20-second polls,
builds the ones still missing with their registered commands (`REINDEX` for an
invalid one an interrupted concurrent build left), failing after 60 minutes with
their names and statuses. `.aidev/run-checks.sh`'s `sync` step fails naming any that
`app_restore_indexes` did not build (no hived polls its clone).

## Processing Functions Inventory

All processing functions are in `db/process_*.sql` files.

| Function | File | Purpose |
|----------|------|---------|
| `process_blocks()` | `hafbe_app.sql` | Dispatcher - routes to massive or single processing |
| `massive_processing()` | `hafbe_app.sql` | Processes block ranges during bulk sync |
| `single_processing()` | `single_processing.sql` | Processes individual blocks in live mode (installed after the `process_*.sql` files it calls) |
| `process_account_stats()` | `process_account_stats.sql` | Account creation, recovery, voting rights |
| `process_account_ops_count()` | `process_account_ops_count.sql` | Operation count per account (forking context only; `finalize_account_ops_count()` fills it at the end of massive sync) |
| `process_block_operations()` | `process_block_operations.sql` | Op counts per block + daily/monthly per-op-type rollups (single scan, three sinks). The counts come from `count_ops_in_range()`: a multi-block batch HAF's operation stage covers (hive/haf#561, `haf_staged_operations()` attaches it as `hafbe_app`; NULL without `hive.app_attach_staged_operations`, when `hive.operation_stage_op_types()` lacks any type of `hafd.operation_types`, or when the range is not staged; also NULL, with a NOTICE, when the attach raises `cache lookup failed for relation`, any other internal error is re-raised) is counted from the stage, any other range from `operations_view`. After counting it drops `pg_temp.staged_operations_hafbe_app` (the attach's view), so HAF's chunk release cannot drop it under the next batch's attach; the chunk locks stay until the transaction ends. Never another app's temp tables (btracker's `_btracker_ops_batch` holds only its own types) |
| `process_transaction_stats()` | `process_transaction_stats.sql` | Daily/monthly transaction aggregations |
| `process_witness_stats()` | `process_witness_stats.sql` | Witness properties and metadata |
| `process_witness_votes()` | `process_witness_votes.sql` | Witness votes and proxy assignments |
| `process_witness_votes_cache(_block)` | `process_witness_votes.sql` | Witness vote cache refresh per LIVE block: incremental, or the full recompute when the block can change what the caches track or is not the successor of the last refreshed block |
| `process_witness_votes_cache()` | `process_witness_votes.sql` | Full recompute of the witness vote caches (first LIVE entry, CI, mock setup) |
| `process_proposals()` | `process_proposals.sql` | UNIFIED processor for ALL proposal ops — create (paired with virtual proposal_fee for id capture) / update / remove / pay / update_proposal_votes / declined_voting_rights / expired_account. Uses an explicit FOR loop (not CTE+CASE) because operation ordering is safety-critical: remove-then-vote sequences in the same batch must not insert votes after the cascade. `process_proposal_vote_op` only records votes for proposals that currently exist and are not removed — mirroring hived's `update_proposal_votes_evaluator`, which `continue`s past missing/removed proposal_ids. Pre-HF28 the chain accepted (and silently dropped) votes for nonexistent proposals; replaying them without this guard tripped the `current_proposal_votes -> current_proposals` FK and crashed block processing. |
| `process_witness_votes_change_by_cause(_block)` | `process_witness_votes_change_by_cause.sql` | Each witness's vote change by cause, today and 7 days (LIVE only, every 100 blocks; `()` refreshes for the context's block: CI's sync) |
| `process_proposal_vote_stats_cache()` | `process_proposal_vote_stats_cache.sql` | Stake-weighted proposal vote totals (LIVE only; mirrors witness cache pattern, runs after `process_witness_votes_cache` so account_vest_stats_cache is fresh) |

### Processing Order

Each block range calls processors in this order:
1. `process_account_stats()` - Account parameters
   - `process_account_ops_count()` - Operation count per account
2. `process_block_operations()` - Op counts per block + per-day/month per-op-type rollups
3. `process_transaction_stats()` - Transaction aggregations
4. `process_witness_stats()` - Witness metadata
5. `process_witness_votes()` - Vote and proxy state
6. `process_proposals()` - All proposal ops in one row-by-row processor: create/update/remove/pay + update_proposal_votes + decline/expired cleanup

In LIVE mode, cache refreshes run after the processors (in this order):
- `process_witness_votes_cache(_block)` - updates `account_vest_stats_cache` + witness vote caches from the block's impacted accounts, or recomputes them in full (see [witness_votes.md](processing/witness_votes.md#cache-processing-live-only))
- `process_proposal_vote_stats_cache()` - same for `proposal_vote_stats_cache` (depends on the fresh `account_vest_stats_cache`)
- `process_witness_votes_change_by_cause(_block)` - every 100th block (and when it has no state or a fork reverted it): `witness_votes_change_by_cause`, two set-based passes (today, 7d), off the per-block path of the witness caches (see [witness_votes_change_by_cause.md](processing/witness_votes_change_by_cause.md))

### Why process_proposals uses a FOR LOOP instead of CTE+CASE

Most processors (e.g. `process_witness_votes`) dispatch per-op handlers via a
`WITH ... SELECT CASE` pattern where the planner evaluates the CASE expressions
in ORDER BY id sequence. PostgreSQL does not formally guarantee that
side-effecting functions in a SELECT list fire in ORDER BY order — it works in
practice but is a planner assumption, not a spec guarantee.

For proposal processing the ordering invariant is safety-critical: a
remove-then-vote sequence arriving in the same MASSIVE batch must not insert a
vote row after the remove cascade has already deleted the proposal's votes.
An explicit PL/pgSQL `FOR` loop iterates in the cursor's `ORDER BY id` sequence
by definition, so the guarantee is structural rather than planner-dependent.
`process_witness_votes` keeps the CTE+CASE pattern (accepted assumption already
in production); `process_proposals` uses the loop where the stakes are higher.

## Submodule Processing

HAFBE delegates some processing to integrated submodules:

### Balance Tracker (btracker)
- **Called via**: `btracker_process_blocks()` in `log_and_process_blocks()`
- **Purpose**: Account balances (HIVE, HBD, VESTS, savings, delegations)
- **Schema**: `hafbe_bal`
- **Finalization**: while hafbe waits for HAF, and after HAF is ready between non-forking
  ranges that `log_and_process_blocks()` processes through `btracker_massive_processing()`,
  `prepare_live_switch()` runs btracker's
  `finalize_massive_sync_before_forking_step()` chunks and then
  `finalize_massive_sync_restore_indexes()`, one per transaction (see "Switch to LIVE"); else, on the first LIVE block, `log_and_process_blocks()` calls
  btracker's `finalize_massive_sync_before_forking()` before switching both
  contexts to forking. Besides backfilling the rollups, it sets the history
  tables back to LOGGED and queues one `'freeze'` vacuum request
  (`VACUUM (FREEZE, ANALYZE)`) per history table, or none with a NOTICE on a HAF
  without request kinds. The tables' insert-only autovacuum reloptions are set
  at install
- **Docs**: `submodules/btracker/scripts/claude/`

### Reputation Tracker (reptracker)
- **Integration**: Separate HAF app with own processing loop
- **Purpose**: Account reputation scores from votes
- **Schema**: `reptracker_app`
- **Docs**: `submodules/reptracker/scripts/claude/`

### HAfAH (hafah)
- **Integration**: Uses HAF state providers, no custom processing
- **Purpose**: Account operation history
- **Docs**: `submodules/hafah/CLAUDE.md` (basic documentation only - no modular docs)

## Control Functions

Located in `db/hafbe_app.sql`:

| Function | Purpose |
|----------|---------|
| `allowProcessing()` | Enable processing (called at startup) |
| `stopProcessing()` | Signal graceful shutdown |
| `continueProcessing()` | Check if should continue (polled in loop) |

**Graceful shutdown:**
```sql
-- From another session:
SELECT hafbe_app.stopProcessing();
COMMIT;  -- Must commit for change to be visible
```

## Detailed Documentation

For implementation details of each processor:

| Processor | Documentation |
|-----------|---------------|
| Account Stats | [processing/accounts.md](processing/accounts.md) |
| Witness Stats | [processing/witnesses.md](processing/witnesses.md) |
| Witness Votes | [processing/witness_votes.md](processing/witness_votes.md) |
| Witness Vote Change by Cause | [processing/witness_votes_change_by_cause.md](processing/witness_votes_change_by_cause.md) |
| Block Operations | [processing/blocks.md](processing/blocks.md) |
| Transaction Stats | [processing/transactions.md](processing/transactions.md) |

## Key Tables

### Core Processing Tables
| Table | Populated By | Purpose |
|-------|--------------|---------|
| `hafbe_app.account_parameters` | `process_account_stats()` | Account metadata |
| `hafbe_app.wallet_stats_by_day` | `process_account_stats()` | Accounts created per day |
| `hafbe_app.block_operations` | `process_block_operations()` | Op counts per block |
| `hafbe_app.transaction_stats_by_day` | `process_transaction_stats()` | Daily tx stats |
| `hafbe_app.transaction_stats_by_month` | `process_transaction_stats()` | Monthly tx stats |
| `hafbe_app.operation_type_stats_by_day` | `process_block_operations()` | Daily per-op-type counts |
| `hafbe_app.operation_type_stats_by_month` | `process_block_operations()` | Monthly per-op-type counts |
| `hafbe_app.current_witnesses` | `process_witness_stats()` | Witness properties |
| `hafbe_app.witness_votes_history` | `process_witness_votes()` | Vote change log |
| `hafbe_app.current_witness_votes` | `process_witness_votes()` | Active votes |
| `hafbe_app.account_proxies_history` | `process_witness_votes()` | Proxy change log |
| `hafbe_app.current_account_proxies` | `process_witness_votes()` | Active proxies |
| `hafbe_app.proposal_votes_history` | `process_proposals()` | Proposal vote change log (includes synthetic `approve=FALSE` rows from remove/decline cascades) |
| `hafbe_app.current_proposal_votes` | `process_proposals()` | Currently active proposal approvals |
| `hafbe_app.current_proposals` | `process_proposals()` | Proposal metadata mirror (create/update/remove); `paid_amount` column is a running total incremented by each `proposal_pay_operation` (no per-payment ledger: HAF's fork revert of `current_proposals` keeps the total exact) |

### Cache Tables (LIVE only)
| Table | Purpose |
|-------|---------|
| `hafbe_app.account_vest_stats_cache` | Vesting power per account — current voters/proxies/proposal voters, **plus** anyone with a witness vote event in the daily-change window (issue #142) |
| `hafbe_app.witness_votes_cache` | Total votes per witness |
| `hafbe_app.witness_rank_cache` | Witness rankings |
| `hafbe_app.witness_votes_change_cache` | Vote changes since 00:00 UTC |
| `hafbe_app.proposal_vote_stats_cache` | Stake-weighted proposal totals + voters_num |
| `hafbe_app.witness_votes_change_by_cause` | Witness vote change by cause, today and 7 days (+ `_state`: `as_of_block`; + `_start`: votes and `rank_start` at each window's start) |

## Expansion Rules

When adding a new processor:

1. Create the SQL file in `db/process_<name>.sql`
2. Add call to `massive_processing()` in `hafbe_app.sql` and to `single_processing()` in `single_processing.sql`
   (install_app.sh installs `single_processing.sql` after every `process_*.sql`, so an
   interrupted install never leaves it calling a function that does not exist yet)
3. Create documentation at `scripts/claude/processing/<name>.md`
4. Update this index with link and one-line description
5. Add any new tables to the Key Tables section

When a change retires a table that the previously installed processing code still
writes, drop it in a `db/` file that install_app.sh applies after the processing
functions (as `drop_proposal_payments.sql` does), not in `hafbe_app.sql`, and keep the
drop idempotent.

When modifying existing processors:

1. Update the corresponding `db/process_*.sql` file
2. Update detailed docs in `scripts/claude/processing/`
3. If adding new tables, register with `hive.app_register_table()`
