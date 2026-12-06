# haf_block_explorer under AIDEV

AIDEV verifies changes to this repository through the slots in `project.yaml`,
integrates them into `aidev/integration`, and people merge that into `develop`
through merge requests (as in hive/HAfAH and hive/hivemind). GitLab CI doesn't run
for AIDEV branches (`ai/*`, `session/*`, pushes to `aidev/integration`); see
`.gitlab-ci.yml` `workflow:`. Merge `aidev/integration` keeping the source branch:
the project deletes source branches on merge by default, and AIDEV's workflows
fork from that branch.

## Suites

`.aidev/run-checks.sh <suite> <step>...` runs the named steps and writes
`test-results/<suite>/junit.xml`, one test case per step, with the step's log tail as
the failure body. `regression` also writes one case per comparison
(`regression.xml`), `tavern`, `rewriter` and `tavern-mock` one per test (`tavern.xml`,
`rewriter.xml`, `tavern-mock.xml`). A step that reports SKIP (`tavern-mock` when the shared
HAF lacks a grant it needs) is a skipped case whose message names what is missing.

| Step | What | CI job it stands for |
|---|---|---|
| `shellcheck` | ShellCheck at its default severity on every `*.sh` outside `submodules/` | `lint_bash_scripts` (error severity; the tree is clean at the default) |
| `sqlfluff` | the runtime base's sqlfluff (4.4.0 at adoption, the version CI's lint runs) with `.sqlfluff` on the tree; fails on a violation in a file not listed in `sqlfluff-baseline` | `lint_sql_scripts` |
| `sql-registered` | every `.sql` file under `db/`, `backend/` and `endpoints/` is applied by `scripts/install_app.sh`, except those `sql-unregistered` lists (a file it misses never reaches a database); and `db/builtin_roles.sql` grants `l2_framework_user` to `hafbe_user` | — |
| `install` | a per-run copy-on-write clone of the shared HAF (below); HAfAH into it from the runtime image's `/opt/hafah`, then `scripts/install_app.sh --blocksearch-indexes=true` (as CI's compose) as `haf_shared_consumer`: l2_framework into `l2`, balance tracker into `hafbe_bal` and reputation tracker from `submodules/`, then haf_block_explorer; after each install of it (here and in `reinstall`), `endpoint_volatility_check.sql` fails naming any VOLATILE function in `hafbe_endpoints` (PostgREST would run it READ WRITE on POST) and calls the once-VOLATILE endpoints as `hafbe_user` in a READ ONLY transaction | `sync` (its `hafah-install` and `backend-setup` services) |
| `reinstall` | `install_app.sh` over the installed apps, `scripts/uninstall_app.sh` (checks the `hafbe_*` schemas are gone), `install_app.sh` again | `setup-scripts-test` |
| `sync` | haf_block_explorer's block processing (with the balance tracker), the reputation tracker's and l2_framework's, to block 5000000 in the clone, failing when `hafbe_bal.account_balance_history` or `account_vesting_history` is not LOGGED (`relpersistence = 'p'`) at any 10-second poll of the massive sync or after it (crash recovery empties UNLOGGED tables, balance_tracker#137); then the witness votes cache, `hafbe_app.create_hafbe_indexes()` and `hive.app_restore_indexes('hafbe_app')`, failing naming any `hive_operations_comment_search_*` index left unbuilt | `sync` + `wait-for-haf-be-startup.sh` |
| `regression` | `.aidev/hafbe_regression.py`: `tests/regression` against the synced clone, every account and witness compared with hived's snapshot at block 5000000, and `hafbe_app.wallet_stats_by_day` with the aggregate over `account_parameters` it caches | `regression-test` |
| `tavern` | `.aidev/hafbe_tavern.py`: `tests/tavern/patterns-mainnet` against PostgREST over the synced clone (`postgrest.py`, as `docker/docker-compose-test.yml` starts it), 4 xdist workers, run from a copy in `test-results/<suite>/tavern/` (the comparator writes each answer, `.out.json`, beside its test) | `pattern-test` |
| `rewriter` | `.aidev/hafbe_rewriter.py`: `tests/rewriter` through the postgrest-rewriter in front of PostgREST over the synced clone. No docker: the runtime image carries the OpenResty of `Dockerfile.rewriter`'s base image (with `hive.rpc_form`), which runs `docker/haf_block_explorer_nginx.conf.template` rendered as `docker/rewriter_entrypoint.sh` does, with `endpoints/rewrite_rules.conf` and `endpoints/rpc_arguments.lua`; only the listen ports and the upstream are changed. Operator-prefixed values (`not.`, `eq.`, ...) reaching every TEXT argument, column filters and PostgREST's own parameters, HEAD then GET on one connection, and the argument map against the endpoint signatures. Runs after `tavern` in every suite that runs `tavern` (the slots do not name it) | `rewriter-test` |
| `selection` | `tests/process_blocks_selection/run_test.sh` on the synced clone: which loop `scripts/process_blocks.sh` starts in each state of the HAF application registry (stubbed loops), then the real legacy `main()` through it. The consumer may not rename HAF's objects, so the cases of a HAF without the registry or the lock helpers report SKIP here. Runs after `tavern` and `rewriter`, before `tavern-mock`, in every suite that runs `tavern` (the slots do not name it): it changes (and restores) the registry | `process-blocks-selection-test` |
| `tavern-mock` | CI's mock data on the synced clone, then `tests/tavern/patterns-mock` through PostgREST (`hafbe_tavern.py patterns-mock`; answers in `test-results/<suite>/tavern/patterns-mock/`). The mock data is built as `sync_with_mock_data` builds it over its 5M sync cache: `tests/mocks/install_mock_data.sh` (blocks 91000001+ and their operations into `hafd.blocks`/`hafd.operations`, `hafd.hive_state`'s consistent block moved to the last of them, `hafbe_app`, `hafbe_bal` and `l2` rewound to the block before them), haf_block_explorer's and l2_framework's processors over the mock range (the reputation tracker is not run, as in CI's compose), `wait-for-haf-be-startup.sh`'s index steps and `scripts/prepare_mock_cache.sh`. Runs last in every suite that runs `tavern` (the slots do not name it): it moves the clone past block 5000000. Reports SKIP when the clone does not let the consumer write those HAF tables (below) | `sync_with_mock_data` + `pattern-test-with-mock-data` |

| Slot | Steps | Shared HAF |
|---|---|---|
| quick, coverage | shellcheck, sqlfluff, sql-registered | no |
| full, canary | those plus install, reinstall, sync, regression, tavern (and rewriter, selection and tavern-mock after it) | yes |
| baseline | install, reinstall, sync, regression, tavern (and rewriter, selection and tavern-mock after it) | yes |

`static` and `system` are unbound: AIDEV runs neither for a project.

A full run takes 5 to 15 minutes, most of it the sync and the installs. The sync takes
about 4 minutes on an idle shared HAF and longer when other clones are syncing at the
same time (the reputation tracker is the long pole: a promote's baseline and canary
syncing together took over 10 minutes); each install is many `psql` calls, so it takes
longer the further the host is from the shared HAF. `canary` and `baseline` therefore
declare `timeout: 2400` (the canary's base wall is 900 s), and the processors run with a
`statement_timeout` of `HAFBE_SYNC_TIMEOUT_S` (1800 s) so that a run killed from
outside does not leave them syncing on the server.

**HAfAH.** haf_block_explorer's SQL calls `hafah_backend` (account ids, operation
bodies, paging), so HAfAH is installed first, as CI's compose does from the HAfAH image
`.gitlab-ci.yml` pins (`HAFAH_REGISTRY`/`HAFAH_VERSION`, HAfAH 42768f6b by the kept tag
`pin-42768f6b` with its digest; the `pin-` tag is what keeps the image from the registry
cleanup). The runtime
image copies that image's sources to `/opt/hafah`; when `HAFAH_VERSION` moves, move
the `hafah` stage of `runtime/Dockerfile` with it (AIDEV rebuilds). `reinstall` leaves HAfAH
installed.

The install steps copy `db/ backend/ endpoints/ scripts/` and the three submodules to a
scratch directory and write the three version files there (`git rev-parse HEAD`, or
`aidev` when the checkout has no usable git), because a workflow checkout may have no
`.git`. `install_app.sh` and `uninstall_app.sh` name database `haf_block_log`; the
staged copies name the run's clone instead. The submodules must be checked out.

**l2_framework.** haf_block_explorer's authority endpoint reads l2_framework's
`l2.authority_*` tables, and `db/hafbe_app.sql` refuses to install without them, so
the install puts `submodules/l2_framework` (pinned like the trackers) into schema and
context `l2` first, and the sync runs its `l2.main('l2', 5000000)` beside the other
processors (about a minute and a half). l2_framework installs with its real roles:
the shared HAF creates `l2_framework_owner` and `l2_framework_user` (hive/haf
`.aidev/shared-haf/app-roles/l2_framework.sql`, hive/haf#421), makes the consumer a
member of the owner and grants `l2_framework_user` to `hafbe_user`, as
`db/builtin_roles.sql` does in production. The staged l2_framework installer has only
its `db/builtin_roles.sql` emptied, like the trackers': `l2_framework_owner` owns
schema `l2` and its tables, the sync runs l2_framework's processor as
`l2_framework_owner`, and haf_block_explorer reads `l2` as `hafbe_user` only through
the `l2_framework_user` grant, which the sync step checks. Because the shared HAF
supplies that membership at runtime, the `sql-registered` step reads
`db/builtin_roles.sql` and fails when it no longer makes the production grant. When the shared HAF lacks
those roles or memberships, the first step that opens a clone fails naming them and
hive/haf#421. `.aidev/shape-apply.sh` installs only l2_framework's tables on the shape
(empty: the shape was captured without l2_framework, and without its roles, so there
the tables are not owned by `l2_framework_owner` and `hafbe_user` is granted directly).

**The sync.** The processors run the way `scripts/process_blocks.sh` and the
reputation tracker's run them without `haf_app_driver.py` (the `CALL ...main()` loop),
as `hafbe_owner` and `reptracker_owner`. `hafbe_app.main()` does not return when it
reaches its block limit: it waits for the next block. The step polls `hafd.contexts`
until `hafbe_app` and `hafbe_bal` are at 5000000 and stops it with
`hafbe_app.stopProcessing()`. hived, which builds the HAF indexes an app registers in
production, does not run in the shared HAF, so the step builds them with
`hive.app_restore_indexes` as `wait-for-haf-be-startup.sh` does.

**The regression loader.** `tests/regression/load_expected_data.py` makes one round
trip per record (92,462 accounts): most of an hour when the database is not on the
same host. `hafbe_regression.py` copies the records into a temporary table in one
`COPY` and loads them with one `SELECT` of the same `hafbe_test` functions; the
schema install, the comparisons and the verdict are `run_test.sh`'s.

**sqlfluff.** The step runs the sqlfluff of the runtime base, ccc's `python-test-tools`,
the image CI's `lint_sql_scripts` (ccc's `.haf_app_lint_sql`) runs in, so both lint with
the same version. CI's job fails only on `code: L0..` lines, which sqlfluff 2 and later
never print, so it does not fail. Rules `.sqlfluff` lists under `warnings` are printed as
`::notice` and do not count. Under sqlfluff 4.4.0 six files have violations;
`sqlfluff-baseline` lists them, the step reports their violations and fails on any
elsewhere. Drop a file from the list once it is clean; when a base update brings new
findings, fix them or regenerate the list under the new version.

**HAF table indexes.** The `install` step installs onto the shared HAF, which is
past its index phase, so `register_haf_indexes_before_index_phase()` registers
nothing and the indexes are registered at the MASSIVE→LIVE switch, as in production
onto a live HAF. The from-scratch path (registered at install, built by
`hive.restore_indexes`) is not exercised by any step.

### Not covered, and tests that need data the gates do not have

- `tests/tavern/patterns-mock` until the shared HAF grants the mock fill's writes.
  CI's `fill-db-with-mock-data` writes HAF's own tables as `haf_admin`; in a clone,
  `haf_shared_consumer` (and `hafbe_owner`) may write `hafd.contexts` but not
  `hafd.blocks`, `hafd.operations` or `hafd.hive_state` (owned by `hived_group`), and
  HAF has no SECURITY DEFINER path into them. So `tavern-mock` reports SKIP, naming the
  missing privileges, and covers nothing, until hive/haf adds
  `.aidev/shared-haf/app-grants/hafbe.sql` (applied in `haf_template` by its `serve.sh`,
  which already lists `hafbe` in `app_roles`; clones made after the shared HAF's restart
  carry it):

  ```sql
  grant insert on hafd.blocks, hafd.operations to haf_shared_consumer;
  grant update on hafd.hive_state to haf_shared_consumer;
  ```

  Each clone is its own database, so the writes stay in the run's clone. Until then
  `patterns-mock` runs in GitLab CI alone.
- `tests/performance` (JMeter), the Python API client jobs and the advisory-lock
  skip test in CI's `sync` job stay in GitLab CI.

`patterns-mainnet` runs on the real chain to block 5000000, the data CI's
`pattern-test` uses, so a pattern's expected value can be made in a gate: write the
`.tavern.yaml` with a `.pat.json` (`{}` will do), run the `full` slot, read the answer
from `test-results/full/tavern/patterns-mainnet/<endpoint>/<test>.out.json`, check it
against independent data (hived's API, a block explorer) and copy it over the
`.pat.json`. An unchecked `.out.json` records whatever bug the change has as the
expected value. A pattern for `patterns-mock` comes the same way from
`test-results/full/tavern/patterns-mock/` once `tavern-mock` runs (not SKIP), and
otherwise only from CI's `pattern-test-with-mock-data` artefacts.

## The shared HAF (`sandbox.external`)

The slots without `stack: false` declare `sandbox.external: [{name: haf, provider:
haf/haf}]`: a HAF replayed to block 5000000 that an AIDEV session of the `haf` project
hosts for every HAF app's checks. AIDEV hands the suite its address as
`AIDEV_EXTERNAL_HAF_HOST`/`_PORT` and lets the runtime container reach it and nothing
else; when it is down the slot is refused as environmental, naming the provider.

`run-checks.sh` connects as `haf_shared_consumer` (trusted from the fleet LAN, no
password) and, at the first step that needs it:

1. `select haf_shared.clone_run_database('<run id>')` in database `haf_shared` returns
   `run_<run id>`, a copy-on-write clone (about a second); the run id is
   `hafbe-<suite>-<UTC time>-<random>`, so concurrent runs never share a clone;
2. grants `CREATE, CONNECT` on the clone to `hafbe_owner`, `hafbe_user`,
   `btracker_owner`, `btracker_user`, `reptracker_owner`, `reptracker_user`,
   `hafah_owner`, `hafah_user`, `l2_framework_owner` and `l2_framework_user`. The
   shared HAF creates these roles (hive/haf `.aidev/shared-haf/app-roles/`) and makes
   the consumer a member of the owner roles, because the consumer cannot create
   roles;
3. installs from the staged copy, whose `db/builtin_roles.sql` files are empty and
   whose uninstall drops the schemas only (`DROP OWNED BY` the app's roles would revoke
   their grants on every other run's clone too, database privileges being
   cluster-wide);
4. on exit, pass or fail, `haf_shared.drop_run_database('<run id>')`; a clone a killed
   run leaves behind is reaped by the provider.

PostgREST connects to the clone as `haf_shared_consumer` with
`PGRST_DB_ANON_ROLE=hafbe_user`.

To run the stack checks by hand against the shared HAF (`aidev session status
haf-shared` shows its endpoint), with the submodules checked out:

```bash
image=hafbe-aidev-runtime:local
docker build -t "$image" --build-arg \
    BASE_IMAGE=registry.gitlab.syncad.com/hive/common-ci-configuration/python-test-tools:develop \
    .aidev/runtime
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/w" -w /w \
    -e AIDEV_EXTERNAL_HAF_HOST=<host> -e AIDEV_EXTERNAL_HAF_PORT=<port> "$image" \
    .aidev/run-checks.sh full shellcheck sqlfluff sql-registered install reinstall sync regression tavern
```

## The test runtime image (`runtime/`)

`project.yaml` `environment.base` follows common-ci-configuration's
`python-test-tools:develop`, the image CI's lint and test templates run in, whose tool
versions ccc's `docker-bake.hcl` defines. AIDEV builds `runtime/Dockerfile` on the
digest that tag names before a run and rebuilds when the tag moves or the Dockerfile
changes; nothing here is re-pinned by hand (aidev `docs/operations/project-test-runtimes.md`,
*A followed base*). The base provides `bash`, `git`, `psql`, `shellcheck`, `sqlfluff`,
`postgrest`, `pytest`, `pytest-xdist` and `tavern`; the Dockerfile adds what it lacks,
with no version pins: `psycopg2-binary`, hive/tests_api (`validate_response`, the tavern
tests' comparator) from its default branch as CI's `pattern-test` clones it, and
HAfAH's SQL sources from CI's HAfAH image at `/opt/hafah`, and the OpenResty of `Dockerfile.rewriter`'s base image at `/usr/local/openresty` with the Alpine loader and the two libraries it links outside that tree (`/etc/ld-musl-x86_64.path` points the loader at them); its digest moves with `Dockerfile.rewriter`'s `FROM`. Checks run with your uid and
nothing is installed at run time. `environment.image` is only the seed pin read before
a slot resolves (the base's digest at adoption) and does not need to move.

A base update that breaks a check is fixed forward here (or in ccc); reproducing an
older tool version is not a goal.

## Published images (`publish:`)

After every promote to `aidev/integration`, AIDEV builds the images CI's
`docker-setup-docker-image-build` job builds and pushes them as `:<8-char sha>` to the same
repositories (`registry.gitlab.syncad.com/hive/haf_block_explorer` and
`…/postgrest-rewriter`), moving `:integration` on both (aidev
`docs/operations/project-release.md`, *Publishing*). The login is the `hive-registry`
project secret. CI's image jobs are still in place.

A publish builds from a `git archive` export: there is no `.git`, and the export has no
tags. So the image takes no per-commit build argument. The commit that `/version`
reports comes from `HAFBE_GIT_HASH`, which the publish stamps into the image's config
and `scripts/install_app.sh` records at install time. A tree install with no
`HAFBE_GIT_HASH` still applies `scripts/set_version_in_sql.pgsql`. CI sets the variable
from `GIT_COMMIT_SHA`. `API_VERSION` stays `dev` in a published image, because the
export has no tags for `git describe`, and the GIT_* labels are left empty.

Each image's `inputs` lists what its Dockerfile copies from the build context, plus
`.dockerignore`. When a promote touches none of an image's `inputs`, the publish
re-tags the previous digest instead of building (`reused-unchanged`). If you add a
`COPY` to `Dockerfile` or `Dockerfile.rewriter`, add its source to that image's
`inputs`; otherwise a change to that file is never built.
