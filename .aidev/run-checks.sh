#!/usr/bin/env bash
# The step functions are called indirectly, through `step`.
# shellcheck disable=SC2317,SC2329
# The checks AIDEV's verification slots run (.aidev/project.yaml), as one junit
# report per suite: each named step is a test case, its log the failure body.
#
#   .aidev/run-checks.sh <suite> <step>...
#
#   - shellcheck      ShellCheck on every *.sh outside submodules/ (CI's
#                     lint_bash_scripts fails on error severity only; the tree is clean
#                     at the default severity, so this holds it there)
#   - sqlfluff        the runtime base's sqlfluff (CI's lint_sql_scripts runs the same
#                     image) with .sqlfluff on the tree; fails on a violation in a file
#                     not listed in .aidev/sqlfluff-baseline, and reports those files'
#                     violations. Rules .sqlfluff lists as warnings are not violations
#   - sql-registered  every .sql file under db/, backend/ and endpoints/ is applied by
#                     scripts/install_app.sh, except those .aidev/sql-unregistered lists;
#                     and db/builtin_roles.sql grants l2_framework_user to hafbe_user
#   - install         a copy-on-write clone of the shared 5M-block HAF for this run
#                     (haf_shared.clone_run_database on AIDEV_EXTERNAL_HAF_HOST:_PORT, as
#                     haf_shared_consumer); HAfAH into it from the runtime image's
#                     /opt/hafah (what CI's compose installs from its HAfAH image), then
#                     scripts/install_app.sh: l2_framework (schema l2), balance tracker
#                     (schema hafbe_bal) and reputation tracker from submodules/, then
#                     haf_block_explorer; after each install of it,
#                     .aidev/endpoint_volatility_check.sql fails on any VOLATILE function
#                     in hafbe_endpoints
#   - reinstall       what CI's setup-scripts-test does: install_app.sh over the installed
#                     apps, scripts/uninstall_app.sh, then install_app.sh again
#   - sync            the block processors of haf_block_explorer (with balance tracker),
#                     reputation tracker and l2_framework to block 5000000 in the clone, with
#                     hafbe_bal's account_balance_history and account_vesting_history
#                     LOGGED at every poll of it and after it, then what CI's
#                     sync job and wait-for-haf-be-startup.sh do after it: the witness
#                     votes cache, hafbe's indexes and the HAF indexes it registered,
#                     then the balance tracker's registered indexes and the witness
#                     vote change by cause
#   - regression      tests/regression against the synced clone (.aidev/hafbe_regression.py)
#   - tavern          tests/tavern/patterns-mainnet against PostgREST over the synced clone
#                     (.aidev/hafbe_tavern.py); one junit case per test
#   - rewriter        tests/rewriter through the postgrest-rewriter (Dockerfile.rewriter's
#                     base image's OpenResty with this tree's template, rewrite rules and
#                     argument map) in front of PostgREST over the synced clone
#                     (.aidev/hafbe_rewriter.py); one junit case per test. A suite that
#                     runs tavern runs it after its steps without naming it
#   - selection       tests/process_blocks_selection: which loop scripts/process_blocks.sh
#                     starts in each state of the HAF application registry, then the real
#                     legacy main() through it. The consumer may not rename HAF's objects,
#                     so the cases of a HAF without the registry or the lock helpers are
#                     skipped here (CI's process-blocks-selection-test runs them as
#                     haf_admin). It changes the registry, so a suite that runs
#                     tavern runs it after its other steps, but before tavern-mock, without naming it
#   - tavern-mock     CI's sync_with_mock_data on the synced clone (the mock blocks
#                     91000001+ of tests/mocks, haf_block_explorer's and l2_framework's
#                     processors over them, the index steps, scripts/prepare_mock_cache.sh),
#                     then tests/tavern/patterns-mock as CI's pattern-test-with-mock-data
#                     runs it (.aidev/hafbe_tavern.py); one junit case per test. It moves
#                     the clone past block 5000000, so a suite that runs tavern runs it
#                     after every other step without naming it. SKIP, naming them, when
#                     the clone does not let the consumer write the HAF tables the mock
#                     data goes into
#
# install, reinstall, sync, regression, tavern, rewriter, selection and tavern-mock need the
# shared HAF (sandbox.external haf, provider haf/haf); the clone is dropped when the script
# exits, pass or fail. Reports go to test-results/<suite>/: junit.xml (one case per step)
# plus regression.xml, tavern.xml, rewriter.xml and tavern-mock.xml.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

suite="${1:?usage: $0 <suite> <step>...}"; shift
out="test-results/$suite"
rm -rf "$out"; mkdir -p "$out"
cases="$out/cases.tsv"; : > "$cases"

# The block the shared HAF is replayed to, and CI's --stop-at-block.
SYNC_TARGET=5000000
SYNC_TIMEOUT_S="${HAFBE_SYNC_TIMEOUT_S:-1800}"

# The shared HAF trusts haf_shared_consumer from the fleet LAN: no password.
CONSUMER_URL="postgresql://haf_shared_consumer@${AIDEV_EXTERNAL_HAF_HOST:-}:${AIDEV_EXTERNAL_HAF_PORT:-5432}"
clone=""; clone_id=""
# The script's own stderr, which a step's redirected output does not reach: where
# the clone's name and its drop are reported.
exec 3>&2

status=0
# A step's exit status when the shared HAF lacks something it needs; its log's last line
# names what.
SKIP_RC=77
# record CASES_FILE NAME RC SECONDS LOG
record() {
    if [ "$3" -eq 0 ]; then
        printf 'case\t%s\tpass\t%s\t\n' "$2" "$4" >> "$1"
    elif [ "$3" -eq "$SKIP_RC" ]; then
        printf 'case\t%s\tskip\t%s\t%s\n' "$2" "$4" "$(tail -n 1 "$5")" >> "$1"
    else
        printf 'case\t%s\tfail\t%s\texit %s\t%s\n' "$2" "$4" "$3" "$5" >> "$1"
    fi
}

step() {
    local name="$1"; shift
    local log="$out/$name.log" t0=$SECONDS rc=0
    echo "== $name" >&2
    "$@" > "$log" 2>&1 < /dev/null || rc=$?
    if [ "$rc" -eq "$SKIP_RC" ]; then
        echo "SKIP: $(tail -n 1 "$log")" >&2
    elif [ "$rc" -ne 0 ]; then
        status=1; tail -40 "$log" >&2
    fi
    record "$cases" "$name" "$rc" "$((SECONDS - t0))" "$log"
}

shell_scripts() {
    find . -path ./.git -prune -o -path ./submodules -prune -o -path ./test-results -prune \
        -o -name '*.sh' -type f -print | sort
}

run_shellcheck() {
    shellcheck --version | head -2
    shell_scripts | xargs shellcheck -f gcc
}

run_sqlfluff() {
    sqlfluff --version
    local report="$out/sqlfluff.txt" file count new=0
    # sqlfluff exits 1 on any violation; the verdict is the baseline comparison below.
    # Violations are printed as ::error; rules .sqlfluff lists under `warnings` as ::notice.
    sqlfluff lint --dialect postgres --format github-annotation-native --annotation-level failure . > "$report" 2>&1
    while read -r count file; do
        if grep -qxF "$file" .aidev/sqlfluff-baseline; then
            echo "known (in .aidev/sqlfluff-baseline): $file: $count violation(s)"
        else
            echo "NEW: $file: $count violation(s)"
            grep '^::error ' "$report" | grep -F "file=$file,"
            new=1
        fi
    done < <(grep '^::error ' "$report" | grep -o 'file=[^,]*' | sed 's/^file=//' | sort | uniq -c)
    if grep -q 'Traceback' "$report"; then
        cat "$report"; return 1
    fi
    [ "$new" -eq 0 ] && echo "no sqlfluff violation outside the baseline files"
    return "$new"
}

sql_registered() {
    local f missing=0
    while IFS= read -r f; do
        if grep -qxF "$f" .aidev/sql-unregistered; then
            echo "not applied, deliberately (.aidev/sql-unregistered): $f"
        elif ! grep -qF "\$HAFBE_DIR/$f\"" scripts/install_app.sh; then
            echo "not applied by scripts/install_app.sh: $f"
            missing=1
        fi
    done < <(find db backend endpoints -name '*.sql' | sort)
    [ "$missing" -eq 0 ] && echo "every other .sql file under db/, backend/ and endpoints/ is applied"
    builtin_roles_grant || missing=1
    return "$missing"
}

# The harness gets hafbe_user's l2_framework_user membership from the shared HAF and
# stages db/builtin_roles.sql empty, so no database step notices when the repository's
# file stops making the grant production depends on: read it from the source. Comments
# are stripped first, so a commented-out grant does not count.
builtin_roles_grant() {
    local f=db/builtin_roles.sql
    if perl -0777 -pe 's{/\*.*?\*/}{}gs; s/--[^\n]*//g' "$f" \
            | grep -Eiq 'GRANT[[:space:]]+l2_framework_user[[:space:]]+TO[[:space:]]+hafbe_user[[:space:]]*;'; then
        echo "$f grants l2_framework_user to hafbe_user"
    else
        echo "$f does not grant l2_framework_user to hafbe_user (GRANT l2_framework_user TO hafbe_user;): the authority endpoint cannot read l2 in production"
        return 1
    fi
}

# The install scripts write their logs and version files next to themselves and read
# the version from git, which a workflow checkout may not have: stage the sources (the
# app's and the submodules') in a scratch directory and write the versions there. The
# shared HAF provides the app roles (l2_framework_user granted to hafbe_user, as
# db/builtin_roles.sql grants it in production) and the consumer may neither create
# nor drop roles, so the staged db/builtin_roles.sql files are empty and the staged
# uninstall drops the schemas only (DROP OWNED BY would revoke the roles' grants on
# every other run's clone too: database privileges are cluster-wide). install_app.sh
# and uninstall_app.sh name database haf_block_log; the staged copies name the clone.
stage=""
stage_sources() {
    [ -n "$stage" ] && return 0
    local d m hash
    for m in btracker reptracker l2_framework; do
        if [ ! -f "submodules/$m/scripts/install_app.sh" ]; then
            echo "submodules/$m is not checked out: the install steps need all three submodules"
            return 1
        fi
    done
    stage="$(mktemp -d)"
    mkdir -p "$stage/submodules"
    cp -r db backend endpoints scripts "$stage/"
    mkdir -p "$stage/tests"
    cp -r tests/process_blocks_selection "$stage/tests/"
    cp -r submodules/btracker submodules/reptracker submodules/l2_framework "$stage/submodules/"
    for d in "$stage" "$stage/submodules/btracker" "$stage/submodules/reptracker"; do
        echo "-- the app's roles are provided by the shared HAF" > "$d/db/builtin_roles.sql"
        printf '#!/bin/sh\n# versions are written by .aidev/run-checks.sh\n' > "$d/scripts/generate_version_sql.sh"
    done
    echo "-- the app's roles are provided by the shared HAF" > "$stage/submodules/l2_framework/db/builtin_roles.sql"
    hash="$(git rev-parse HEAD 2>/dev/null || echo aidev)"
    echo "TRUNCATE TABLE hafbe_app.version; INSERT INTO hafbe_app.version(git_hash) VALUES ('$hash');" \
        > "$stage/scripts/set_version_in_sql.pgsql"
    for m in btracker reptracker; do
        hash="$(git -C "submodules/$m" rev-parse HEAD 2>/dev/null || echo aidev)"
        echo "TRUNCATE TABLE version; INSERT INTO version(git_hash) VALUES ('$hash');" \
            > "$stage/submodules/$m/scripts/set_version_in_sql.pgsql"
    done
    sed -i "s#/haf_block_log?#/$clone?#" "$stage/scripts/install_app.sh" "$stage/scripts/uninstall_app.sh" \
        "$stage/scripts/process_blocks.sh"
    sed -i '/DROP OWNED\|DROP ROLE/d' "$stage/scripts/uninstall_app.sh"
    # HAfAH, which CI's compose installs from its image before haf_block_explorer
    # (hafbe's SQL calls hafah_backend): the runtime image carries that image's sources.
    if [ ! -f /opt/hafah/scripts/install_app.sh ]; then
        echo "/opt/hafah is missing: the runtime image carries HAfAH's sources (.aidev/runtime/Dockerfile)"
        return 1
    fi
    cp -r /opt/hafah "$stage/hafah"
    echo "-- hafah_owner and hafah_user are provided by the shared HAF" > "$stage/hafah/db/builtin_roles.sql"
}

# l2_framework's roles, which the shared HAF has had since hive/haf#420/#421: the
# consumer installs as l2_framework_owner, and haf_block_explorer reads l2 as
# hafbe_user through l2_framework_user. Without them the database grant below would
# fail with a bare "role does not exist".
check_l2_roles() {
    local missing
    missing="$(psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -Atc "
        SELECT string_agg(need, ', ') FROM (VALUES
            ('l2_framework_owner', 'role l2_framework_owner'),
            ('l2_framework_user', 'role l2_framework_user')) AS r(name, need)
        WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r.name)")" || return 1
    if [ -z "$missing" ]; then
        missing="$(psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -Atc "
            SELECT string_agg(need, ', ') FROM (VALUES
                (pg_has_role('haf_shared_consumer', 'l2_framework_owner', 'MEMBER'), 'haf_shared_consumer in l2_framework_owner'),
                (pg_has_role('hafbe_user', 'l2_framework_user', 'MEMBER'), 'hafbe_user in l2_framework_user')) AS r(ok, need)
            WHERE NOT ok")" || return 1
    fi
    if [ -n "$missing" ]; then
        echo "the shared HAF lacks l2_framework's roles ($missing): it needs hive/haf#421's .aidev/shared-haf/app-roles/l2_framework.sql (restart the shared HAF to apply it)"
        return 1
    fi
}

# This run's own clone of the shared HAF, named after the suite, the time and a
# random suffix so concurrent runs never share one.
open_clone() {
    [ -n "$clone" ] && return 0
    if [ -z "${AIDEV_EXTERNAL_HAF_HOST:-}" ]; then
        echo "AIDEV_EXTERNAL_HAF_HOST is unset: this slot needs sandbox.external haf (provider haf/haf)"
        return 1
    fi
    local run_id
    run_id="hafbe-$suite-$(date -u +%Y%m%d%H%M%S)-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')"
    clone="$(psql "$CONSUMER_URL/haf_shared" -v ON_ERROR_STOP=on -Atc "select haf_shared.clone_run_database('$run_id')")" || return 1
    clone_id="$run_id"
    export HAFBE_TEST_DB_URL="$CONSUMER_URL/$clone"
    echo "== shared HAF clone $clone ($CONSUMER_URL)" | tee /dev/fd/3
    check_l2_roles || return 1
    # The consumer owns the clone; the apps' roles need to create their schemas in it.
    psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -c "GRANT CREATE, CONNECT ON DATABASE \"$clone\" TO hafbe_owner, hafbe_user, btracker_owner, btracker_user, reptracker_owner, reptracker_user, hafah_owner, hafah_user, l2_framework_owner, l2_framework_user"
}

drop_clone() {
    [ -n "$clone" ] || return 0
    if psql "$CONSUMER_URL/haf_shared" -v ON_ERROR_STOP=on -qAtc "select haf_shared.drop_run_database('$clone_id')"; then
        echo "== dropped shared HAF clone $clone" >&3
    else
        echo "== could not drop shared HAF clone $clone; the provider reaps it after its TTL" >&3
    fi
}

sync_pids=()
cleanup() {
    local pid
    for pid in "${sync_pids[@]}"; do kill "$pid" 2>/dev/null; done
    drop_clone
    if [ -n "$stage" ]; then rm -rf "$stage"; fi
}
trap cleanup EXIT

# With the block search indexes, as CI's compose installs it (backend-setup:
# --blocksearch-indexes=true); get_block_by_op refuses without them.
app_install() {
    (cd "$stage" && bash scripts/install_app.sh --host="$AIDEV_EXTERNAL_HAF_HOST" \
        --port="${AIDEV_EXTERNAL_HAF_PORT:-5432}" --user=haf_shared_consumer --log-file=STDOUT \
        --blocksearch-indexes=true) || return 1
    psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -Atc "select git_hash from hafbe_app.version" || return 1
    # Registered under its lock name, with the embedded balance tracker's context in its group
    [ "$(psql "$HAFBE_TEST_DB_URL" -Atc "select string_agg(name || ':' || (contexts @> array['hafbe_app', 'hafbe_bal'])::text, ',')
                                          from hafd.applications where contexts && array['hafbe_app', 'hafbe_bal']")" = "haf_block_explorer:true" ] \
        || { echo "hafd.applications does not hold exactly one row, haf_block_explorer, for hafbe_app and hafbe_bal"; return 1; }
    psql "$HAFBE_TEST_DB_URL" -X -f .aidev/endpoint_volatility_check.sql || return 1
}

install() {
    open_clone && stage_sources || return 1
    echo "== HAfAH $(grep -o "'[0-9a-f]*'" "$stage/hafah/scripts/set_version_in_sql.pgsql")"
    (cd "$stage/hafah" && bash scripts/install_app.sh --postgres-url="$HAFBE_TEST_DB_URL") || return 1
    echo "== haf_block_explorer"
    app_install
}

reinstall() {
    open_clone && stage_sources || return 1
    echo "== install over the installed apps"
    app_install || return 1
    echo "== uninstall"
    (cd "$stage" && bash scripts/uninstall_app.sh --host="$AIDEV_EXTERNAL_HAF_HOST" \
        --port="${AIDEV_EXTERNAL_HAF_PORT:-5432}" --user=haf_shared_consumer --log-file=STDOUT) || return 1
    if [ "$(psql "$HAFBE_TEST_DB_URL" -Atc "select count(*) from pg_namespace where nspname in ('hafbe_app', 'hafbe_backend', 'hafbe_endpoints')")" != 0 ]; then
        echo "uninstall_app.sh left hafbe schemas behind"; return 1
    fi
    echo "== install again"
    app_install
}

# Run "$@" against the clone; the steps after install need it to have made one.
on_clone() {
    if [ -z "$clone" ]; then
        echo "no shared HAF clone: install did not run or could not create one"
        return 1
    fi
    "$@"
}

context_blocks() {
    psql "$HAFBE_TEST_DB_URL" -Atc "select coalesce(min(current_block_num), 0) from hafd.contexts where name in ($1)"
}

# The block processors as scripts/process_blocks.sh and the reptracker's and
# l2_framework's run them without haf_app_driver.py (the legacy CALL main() loop), each
# as its owner role. The reptracker's and l2_framework's main() return at the target.
# hafbe's main() does not return at its limit (it waits for the next block), so it is
# stopped with hafbe_app.stopProcessing() once both of its contexts reach the target.
processor_pid=""
# start_processor APPLICATION_NAME LOG SQL...: a block processor's statements in the
# background; its pid in processor_pid. statement_timeout bounds it on the server too:
# a run killed from outside (a gate's wall) cannot stop it, and it would go on syncing
# a clone nobody reads until the provider reaps it.
start_processor() {
    local name="$1" log="$2" sql args=()
    shift 2
    for sql in "SET statement_timeout = '${SYNC_TIMEOUT_S}s'" "$@"; do args+=(-c "$sql"); done
    psql "$HAFBE_TEST_DB_URL?application_name=$name" -v ON_ERROR_STOP=on "${args[@]}" > "$log" 2>&1 &
    processor_pid=$!; sync_pids+=("$processor_pid")
}

# start_hafbe TARGET LOG / start_l2 TARGET LOG / start_reptracker TARGET LOG
start_hafbe() {
    start_processor block_explorer_block_processing "$2" "SET ROLE hafbe_owner" "SET temp_buffers = '16MB'" \
        "SET SEARCH_PATH TO hafbe_bal" "CALL hafbe_app.main('hafbe_app', 'hafbe_bal', $1)"
}
start_l2() {
    start_processor l2_framework_processing "$2" "SET ROLE l2_framework_owner" "SET SEARCH_PATH TO l2" \
        "CALL l2.main('l2', $1)"
}
start_reptracker() {
    start_processor reptracker_block_processing "$2" "SET ROLE reptracker_owner" "SET SEARCH_PATH TO reptracker_app" \
        "CALL reptracker_app.main('reptracker_app', $1)"
}

# history_logged WHEN: crash recovery empties UNLOGGED tables, so the balance
# tracker's history must stay LOGGED through the massive sync, not only once it is
# finalized (balance_tracker#137).
history_logged() {
    local unlogged
    unlogged="$(psql "$HAFBE_TEST_DB_URL" -Atc "select string_agg(relname || ':' || relpersistence::text, ' ' order by relname)
              from pg_class where relnamespace = 'hafbe_bal'::regnamespace
              and relname in ('account_balance_history', 'account_vesting_history') and relpersistence <> 'p'")" || return 1
    [ -z "$unlogged" ] || { echo "hafbe_bal history not LOGGED $1: $unlogged"; return 1; }
}

# stop_hafbe_at TARGET PID LOG T0: wait for both of hafbe's contexts to reach TARGET,
# then stop its main(), which does not return at its limit. Samples history_logged
# at every poll while the massive sync runs.
stop_hafbe_at() {
    local target="$1" pid="$2" log="$3" t0="$4" block samples=0
    while block="$(context_blocks "'hafbe_app', 'hafbe_bal'")" && [ "$block" -lt "$target" ]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "hafbe block processing exited before block $target:"; tail -30 "$log"; return 1
        fi
        history_logged "at block $block of the massive sync" || return 1
        samples=$((samples + 1))
        if [ $((SECONDS - t0)) -ge "$SYNC_TIMEOUT_S" ]; then
            echo "hafbe not at block $target after ${SYNC_TIMEOUT_S}s"; return 1
        fi
        sleep 10
    done
    echo "hafbe_app and hafbe_bal at $target after $((SECONDS - t0))s; stopping hafbe"
    psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -c "SET ROLE hafbe_owner" -c "SELECT hafbe_app.stopProcessing()" || return 1
    wait "$pid" || { echo "hafbe block processing failed:"; tail -30 "$log"; return 1; }
    history_logged "after the massive sync" || return 1
    echo "hafbe_bal history LOGGED in $samples samples during the massive sync and after it"
}

# await_processor LABEL PID LOG CONTEXT TARGET T0: a processor whose main() returns at TARGET
await_processor() {
    local label="$1" pid="$2" log="$3" context="$4" target="$5" t0="$6"
    while kill -0 "$pid" 2>/dev/null && [ $((SECONDS - t0)) -lt "$SYNC_TIMEOUT_S" ]; do sleep 5; done
    wait "$pid" || { echo "$label block processing failed:"; tail -30 "$log"; return 1; }
    [ "$(context_blocks "'$context'")" -ge "$target" ] || { echo "$context short of $target"; return 1; }
}

sync_apps() {
    local head t0=$SECONDS rep l2 hafbe missing
    head="$(psql "$HAFBE_TEST_DB_URL" -Atc "select hive.app_get_irreversible_block()")" || return 1
    echo "shared HAF irreversible head: $head, target: $SYNC_TARGET"
    [ "$head" -ge "$SYNC_TARGET" ] || { echo "the shared HAF is not replayed to $SYNC_TARGET"; return 1; }
    start_reptracker "$SYNC_TARGET" "$out/sync-reptracker.log"; rep=$processor_pid
    start_l2 "$SYNC_TARGET" "$out/sync-l2.log"; l2=$processor_pid
    start_hafbe "$SYNC_TARGET" "$out/sync-hafbe.log"; hafbe=$processor_pid
    stop_hafbe_at "$SYNC_TARGET" "$hafbe" "$out/sync-hafbe.log" "$t0" || return 1
    await_processor reptracker "$rep" "$out/sync-reptracker.log" reptracker_app "$SYNC_TARGET" "$t0" || return 1
    await_processor l2_framework "$l2" "$out/sync-l2.log" l2 "$SYNC_TARGET" "$t0" || return 1
    # haf_block_explorer reads l2 as production does: through l2_framework_user, not as its owner.
    [ "$(psql "$HAFBE_TEST_DB_URL" -Atc "select count(*) from pg_tables where schemaname = 'l2' and tableowner <> 'l2_framework_owner'")" = 0 ] \
        && [ "$(psql "$HAFBE_TEST_DB_URL" -Atc "select pg_get_userbyid(nspowner) = 'l2_framework_owner' and has_table_privilege('hafbe_user', 'l2.authority_key', 'SELECT') from pg_namespace where nspname = 'l2'")" = t ] \
        || { echo "l2 is not owned by l2_framework_owner or not readable by hafbe_user"; return 1; }
    echo "synced in $((SECONDS - t0))s"
    # What CI's sync job runs after the processors, then wait-for-haf-be-startup.sh's
    # index steps (hived, which builds registered indexes in production, is not running).
    psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -c "SET ROLE hafbe_owner" \
        -c "SET search_path TO hafbe_bal, reptracker_app" -c "SELECT hafbe_app.process_witness_votes_cache()" \
        -c "SELECT hafbe_app.create_hafbe_indexes()" -c "RESET ROLE" \
        -c "SELECT hive.app_restore_indexes('hafbe_app')" || return 1
    # The witness vote change by cause probes the balance tracker's history through its
    # registered indexes, which production has from the switch to LIVE.
    psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -c "SELECT hive.app_restore_indexes('hafbe_bal')" \
        -c "SET ROLE hafbe_owner" -c "SET search_path TO hafbe_bal, reptracker_app" \
        -c "SELECT hafbe_app.process_witness_votes_change_by_cause()" || return 1
    [ "$(psql "$HAFBE_TEST_DB_URL" -Atc "select hive.check_if_registered_indexes_created('hafbe_app')")" = t ] \
        || { echo "hafbe's registered HAF indexes are not created"; return 1; }
    # No hived polls the clone, so the comment endpoints' indexes, registered only by
    # create_hafbe_indexes(), exist only if app_restore_indexes built them above.
    missing="$(psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -Atc "
        select coalesce(string_agg(n.name, ', '), '')
        from unnest(array['hive_operations_comment_search_permlink', 'hive_operations_comment_search_permlink_parent_author',
                          'hive_operations_comment_search_permlink_author']) as n(name)
        where not exists (select 1 from pg_index i join pg_class c on c.oid = i.indexrelid
                          where c.relname = n.name and c.relnamespace = 'hafd'::regnamespace and i.indisvalid)")" || return 1
    [ -z "$missing" ] || { echo "the comment search indexes are not created: $missing"; return 1; }
    psql "$HAFBE_TEST_DB_URL" -c "select name, current_block_num from hafd.contexts order by name"
    echo "sync complete in $((SECONDS - t0))s"
}

# process_blocks.sh logs in as the consumer and runs as hafbe_owner (PGOPTIONS role)
process_blocks_selection() {
    stage_sources || return 1
    bash "$stage/tests/process_blocks_selection/run_test.sh" --host="$AIDEV_EXTERNAL_HAF_HOST" \
        --port="${AIDEV_EXTERNAL_HAF_PORT:-5432}" --user=haf_shared_consumer --database="$clone" \
        --processor-user=haf_shared_consumer
}

# The HAF tables tests/mocks/install_mock_data.sh writes (CI's fill-db-with-mock-data
# writes them as haf_admin) that the run's role may not write, comma-separated.
mock_writes_missing() {
    psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -Atc "
        SELECT coalesce(string_agg(p || ' on ' || t, ', '), '') FROM (VALUES
            ('hafd.blocks', 'INSERT'), ('hafd.operations', 'INSERT'),
            ('hafd.hive_state', 'UPDATE'), ('hafd.contexts', 'UPDATE')) AS w(t, p)
        WHERE NOT has_table_privilege(t, p)"
}

# What CI's sync_with_mock_data does over its 5M sync cache, on the synced clone:
# install_mock_data.sh (the mock blocks, and hafbe_app, hafbe_bal and l2 rewound to the
# block before them), haf_block_explorer's and l2_framework's processors over the mock
# range, wait-for-haf-be-startup.sh's index steps and prepare_mock_cache.sh; then
# pattern-test-with-mock-data.
tavern_mock() {
    local missing end t0=$SECONDS hafbe l2
    missing="$(mock_writes_missing)" || return 1
    if [ -n "$missing" ]; then
        echo "the shared HAF does not let haf_shared_consumer write the HAF tables CI's mock fill writes as haf_admin ($missing): hive/haf's .aidev/shared-haf/app-grants/hafbe.sql has to grant them in haf_template (provider haf/haf)"
        return "$SKIP_RC"
    fi
    bash tests/mocks/install_mock_data.sh --url="$HAFBE_TEST_DB_URL" || return 1
    end="$(psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -Atc "select max_block from hafbe_backend.get_mock_block_range()")" || return 1
    start_l2 "$end" "$out/mock-l2.log"; l2=$processor_pid
    start_hafbe "$end" "$out/mock-hafbe.log"; hafbe=$processor_pid
    stop_hafbe_at "$end" "$hafbe" "$out/mock-hafbe.log" "$t0" || return 1
    await_processor l2_framework "$l2" "$out/mock-l2.log" l2 "$end" "$t0" || return 1
    psql "$HAFBE_TEST_DB_URL" -v ON_ERROR_STOP=on -c "SET ROLE hafbe_owner" -c "SELECT hafbe_app.create_hafbe_indexes()" \
        -c "RESET ROLE" -c "SELECT hive.app_restore_indexes('hafbe_app')" || return 1
    bash scripts/prepare_mock_cache.sh --url="$HAFBE_TEST_DB_URL" || return 1
    psql "$HAFBE_TEST_DB_URL" -c "select name, current_block_num from hafd.contexts order by name"
    echo "mock data ready in $((SECONDS - t0))s"
    python3 .aidev/hafbe_tavern.py "$out" patterns-mock
}

for s in "$@"; do
    case "$s" in
        shellcheck) step shellcheck run_shellcheck ;;
        sqlfluff) step sqlfluff run_sqlfluff ;;
        sql-registered) step sql-registered sql_registered ;;
        install) step install install ;;
        reinstall) step reinstall reinstall ;;
        sync) step sync on_clone sync_apps ;;
        regression) step regression on_clone python3 .aidev/hafbe_regression.py "$out" ;;
        tavern) step tavern on_clone python3 .aidev/hafbe_tavern.py "$out" ;;
        rewriter) step rewriter on_clone python3 .aidev/hafbe_rewriter.py "$out" ;;
        selection) step selection on_clone process_blocks_selection ;;
        tavern-mock) step tavern-mock on_clone tavern_mock ;;
        *) echo "unknown step: $s" >&2; exit 2 ;;
    esac
done
if [[ " $* " == *" tavern "* && " $* " != *" rewriter "* ]]; then
    step rewriter on_clone python3 .aidev/hafbe_rewriter.py "$out"
fi
if [[ " $* " == *" tavern "* && " $* " != *" selection "* ]]; then
    step selection on_clone process_blocks_selection
fi
if [[ " $* " == *" tavern "* && " $* " != *" tavern-mock "* ]]; then
    step tavern-mock on_clone tavern_mock
fi
python3 .aidev/junit_cases.py "$out/junit.xml" "$suite" "$cases"
exit "$status"
