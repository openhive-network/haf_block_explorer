#!/usr/bin/env bash
# =============================================================================
# HAF Block Explorer: the work that ends the massive sync, ahead of LIVE
# =============================================================================
#
# Runs live_switch.sql against a database with hafbe synced and not LIVE yet, as
# a role that may act as hafbe_owner and update hafd tables (haf_admin): the work that
# ends the massive sync, as hafbe_app.prepare_live_switch() runs it in the last massive
# iterations and while hafbe waits for HAF's index phase. Each step logs its duration.
# Everything it changes is rolled back.
#
# Meanwhile two sessions of its own stand for HAF's index phase restoring hafd.transactions:
# one reads it (ACCESS SHARE, as a block range does) and one requests ACCESS EXCLUSIVE on it,
# as HAF's restore of its primary key does, which stays pending behind the first. The steps
# must neither read that table (they would wait behind the request) nor block the request.
# Skipped, with a message, when the role may not lock it so.
#
# EXIT CODES:
#   0 - Passed
#   1 - Failed
# =============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

POSTGRES_HOST="${POSTGRES_HOST:-localhost}"
POSTGRES_PORT="${POSTGRES_PORT:-5432}"
POSTGRES_USER="${POSTGRES_USER:-haf_admin}"
POSTGRES_DATABASE="${POSTGRES_DATABASE:-haf_block_log}"
POSTGRES_URL=""

print_help() {
    cat <<EOH
Usage: $0 [OPTIONS]

Checks the account_ops_count fill, the near-head gate and the balance tracker steps of
hafbe_app.prepare_live_switch.

OPTIONS:
    --host=HOSTNAME        PostgreSQL hostname (default: localhost)
    --port=NUMBER          PostgreSQL port (default: 5432)
    --user=USERNAME        PostgreSQL user (default: haf_admin)
    --database=NAME        Database name (default: haf_block_log)
    --url=URL              Full PostgreSQL URL (overrides the above)
    --help                 Show this help message
EOH
}

while [ $# -gt 0 ]; do
    case "$1" in
        --host=*)
            POSTGRES_HOST="${1#*=}"
            ;;
        --port=*)
            POSTGRES_PORT="${1#*=}"
            ;;
        --user=*)
            POSTGRES_USER="${1#*=}"
            ;;
        --database=*)
            POSTGRES_DATABASE="${1#*=}"
            ;;
        --url=*)
            POSTGRES_URL="${1#*=}"
            ;;
        --help|-h)
            print_help
            exit 0
            ;;
        *)
            echo "ERROR: Unknown option: $1"
            print_help
            exit 1
            ;;
    esac
    shift
done

POSTGRES_ACCESS="${POSTGRES_URL:-postgresql://$POSTGRES_USER@$POSTGRES_HOST:$POSTGRES_PORT/$POSTGRES_DATABASE}"

CONCURRENT_SESSIONS="'live_switch_test_reader', 'live_switch_test_restore'"

stop_concurrent_sessions() {
    psql "$POSTGRES_ACCESS" -X -Atq -c "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity
        WHERE application_name IN ($CONCURRENT_SESSIONS) AND datname = current_database()" >/dev/null || true
    wait || true
}

# polls until the given query returns t, for up to 30 s
await() {
    local _
    for _ in $(seq 1 60); do
        [ "$(psql "$POSTGRES_ACCESS" -X -Atq -c "$1")" = "t" ] && return 0
        sleep 0.5
    done
    return 1
}

start_concurrent_sessions() {
    if [ "$(psql "$POSTGRES_ACCESS" -X -Atq -c "SELECT has_table_privilege('hafd.transactions', 'UPDATE')")" != "t" ]; then
        echo "SKIPPED the concurrent ACCESS EXCLUSIVE request on hafd.transactions: the role may not lock it so"
        return 0
    fi
    PGAPPNAME=live_switch_test_reader psql "$POSTGRES_ACCESS" -X -q \
        -c "BEGIN; LOCK TABLE hafd.transactions IN ACCESS SHARE MODE; SELECT pg_sleep(1800); ROLLBACK;" >/dev/null 2>&1 &
    await "SELECT EXISTS (SELECT 1 FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
        WHERE a.application_name = 'live_switch_test_reader' AND l.relation = 'hafd.transactions'::regclass AND l.granted)" \
        || { echo "ERROR: the reader of hafd.transactions did not start"; return 1; }
    PGAPPNAME=live_switch_test_restore psql "$POSTGRES_ACCESS" -X -q \
        -c "BEGIN; LOCK TABLE hafd.transactions IN ACCESS EXCLUSIVE MODE; ROLLBACK;" >/dev/null 2>&1 &
    await "SELECT EXISTS (SELECT 1 FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid
        WHERE a.application_name = 'live_switch_test_restore' AND l.relation = 'hafd.transactions'::regclass
          AND l.mode = 'AccessExclusiveLock' AND NOT l.granted)" \
        || { echo "ERROR: the ACCESS EXCLUSIVE request on hafd.transactions is not pending"; return 1; }
}

trap stop_concurrent_sessions EXIT

if ! start_concurrent_sessions; then
    echo "FAILED"
    exit 1
fi

if ! output="$(psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPT_DIR/live_switch.sql" 2>&1)"; then
    echo "$output"
    echo "FAILED"
    exit 1
fi
echo "$output"
echo "PASSED"
