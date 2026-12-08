# HAF Block Explorer - Testing Guide

## Overview

HAFBE uses a multi-layered testing strategy to ensure API correctness, data integrity, and performance:

| Test Type | Purpose | When to Run |
|-----------|---------|-------------|
| **Regression** | Verify data matches hived snapshots | After processing changes |
| **Tavern** | Validate API response patterns | After endpoint changes |
| **Performance** | Measure endpoint throughput | Before releases |
| **Functional** | Test install/uninstall scripts | After script changes |
| **Mock** | Drive a synthetic block range through the real processor + endpoints | When you cannot wait for a HAF sync past the feature's launch block (e.g. DHF launch at block ~22.3M) |

## Quick Reference

### Run All Tests (CI does this)
```bash
# From project root, with synced database

# Regression tests
cd tests/regression && ./run_test.sh --host=localhost --type=all

# Tavern API tests (parallel)
cd tests/tavern/patterns-mainnet && pytest -n 8 .

# Performance tests
./tests/performance/run_performance_tests.sh --postgrest-host=localhost

# Functional tests
./tests/functional/test_scripts.sh --host=localhost
```

### Environment Variables

| Variable | Description | Default |
|----------|-------------|---------|
| `HAFBE_ADDRESS` | PostgREST host for Tavern tests | - |
| `HAFBE_PORT` | PostgREST port for Tavern tests | - |
| `POSTGRES_HOST` | PostgreSQL host | localhost |
| `POSTGRES_PORT` | PostgreSQL port | 5432 |
| `POSTGRES_USER` | PostgreSQL user | haf_admin |

## Test Categories

### Regression Tests
Compares HAFBE-computed account/witness data against hived node snapshots. Catches calculation errors and processing bugs.

**Key files:**
- `tests/regression/run_test.sh` - Main test runner
- `tests/regression/sql/02_compare.sql` - Comparison logic
- `tests/regression/accounts_dump.json.gz` - Expected account data
- `tests/regression/witnesses_dump.json.gz` - Expected witness data

[Detailed documentation](tests/regression.md)

### Tavern API Tests
YAML-based API pattern tests using pytest-tavern. Tests endpoint responses against expected patterns.

**Key files:**
- `tests/tavern/common.yaml` - Shared test configuration
- `tests/tavern/patterns-mainnet/` - Test cases organized by endpoint
- `tests/tavern/pytest.ini` - pytest markers configuration

[Detailed documentation](tests/tavern.md)

The `get_hbd_status/` mainnet suite has 13 Tavern requests covering granularities,
ranges, ordering, defaults, explicit nulls, and invalid inputs. Its `.pat.json`
files originate from the responses saved by CI job `3270133`. Positive patterns
have been adapted to the current response format: supply amounts are strings
and the numeric debt ratio is rounded to three decimal places.

The `get_hardforks/` and `get_hardfork_at_block/` suites (#145) check the 14 hardforks
of the 5M-block fixture (HF0 at block 1, HF1-HF13), era boundaries (block 1, the last
block before HF1, the HF1 activation block, HF7/HF8 an hour apart, the head block),
the 400 paths (0, negative, null, head + 1) and `Cache-Control`. Their patterns were
written from a synced node's `hafbe_app.applied_hardforks_view`, not saved from CI.

### Rewriter Tests
`tests/rewriter/` (pytest, CI job `rewriter-test`; AIDEV's `rewriter` step, run after
`tavern`) calls the public REST paths through the postgrest-rewriter and compares each
answer with a direct JSON POST to the function (`common.py`). It needs a synced
hafbe behind PostgREST and the rewriter in front of it: `REWRITER_URL`/`POSTGREST_URL`
(or `HAFBE_ADDRESS` with `REWRITER_PORT`/`HAFBE_PORT`).

- `test_operator_prefixed_values.py` - values starting with `not.`, `eq.`, `in.`, `like.`,
  `is.`, `fts.` in every TEXT argument, as path segment and query parameter; the
  block-search path-filter; `/accounts/not.blocktrades` gets hafbe's own "does not exist"
  error, `/accounts/blocktrades` its answer from before the rewriter's form POST
- `test_postgrest_parameters.py` - column filters (`/hardforks?hardfork_num=eq.2`, and beside
  function arguments), `select`, `order`, `limit`, `offset`; `endpoints/rpc_arguments.lua`
  against every `hafbe_endpoints` signature
- `test_head.py` - HEAD answers with the GET's status and no body, and a GET after it on
  the same keep-alive connection is read whole

### Early Block Processing Test
`tests/early_block_processing/run_test.sh` (CI job `regression-test`, as
`haf_admin`) sets `hafd.indexes_constraints` the way a keep-monotonic massive sync
leaves it, inside a transaction it rolls back. It checks that the hafbe_app group is
delivered blocks then and not with drop-all, that it needs both contexts opted in,
and that `finalize_account_ops_count()` waits for the `hafd.account_operations`
indexes. It needs a synced hafbe_app that is not forking yet. It skips (exit 0) on a
HAF without `massive_sync_class` (before haf#379), which includes AIDEV's shared HAF.

### Post-Sync Freeze Test
`tests/post_sync_freeze/run_test.sh` (CI job `regression-test`, as `haf_admin`)
checks the autovacuum reloptions the install gives hafbe's insert-only and
insert-mostly tables, and that `hafbe_app.request_tables_freeze()` queues a
`'freeze'` vacuum request for every table registered in the `hafbe_app` context
except the `current_*` ones, inside a transaction it rolls back. It skips (exit 0)
on a HAF without `hafd.vacuum_requests.kind` (before haf#360).

### Process-Blocks Loop Selection Test
`tests/process_blocks_selection/run_test.sh` (CI job `process-blocks-selection-test`,
as `haf_admin`; AIDEV's `selection` step, run after `tavern`) needs hafbe installed
and registered. With stubs for `haf_app_driver.py` and `run_with_reconnect.sh` first on
PATH it checks which loop `scripts/process_blocks.sh` picks in each registry state
(registered as `haf_block_explorer`, entry procedure NULL or renamed away, left under the
old name `hafbe_app`, context owned by another app, not registered, database down once,
unreachable, query error), and that `BTRACKER_SYNC_PARALLELISM` unset, 1, `abc` or 0 runs the
serial driver (a WARNING for the last two) while 4 adds
`--process-python=btracker_parallel:process_blocks`, exports `BTRACKER_SCHEMA` and the value,
and lets `import btracker_parallel` succeed; then it runs the real legacy `main()` through the script and stops
it with SIGTERM; only lines starting `ERROR:` (optionally `psql:<src>: `), less the
cancel that stops it, fail that case. It then terminates the leftover `block_explorer_block_processing`
backends of its own database only: other clones of a shared HAF run their syncs under that name. It re-runs `install_app.sh --only-hafbe` over an old-name `hafbe_app` row
(must fail naming the remedy and leave the row) and over a paused `haf_block_explorer` row
(must succeed and keep `paused`), and on a HAF with `hive._app_broken_reason` (haf#454) or
`hive._missing_app_process_procedure` (haf#403) checks that
`hive.acquire_app_block_processor_locks` refuses `haf_block_explorer`, naming the missing
`hafbe_app.process_blocks( hive.blocks_range )` and "reinstall the application", when the
entry procedure is gone (SKIP, naming both, on a HAF with neither). When `--user` may rename HAF's
objects it hides `hive.acquire_app_block_processor_locks` (legacy `main()` must still
start) and `hafd.applications` (`install_app.sh --only-hafbe` must warn and complete; the
script must pick the legacy loop); otherwise those cases print SKIP (AIDEV's shared-HAF
consumer). It restores the registry on exit.

### Image Driver Options Test
`tests/image_driver_options/run_test.sh IMAGE` (CI job `image-driver-options-test`, right
after `docker-setup-docker-image-build`, on `$CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA`) runs
the image's own `haf_app_driver.py --help` (from the psql base, `Dockerfile`'s
`PSQL_CLIENT_VERSION`) and fails unless it lists every `--option=` that
`scripts/process_blocks.sh` puts on the driver's command line (the `exec haf_app_driver.py`
line and the `*_arg=(--…)` arrays it expands). The selection test above stubs the driver,
so this is the only check of the shipped one; a base older than common-ci-configuration
`3839feb0` lacks `--process-python` and fails it. Needs docker, no database.

### Witness Vote Cache Test
`tests/witness_votes_cache/run_test.sh` (CI job `regression-test`, as `haf_admin`;
AIDEV's `regression` step as its `witness_votes_cache` case) drives
`hafbe_app.process_witness_votes_cache(_block)` through an ordinary block (asserting
it took the incremental path and moved a witness rank through a proxy's proxied
vests), a fork, a restart gap, a new witness, a voter's only proposal vote being
removed, a moved daily-change window (a stale `first_block_num` in the state row must
force the full recompute) and a block whose routed `fill_vesting_withdraw` is the only
operation naming a tracked account whose vests it moves, directly or as the proxy
ancestor of another account the block names (the incremental path must pick it up),
and after each compares all four witness caches and
`proposal_vote_stats_cache` row for row against a full recompute. For the fallback
cases it also checks that the incremental path alone would have left a difference.
When `witness_votes_change_cache` is empty (no vote event in the head's UTC day), it
adds a vote event of a proxy to the window first, and prints which it did. It first
checks `witness_votes_cache_window_start()` itself: a block shortly after 00:00 UTC
gets the first block of its UTC day in UTC and in `America/New_York`, the block
before it the previous day's. Then it pins the window to the head's for the rest of
the run, since the blocks it refreshes are older than the head.
The blocks are the synced chain's own (their operations decide which accounts each
names); the blocks' effects on balances and hafbe tables are simulated by writing
those tables, and a fork by reverting such a write, inside a transaction it rolls
back. A real `remove_proposal` operation is added to a block only when the role may
write `hafd.operations` (CI's `haf_admin`); AIDEV's `haf_shared_consumer` may not,
so there that part prints `SKIPPED` and the removal is checked through a block with
another full-recompute operation. Needs synced, filled caches and the balance
tracker schema (`--btracker-schema`, default `hafbe_bal`). It then runs
`compare_script_test.sh`, which commits a state row at the context's current block
and expects `scripts/compare_witness_votes_cache.sh` to report `match` (exit 0), then
`DIFFERS` (exit 1) after altering a `witness_votes_cache` row, then three `skipped`
checks with the state row one block behind and again one block ahead (a fork
reverted the context), which compare nothing (exit 2), checking
the `matched=… skipped=… differs=… errors=…` summary of each run; on exit it
recomputes the caches and restores the state row. The role must be a member of `hafbe_owner`.

### Witness Vote Change by Cause Test
`tests/witness_votes_change_by_cause/run_test.sh` (CI job `regression-test`, as `haf_admin`;
AIDEV's `regression` step as its `witness_votes_change_by_cause` case) picks 27 accounts no
vote, proxy or recent VESTS change of the synced chain touches and gives them a prior state and
a window of synthetic events. Votes, proxy sets and clears, expiries and declines go through
hafbe's parsers (`process_vote_op`, `process_proxy_ops`, `process_expired_accounts`) in hived's
operation order (a switch is `account_witness_proxy` then `proxy_cleared` of the old proxy; an
expiry or decline of a proxying account is `proxy_cleared` then the expiry); VESTS changes are
written to the balance tracker's `account_balance_history` / `current_account_balances` /
`account_withdraws`. It checks `hafbe_app.witness_votes_change_by_cause_of()` against
hand-derived values for four witnesses: votes cast and removed, a power-down after a vote in the
same window (counted once), producer and claimed rewards, claims through two- and four-level
chains (and none from five levels), a proxy set and cleared, a P→Q switch in the window, a switch
before the window followed by a clear in it, a set into a four-level chain, and, when the role may
write `hafd.operations` (CI's `haf_admin`), a matured power-up (`delayed_voting`), a proxy cascade,
expiries and declines of voters and of proxying accounts; otherwise those print `SKIPPED` and the
expected totals leave them out.

Then it reconciles every witness's total with the change of its votes, recomputed independently
from the same history (votes, proxies replayed row by row, balances and delayed VESTS before the
window's first block and after the head): the scenario's witnesses must match exactly; any other
witness may differ only where a documented approximation applies to an account whose weight
reached it (a proxy change of an account with proxiers or under a changed proxy, a power-down with
delayed VESTS, a VESTS change by an operation the breakdown does not read, which the 2016 chain is
full of), and the output counts and names them. It does so for the scenario's window, then after
`process_witness_votes_cache()` and a refresh over the whole chain for the stored 7d (and today,
the head's UTC day) windows. It requires every `total` row to be the sum of
its causes (a sanity check, true by construction; the reconciliation is the real check), the
7-day window to start at the first block of the last 7 days, the stored start votes and
`rank_start` to rank every current witness like `rank` (votes, voters, id) on its
`witness_votes_cache` values minus the window's total and net approvals, an unmoved witness's
`rank_start - rank` to be the moved witnesses that passed it (and at least one witness without
votes to have `rank_start = rank`), `rank_start` to stay put when the cache moves after the
refresh, and checks one witness's `votes_change_breakdown` JSON. The scenario's witnesses X, Y,
Z and W are added to `current_witnesses` for that.
Last, it makes `process_witness_votes_change_by_cause()` refresh with a 7-day window start that
sleeps past a 2 s statement timeout, then one that raises: both print a WARNING and leave the
breakdown, its start votes and its state as they were; then one that cancels its own backend
(`pg_cancel_backend`), which must be raised on. With no state row, it then counts the
attempts: none on the 99 blocks after the failed one, one 100 blocks after it; and with a state
row, none on a block of the stored today window and one when the stored window is another day's. It also checks
that `witness_votes_change_today_start()` equals `witness_votes_cache_window_start()` in UTC and
`America/New_York`. Everything is rolled back; the role must be a member of `hafbe_owner` (it
replaces that function inside the transaction).

### Staged Operations Test
`tests/staged_operations/run_test.sh` (CI job `regression-test`, as `haf_admin`; AIDEV's
`regression` step as its `staged_operations` case) checks `hafbe_app.count_ops_in_range` against
`operations_view` on the latest 1000 blocks hafbe_app processed: first with the installed HAF;
then, when that HAF lacks `hive.app_attach_staged_operations` (hive/haf#561), against a double of
it holding every operation of the range and the block on each side. A covered range must be
attached once as `hafbe_app`, give the same counts, and change when an operation is taken out of
the stage (it was read); a single block, a range the stage does not cover and a stage lacking an
operation type must give the counts of `operations_view` without reading the stage. The double
leaves a `pg_temp.staged_operations_<context>` view as HAF's attach does; no
`staged_operations_hafbe_app` view may remain after a count (checked with the installed HAF too).
An attach raising `cache lookup failed for relation` (XX000) must give the counts of
`operations_view`; one raising another internal error must be raised. Everything is
rolled back; the role must be able to create functions in schema `hive`.

### Comment Operations Plan Test
`tests/comment_operations_plan/run_test.sh` (CI job `regression-test`, as `haf_admin`; AIDEV's
`regression` step as its `comment_operations_plan` case) takes the queries of
`hafbe_backend.get_comment_operations` and `get_comment_operations_count` from their installed
bodies, prepares them with their plpgsql variables as parameters and EXPLAINs them (no ANALYZE)
with `plan_cache_mode = force_generic_plan`: each plan must read
`hive_operations_comment_search_permlink_author`. It fails when that index is not built. The 5M
CI data does not make the planner prefer the backward `pk_hive_operations` scan mainnet showed,
so it guards the partial-index predicate, not the `MATERIALIZED` CTE. Nothing is changed.

### Live Switch Test
`tests/live_switch/run_test.sh` (CI job `regression-test`, as `haf_admin`; AIDEV's `regression`
step as its `live_switch` case) runs, on the synced context before it goes LIVE (skipped once it
is forking), the account_ops_count part of the work `hafbe_app.prepare_live_switch()` moves out
of the first LIVE block: with the table emptied, `prepare_live_switch()` must do nothing far from
the chain head and `process_account_ops_count()` nothing before the fill; a
`fill_account_ops_count_ahead()` 10000 blocks before the context's block plus `process_account_ops_count()` over the rest must equal a fill at
the context's block for every account, and a second `finalize_account_ops_count()` must change
nothing. Then, with the balance tracker's `hafbe_bal` put back as its massive sync leaves it
(app indexes dropped with `hive.app_save_and_drop_indexes`, rollups and
`period_rollups_backfilled` emptied) and its `custom.btracker_rollup_backfill_chunk_rows` a third of
`account_balance_history`, `prepare_live_switch_step()` must run its
`finalize_massive_sync_before_forking_step()` one chunk per call, named by phase (both key-order
rewrites, two or more balance rollup chunks, the savings ones, the freeze), with
`period_rollups_maintained()` false until the last chunk; a balance rollup chunk rolled back (an
exception block) must leave the next step's name and no rollup row, and the next call redo it;
then its `finalize_massive_sync_restore_indexes()`, leaving the rollups backfilled, the indexes restored and both contexts non-forking,
and both balance tracker steps called again must change no rollup row. Then, on a HAF with
`hive.app_create_rowid_index`, a step with a zero rowid budget must build the `hive_rowid` index
of exactly one registered table of `hafbe_app` or `hafbe_bal`, the largest left, and a step with
an hour's budget all the rest in one call, largest first (sizes before the call, creation order by
index oid), then a further step nothing, both contexts still non-forking; on an older HAF it must do nothing. `log_and_process_blocks()` must call no step (no step inside a block range's transaction). Then
`prepare_live_switch_idle()`, with HAF's last irreversible block set to the context's and made the
estimated head (`hafd.hive_state`, `hafd.blocks.created_at`): with every step done it must do
nothing. Last, after a rollback to a savepoint taken before all of the above (so that the
transaction holds none of its locks), with hafbe (account_ops_count emptied, `account_proxies_history_source_op` dropped) and
`hafbe_bal` put back as the massive sync leaves them and HAF in its index phase (every core index
`missing` but `hafd.blocks`', comment search registrations deleted) it must do nothing far from the
head, and near it, one step per call, the balance tracker's finalize chunks and index restore then only rowid index steps;
once the `hafd.account_operations` indexes are `created`, still nothing (the fill reads
`hafd.accounts` too), and once those of `hafd.accounts` are, the fill then `create_hafbe_indexes()`,
without registering the comment search indexes, which `create_hafbe_indexes()` registers once HAF
is ready; the transaction must then hold no lock on a `hafd` table whose core indexes are not `created`
(`pg_locks`). Meanwhile `run_test.sh` keeps a session reading `hafd.transactions` (`ACCESS SHARE`)
and another with an `ACCESS EXCLUSIVE` request on it pending behind the first, as HAF's restore of
its primary key behind a block range: with `lock_timeout` 60 s a step that read the table would
fail, and the request must be blocked by the reader only (`pg_blocking_pids`), after which the test
cancels it (skipped when the role may not lock the table so). This part is skipped with a NOTICE
when the role may not update those `hafd` tables. It logs each step's duration. Everything is rolled back; the role must be able to update
`hafd` tables (`haf_admin`) and be a member of `hafbe_owner` (which is a member of `btracker_owner`). The switch itself (`hive.app_context_set_forking`) needs a HAF at the chain head and
is not run here: its steps' durations are the `[LIVE SWITCH]` NOTICEs of the block processor.
Then `run_test.sh` checks a step against a block range in two sessions: `step_session.sql`
(`application_name=live_switch_test_step`, skipped on a forking context or a role that may not
update the faked `hafd` tables) replaces `prepare_live_switch_step()` in its transaction with one
that sleeps `STEP_SECONDS` (10), makes hafbe's block HAF's irreversible one and the estimated head,
and calls `prepare_live_switch_idle()`: with HAF ready and `live_switch_steps_left()` replaced with
false it must do no step, and in HAF's index phase the sleeping one. While it sleeps `range_session.sql` takes HAF's contexts gate and the group's
`hafd.contexts` rows as `hive.app_next_iteration()` does (`lock_timeout` 2 s: the step must hold
neither), then `wait_for_live_switch_step()` must return only once the step session has left its
sleep, and within `STEP_SECONDS`. Everything is rolled back.
Last, `deferred_forking.sql` (skipped on a forking context, or when the role may not update the
faked `hafd` tables nor replace `hive.app_context_set_forking` and `hive.app_state_providers_update`)
fakes HAF ready, hafbe caught up with its irreversible block near the head and both contexts in the
`live` stage, replaces the steps and `live_switch_steps_left()` with two counted fake steps, and the
processing functions, the state providers and the first LIVE block's finalize calls with recorders
(the switch replaced by one that sets `hafd.contexts.is_forking`). Alternating
`log_and_process_blocks()` (ranges past hafbe's block) and `prepare_live_switch_idle()`: both
ranges before the last step must go through `btracker_massive_processing()` and
`hafbe_app.massive_processing()` and leave the contexts non-forking, the idle calls must do one
step each and then nothing, and only the range after the last step may switch to forking, through
the LIVE paths (`btracker_process_blocks()`, `process_blocks()`); the range after it must not switch
again. `live_switch.sql` also checks that the real `live_switch_steps_left()` is false with every
step done and true as the massive sync leaves hafbe and the balance tracker. Everything is rolled
back.

### Performance Tests
JMeter-based load testing to measure endpoint throughput and identify bottlenecks.

**Key files:**
- `tests/performance/endpoints.jmx` - JMeter test plan
- `tests/performance/run_performance_tests.sh` - Test runner
- `tests/performance/generate_db.py` - Test data generator

[Detailed documentation](tests/performance.md)

### Functional Tests
Verifies install/uninstall scripts work correctly.

**Key files:**
- `tests/functional/test_scripts.sh` - Script test runner

[Detailed documentation](tests/functional.md)

### Mock Tests
Drives a synthetic block range (currently 91000001..91000006) through the
real `hafbe_app.main` pipeline + endpoints, then asserts a fixed expected
state. Used for features whose ops only appear on mainnet past a launch
block that a partial-sync HAF has not yet processed (e.g. DHF / proposals
launched at block ~22.3M).

Three-step workflow (mirrors `submodules/btracker/tests/mocks`):

```bash
# 1. Load fixtures + rewind hafbe_app / hafbe_bal / l2 contexts
./tests/mocks/install_mock_data.sh --host=localhost --user=haf_admin

# 2. Run the regular block processor against the mock range
./scripts/process_blocks.sh --host=localhost --stop-at-block=91000006

# 3. Refresh caches + deterministic seed (setup only, no assertions)
./scripts/prepare_mock_cache.sh --host=localhost --user=haf_admin

# 4. Assert behavior through the REST API
cd tests/tavern/patterns-mock && pytest get_proposal_votes_history/
```

Assumes a fresh HAFBE+btracker install. To re-run, fully uninstall both
apps then reinstall — see `tests/mocks/README.md` for the reset procedure.

**Key files:**
- `tests/mocks/install_mock_data.sh` - Loads fixtures, rewinds contexts
- `scripts/prepare_mock_cache.sh` - Refreshes LIVE caches + seeds deterministic initminer vests (setup for the Tavern suite; not a test)
- `tests/mocks/fixtures/` - Mock block headers + operation bodies
- `tests/mocks/README.md` - Full documentation

Mock behavior is asserted through the public REST interface by the Tavern
mock suite below — there is no separate SQL verifier. DB-internal invariants
(physical table layout, cache membership, row counts) belong in a
dedicated DB integration-test suite if ever needed, not alongside the API tests.

**Tavern HTTP tests against mock data** (`tests/tavern/patterns-mock/`):
57 HTTP-level Tavern cases that run in CI against the mock cache (via `pattern-test-with-mock-data` job), each with a matching `.pat.json` response pattern. AIDEV's gate builds the same mock data on its clone of the shared HAF and runs them in `.aidev/run-checks.sh`'s `tavern-mock` step, which reports SKIP while the shared HAF does not grant the writes the mock fill needs (`.aidev/README.md`). Organised by endpoint:
- `get_proposals/` — 19 positive (status×5, sort×8, pagination) + 5 negative
- `get_proposal_votes/` — 11 positive + 5 negative
- `get_proposal_votes_history/` — 12 positive + 3 negative (`filter_voter_*` pin the cache-hit and expired-view fallback stake branches; `tie_break_*` pin the same-block vote/un-vote ordering at the `page-size=1` pagination boundary; `proxied_voter` pins proxy zeroing)
- `get_witness/` — 1 positive (`daily_change_lost_vote` pins the witness daily-change fix of issue #142; it lives here because the mock dataset puts its blocks before the head on the previous UTC day, so the window is the head block alone and the approve and the un-vote fall on either side of it. Its `votes_change_breakdown` is the 5M sync's seed, equal to `patterns-mainnet/get_witness/gtg`'s: HAF stages the mock range against a wall-clock head estimate, so it runs in MASSIVE_PROCESSING and the LIVE-only refresh never runs)
- `get_operation_type_statistics/` — 1 positive (`daily_no_range` pins the 1-year default window of issue #139; it lives here because it is the ONLY suite that can reach it — patterns-mainnet is pinned to block_log_5m, ~176 days, shorter than the window, so no fixture there can tell the clamp firing from it not firing)

All patterns use `compare_rest_response_with_pattern` against `.pat.json` files. Add tests here whenever a behaviour is unreachable from the mainnet dataset — mock data, not only proposals.

## CI/CD Integration

Tests run in GitLab CI pipeline (`.gitlab-ci.yml`):

```
detect → lint → build → sync → test → publish
                               ↑
                         Tests run here
```

### CI Test Jobs

| Job | Test Type | Artifacts |
|-----|-----------|-----------|
| `regression-test` | Regression | `regression_test.log` |
| `pattern-test` | Tavern (mainnet patterns) | JUnit XML report |
| `pattern-test-with-mock-data` | Tavern (mock patterns) | JUnit XML report |
| `rewriter-test` | Rewriter (`tests/rewriter`, through the pipeline's postgrest-rewriter image) | JUnit XML report |
| `performance-test` | Performance | HTML report, JUnit XML |
| `setup-scripts-test` | Functional | - |
| `image-driver-options-test` | The built image's `haf_app_driver.py` accepts `process_blocks.sh`'s options | - |

The Python API client (`hiveio-hafbe-api`, import package `hiveio_hafbe_api`) has no project in this repository: the jobs `generate_python_api_client`, `build_python_api_client_wheel`, `test_python_api_wheel` and `deploy_python_api_packages_to_gitlab` extend the `.python_api_package_*` jobs of hive/wax-spec-generator's `templates/python_api_package.gitlab-ci.yml` (included at `ref: main`), which pins the generator and its runtime package (import package `hiveio_api_client`) and generates the pyproject (versioned by this repository's tags). `test_python_api_wheel` runs the template's check (all modules import, the version is neither the placeholder nor `dirty`, the wheel pulls no wallet library or hived API package) and then calls `/accounts/gtg` through the runtime's `AsyncRemoteHandle` against a public API node. Do not add a pyproject or lockfile for the client here: the client depends only on the template's runtime package, so Renovate opens no MRs here for wallet or hived API releases.

`pattern-test` runs against the 5M-block mainnet sync cache. `pattern-test-with-mock-data` runs against the `haf_hafbe_mock` cache prepared by `sync_with_mock_data` — it covers endpoints whose data only exists in the synthetic 91M block range (proposals, DHF votes).

### Pipeline Requirements

Tests require:
1. **HAF data**: Synced to 5M blocks (prepared by `prepare_haf_data` job)
2. **HAFBE schema**: Installed and synced (by `sync` job)
3. **PostgREST**: Running for API tests

CI pins the HAfAH dependency for `hafah-install` to the kept tag `pin-42768f6b`
together with its digest (HAfAH commit `42768f6b`). hive/hafah's registry cleanup
policy deletes commit-hash tags older than 7 days but exempts `pin-*` tags, so the
`pin-` tag is what keeps the image alive; a bare digest would be orphaned once its
commit tag is removed or re-pushed. `.aidev/runtime/Dockerfile` pins the same
`tag@digest`. `.gitlab-ci.yml` sets `HAFAH_REGISTRY` to the image path and
`HAFAH_VERSION` to `pin-42768f6b@sha256:<digest>`; Compose joins these values with `:`.

`pattern-test-with-mock-data` additionally requires the mock cache (`sync_with_mock_data` job, sync stage). That job:
- Checks NFS for a cached `haf_hafbe_mock` image; on miss, falls back to the HAFBE sync cache as base
- Fetches the `l2_framework` submodule and runs `docker/docker-compose-mocks.yml` (HAF + l2_framework install + fixture installer + hafbe and l2_framework block processors)
- Waits for `hive.is_app_in_sync('hafbe_app')` and for the `l2` context to reach hafbe_app's block (failing at once when `l2` does not exist), then runs `prepare_mock_cache.sh`
- Saves the resulting pgdata as `haf_hafbe_mock` cache

### Test Dependencies

```
find_haf_image → prepare_haf_data → sync              → tests
                                  ↘ sync_with_mock_data  ├── regression-test
                                                          ├── pattern-test
                                                          ├── pattern-test-with-mock-data
                                                          ├── performance-test
                                                          └── setup-scripts-test
```

## Writing New Tests

### Adding Tests to Existing Categories

1. **Regression**: Add comparison logic to `tests/regression/sql/02_compare.sql`
2. **Tavern**: Create new `.tavern.yaml` in appropriate endpoint directory
3. **Performance**: Modify `tests/performance/endpoints.jmx`
4. **Functional**: Add tests to `tests/functional/test_scripts.sh`

### Creating a New Test Category

1. Create directory: `tests/<category>/`
2. Add test runner script with `--help` option
3. Create documentation: `scripts/claude/tests/<category>.md`
4. Add CI job in `.gitlab-ci.yml` extending `.hafbe_test_base`
5. Update this file with the new category

## Debugging Test Failures

### Common Issues

| Symptom | Cause | Solution |
|---------|-------|----------|
| Regression failure | Data mismatch | Check `hafbe_test.differing_*` tables |
| Tavern 500 error | SQL exception | Check PostgREST logs |
| Tavern pattern mismatch | Response structure changed | Update expected pattern files |
| Performance timeout | Slow query | Check `EXPLAIN ANALYZE` |

### CI Failure Investigation

1. Check job logs in GitLab
2. Download artifacts (container logs, test reports)
3. Look for `docker/container-logs.txt` for service logs
4. For Tavern: check `*.out.json` files for actual responses

## Expansion Rules

| Change Type | Action |
|-------------|--------|
| Add test to existing category | Update that category's `.md` file |
| Add new test category | Create `scripts/claude/tests/<category>.md` and update this file |
| Change test infrastructure | Update both this file and affected category docs |
