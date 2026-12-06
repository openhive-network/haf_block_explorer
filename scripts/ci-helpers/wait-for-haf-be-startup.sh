#!/bin/bash

set -e

function print_help () {
cat <<-EOF
Usage: $0 [OPTION[=VALUE]]...

Script that waits for HAF Block Explorer to finish processing blocks and
for all registered indexes to be created. To be used in CI.
OPTIONS:
    --postgres-access=URL     PostgreSQL URL
    --target-block=N          Wait for hafbe_app to reach block N (uses direct
                              context check instead of hive.is_app_in_sync;
                              useful for mock/test pipelines where the context
                              was rewound via SQL and LIVE-mode transition is
                              not guaranteed)
    --help|-h|-?              Display this help screen and exit
EOF
}

# The compose project lives in docker/ and is defined by the job's
# COMPOSE_OPTIONS_STRING (as start-ci-test-environment.sh uses it); this script
# is run from the project root, where compose finds no configuration file.
function print_diagnostics() {
    echo "=== DIAGNOSTICS ==="
    psql "$POSTGRES_ACCESS" -c "SELECT name, current_block_num, irreversible_block, is_attached, last_active_at FROM hafd.contexts hc JOIN hafd.contexts_attachment hca ON hca.context_id = hc.id ORDER BY name;" 2>&1 || true
    psql "$POSTGRES_ACCESS" -c "SELECT * FROM hafd.contexts WHERE name IN ('hafbe_app', 'hafbe_bal', 'l2');" 2>&1 || true
    psql "$POSTGRES_ACCESS" -c "SELECT pid, state, query, wait_event_type, wait_event, now()-query_start as duration FROM pg_stat_activity WHERE application_name LIKE '%block_explorer%' OR application_name LIKE 'l2_framework%' OR usename IN ('hafbe_owner', 'l2_framework_owner');" 2>&1 || true
    echo "=== DOCKER COMPOSE LOGS (last 200 lines per service) ==="
    local compose_options
    IFS=" " read -ra compose_options <<< "$COMPOSE_OPTIONS_STRING"
    (cd "$SCRIPTPATH/../../docker" && docker compose "${compose_options[@]}" logs --tail=200) 2>&1 || true
    echo "=== END DIAGNOSTICS ==="
}

# Fails at once when a context is missing: a wait comparing against a missing
# context's block is NULL and would poll until its timeout.
function require_context() {
    local context="$1"
    local reason="$2"
    local exists
    exists=$(psql "$POSTGRES_ACCESS" --quiet --tuples-only --no-align --command="SELECT hive.app_context_exists('${context}')::INT;")
    if [[ "$exists" != 1 ]]; then
        echo "ERROR: HAF context '${context}' does not exist: ${reason}"
        print_diagnostics
        exit 1
    fi
}

function wait_for_condition() {
    local command="$1"
    local message="$2"
    local timeout_minutes="${3:-20}"

    if ! command -v psql &> /dev/null; then
        echo "Please install psql before running this script."
        exit 1
    fi

    local end_time=$((SECONDS + timeout_minutes * 60))
    local iteration=0
    while ! psql "$POSTGRES_ACCESS" --quiet --tuples-only --command="$command" | grep -q 1; do
        if [[ $SECONDS -ge $end_time ]]; then
            echo "Timeout waiting for: $message"
            print_diagnostics
            exit 1
        fi
        iteration=$((iteration + 1))
        if (( iteration % 15 == 0 )); then
            echo "$message ($(( SECONDS / 60 ))m elapsed)"
            psql "$POSTGRES_ACCESS" --quiet --tuples-only -c "SELECT 'hafbe_app block=' || current_block_num FROM hafd.contexts WHERE name='hafbe_app';" 2>&1 || true
        else
            echo "$message"
        fi
        sleep 20
    done
}

# get_comment_operations and get_comment_permlinks refuse to run without these.
COMMENT_SEARCH_INDEXES="'hive_operations_comment_search_permlink', 'hive_operations_comment_search_permlink_parent_author', 'hive_operations_comment_search_permlink_author'"

# Prints the comment search indexes that are not yet usable, each with its
# registration status; nothing when all are built and valid.
function comment_search_indexes_missing() {
    psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on --quiet --tuples-only --no-align --command="
        SELECT coalesce(string_agg(n.name || ' (' || coalesce(ic.status::TEXT, 'not registered')
                 || CASE WHEN i.indexrelid IS NULL THEN ', no index' WHEN NOT i.indisvalid THEN ', invalid index' ELSE '' END
                 || ')', ', ' ORDER BY n.name), '')
        FROM unnest(ARRAY[${COMMENT_SEARCH_INDEXES}]) AS n(name)
        LEFT JOIN hafd.indexes_constraints ic ON ic.table_name = 'hafd.operations' AND ic.index_constraint_name = n.name
        LEFT JOIN pg_class c ON c.relname = n.name AND c.relnamespace = 'hafd'::regnamespace
        LEFT JOIN pg_index i ON i.indexrelid = c.oid
        WHERE NOT (ic.status IS NOT DISTINCT FROM 'created' AND coalesce(i.indisvalid, FALSE));"
}

function operations_index_build_in_progress() {
    psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on --quiet --tuples-only --no-align --command="
        SELECT EXISTS (SELECT 1 FROM pg_stat_progress_create_index WHERE relid = 'hafd.operations'::regclass)::INT;"
}

# Builds the comment search indexes nobody is building with their registered
# commands, as hive.app_restore_indexes does. A row hived left 'creating' (it
# stopped mid CREATE INDEX CONCURRENTLY) may have left an invalid index behind,
# which the command's IF NOT EXISTS would keep: that one is rebuilt with REINDEX.
function build_comment_search_indexes() {
    psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on --command="
        DO \$\$
        DECLARE
          __r RECORD;
        BEGIN
          FOR __r IN
            SELECT ic.index_constraint_name, ic.command, c.oid IS NOT NULL AS index_exists
            FROM hafd.indexes_constraints ic
            LEFT JOIN pg_class c ON c.relname = ic.index_constraint_name AND c.relnamespace = 'hafd'::regnamespace
            LEFT JOIN pg_index i ON i.indexrelid = c.oid
            WHERE ic.table_name = 'hafd.operations' AND ic.index_constraint_name IN (${COMMENT_SEARCH_INDEXES})
              AND NOT (ic.status = 'created' AND coalesce(i.indisvalid, FALSE))
          LOOP
            UPDATE hafd.indexes_constraints SET status = 'creating'
            WHERE table_name = 'hafd.operations' AND index_constraint_name = __r.index_constraint_name;
            IF __r.index_exists THEN
              RAISE NOTICE 'Rebuilding invalid index hafd.%', __r.index_constraint_name;
              EXECUTE format('REINDEX INDEX hafd.%I', __r.index_constraint_name);
            ELSE
              RAISE NOTICE 'Building index: %', __r.command;
              EXECUTE __r.command;
            END IF;
            UPDATE hafd.indexes_constraints SET status = 'created'
            WHERE table_name = 'hafd.operations' AND index_constraint_name = __r.index_constraint_name;
          END LOOP;
        END
        \$\$;"
}

# hived's poller builds the comment search indexes registered by
# create_hafbe_indexes() with CREATE INDEX CONCURRENTLY, which
# hive.app_restore_indexes skips once the poller has claimed them. Waits for that
# build while one runs on hafd.operations; when none has run for two polls
# (hived deferring them, or stopped), builds them directly. Fails naming the
# indexes still missing after the timeout.
function ensure_comment_search_indexes() {
    local timeout_minutes="$1"
    local end_time=$((SECONDS + timeout_minutes * 60))
    local idle_polls=0
    local missing
    while true; do
        if ! missing=$(comment_search_indexes_missing); then
            echo "ERROR: could not query the comment search indexes"
            print_diagnostics
            exit 1
        fi
        [[ -z "$missing" ]] && break
        if [[ "$missing" == *"not registered"* ]]; then
            echo "ERROR: comment search indexes not registered by hafbe_app.create_hafbe_indexes(): $missing"
            print_diagnostics
            exit 1
        fi
        if [[ $SECONDS -ge $end_time ]]; then
            echo "ERROR: comment search indexes not created after ${timeout_minutes} minutes: $missing"
            print_diagnostics
            exit 1
        fi
        if [[ "$(operations_index_build_in_progress)" == 1 ]]; then
            idle_polls=0
            echo "Waiting for the index build in progress on hafd.operations; not created yet: $missing"
        elif (( ++idle_polls < 2 )); then
            echo "No index build in progress on hafd.operations; not created yet: $missing"
        else
            echo "No index build in progress on hafd.operations: building the comment search indexes directly: $missing"
            if ! build_comment_search_indexes; then
                echo "ERROR: could not build the comment search indexes: $missing"
                print_diagnostics
                exit 1
            fi
            # Rechecked at once; one still unusable (hived started a concurrent
            # build meanwhile) is waited for again until the timeout.
            idle_polls=0
            continue
        fi
        sleep 20
    done
}

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"
TARGET_BLOCK=""

while [ $# -gt 0 ]; do
  case "$1" in
    --postgres-access=*|--postgress-access=*)
        POSTGRES_ACCESS="${1#*=}"
        ;;
    --target-block=*)
        TARGET_BLOCK="${1#*=}"
        ;;
    --help|-h|-\?)
        print_help
        exit 0
        ;;
    *)
        echo "ERROR: '$1' is not a valid option/positional argument"
        echo
        print_help
        exit 2
        ;;
  esac
  shift
done

POSTGRES_ACCESS=${POSTGRES_ACCESS:-postgresql://haf_admin@localhost:5432/haf_block_log}
COMPOSE_OPTIONS_STRING=${COMPOSE_OPTIONS_STRING:-"--env-file ci.env --file docker-compose.yml --file overrides/dev.yml"}

# Step 1: Wait for block processing to complete
echo "Step 1: Waiting for block processing..."
if [[ -n "$TARGET_BLOCK" ]]; then
    # Mock/test mode: wait for hafbe_app to reach a specific block number.
    # hive.is_app_in_sync() requires a proper LIVE-mode HAF transition which
    # does not happen when contexts are rewound via direct SQL UPDATE (as in
    # the mock data pipeline).  Checking current_block_num directly is
    # equivalent for our purposes.
    wait_for_condition \
        "SELECT (current_block_num >= ${TARGET_BLOCK})::INT FROM hafd.contexts WHERE name='hafbe_app';" \
        "Waiting for hafbe_app to reach block ${TARGET_BLOCK}..." \
        60
else
    # The account authority endpoint reads l2_framework's tables as of hafbe's
    # head block: l2_framework has to have processed that far.
    require_context l2 "l2_framework is not installed, so it can never reach HAF Block Explorer's block"
    wait_for_condition \
        "SELECT hive.is_app_in_sync('hafbe_app')::INT;" \
        "Waiting for HAF Block Explorer to finish processing blocks..." \
        60
    wait_for_condition \
        "SELECT ((SELECT current_block_num FROM hafd.contexts WHERE name='l2') >= (SELECT current_block_num FROM hafd.contexts WHERE name='hafbe_app'))::INT;" \
        "Waiting for l2_framework to reach HAF Block Explorer's block..." \
        60
fi
echo "Block processing is finished."

# Step 2: Create HAFBE indexes if not already created
# create_hafbe_indexes() handles hafbe_app table indexes AND registers HAF table
# indexes. hived's poll_and_create_indexes() may not get to them before the
# cache is saved, so we also explicitly restore the registered HAF indexes.
echo "Step 2: Creating HAFBE application indexes..."
psql "$POSTGRES_ACCESS" --command="SELECT hafbe_app.create_hafbe_indexes();"
echo "HAFBE application indexes created."

echo "Step 3: Creating registered HAF table indexes..."
psql "$POSTGRES_ACCESS" --command="SELECT hive.app_restore_indexes('hafbe_app');"
echo "HAF table indexes created."

# Step 4: The comment endpoints' indexes, which hived may still be building
echo "Step 4: Ensuring the comment search indexes..."
ensure_comment_search_indexes 60
echo "Comment search indexes are created."

# Step 5: Verify all registered indexes are created
echo "Step 5: Verifying all registered indexes..."
wait_for_condition \
    "SELECT hive.check_if_registered_indexes_created('hafbe_app')::INT;" \
    "Waiting for registered indexes to be created..." \
    60
echo "All registered indexes are created."

# Step 6: Flush WAL to disk after heavy operations
# finalize_massive_sync() converts UNLOGGED tables to LOGGED (full table WAL write)
# + index restoration generates massive WAL. Without this checkpoint, the shutdown
# template's CHECKPOINT can fail (overloaded checkpointer), causing non-clean shutdown
# and corrupted pgdata in cache.
echo "Step 6: Running CHECKPOINT to flush WAL from index creation..."
psql "$POSTGRES_ACCESS" --command="CHECKPOINT;"
echo "CHECKPOINT complete."

echo "HAF Block Explorer startup complete."
