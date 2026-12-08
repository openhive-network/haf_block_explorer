#!/bin/bash

set -e
set -o pipefail
trap 'trap - TERM INT; kill 0' TERM INT


print_help () {
cat <<EOF
  Usage: $0 [OPTION[=VALUE]]...

  Processes blocks using Haf Block Explorer
  OPTIONS:
    --host=HOST             PostgreSQL host (defaults to localhost)
    --port=PORT             PostgreSQL operating port (defaults to 5432)
    --user=USER             PostgreSQL username (defaults to hafbe_owner)
    --stop-at-block=LIMIT           Max number of blocks to process (0 for infinite, defaults to 0)
    --log-file              Log file location (defaults to hafbe_sync.log, set to 'STDOUT' to log to STDOUT only)

  ENVIRONMENT:
    BTRACKER_SYNC_PARALLELISM  Connections the massive sync spreads each batch's balance tracker
                               processor groups over, under haf_app_driver.py (defaults to 1: one
                               session, the serial path). Live sync and the legacy CALL main()
                               loop always use one session.
EOF
}

POSTGRES_HOST=${POSTGRES_HOST:-"localhost"}
POSTGRES_PORT=${POSTGRES_PORT:-5432}
POSTGRES_USER=${POSTGRES_USER:-"hafbe_owner"}
PROCESS_BLOCK_LIMIT=${PROCESS_BLOCK_LIMIT:-null}
LOG_FILE=${LOG_FILE:-"hafbe_sync.log"}
BTRACKER_SCHEMA=${BTRACKER_SCHEMA:-"hafbe_bal"}
BTRACKER_SYNC_PARALLELISM=${BTRACKER_SYNC_PARALLELISM:-1}
# Holds btracker_parallel.py, the driver's range processor in parallel mode; the image ships it there
BTRACKER_SCRIPTS_DIR="$(realpath "$(dirname "${BASH_SOURCE[0]}")")/../submodules/btracker/scripts"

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
    --stop-at-block=*)
        PROCESS_BLOCK_LIMIT="${1#*=}"
        ;;
    --btracker-schema=*)
        BTRACKER_SCHEMA="${1#*=}"
        ;;
    --log-file=*)
        LOG_FILE="${1#*=}"
        ;;
    --help|-h|-\?)
        print_help
        exit 0
        ;;
    -*)
        echo "ERROR: '$1' is not a valid option"
        echo
        print_help
        exit 1
        ;;
    *)
        echo "ERROR: '$1' is not a valid argument"
        echo
        print_help
        exit 2
        ;;
    esac
    shift
done

POSTGRES_ACCESS="postgresql://$POSTGRES_USER@$POSTGRES_HOST:$POSTGRES_PORT/haf_block_log?application_name=block_explorer_block_processing"
BLOCK_PROCESSING_JOB_PID=0

REGISTRY_PROBE_ATTEMPTS=${REGISTRY_PROBE_ATTEMPTS:-12}
REGISTRY_PROBE_RETRY_SECONDS=${REGISTRY_PROBE_RETRY_SECONDS:-5}

case "$REGISTRY_PROBE_ATTEMPTS" in
    ''|*[!0-9]*|0) echo "ERROR: REGISTRY_PROBE_ATTEMPTS must be a positive number"; exit 1 ;;
esac

# Asks the HAF application registry who should process the hafbe_app context's blocks.
# The application is registered as haf_block_explorer, the name it locks. Prints one of:
#   driver    registered as haf_block_explorer with an entry procedure that exists
#   broken    registered as haf_block_explorer, but with no entry procedure or one that is
#             gone (e.g. after a failed uninstall)
#   stale     the context is registered under the application's old name, hafbe_app, by an
#             install older than the rename; db/hafbe_app.sql refuses to install over it
#   embedded  another application owns the hafbe_app context and drives it
#   legacy    not in the registry, mostly on a HAF older than the registry (haf#341,
#             1.28.6 and older), where db/hafbe_app.sql skips registration
#
# haf_app_driver.py being on PATH is not enough: the psql base image has shipped it since
# 14-3, and the driver exits before its first range when the registry cannot run the app.
# Under a restart policy that is a container that never processes a block.
#
# Two statements, not one: PostgreSQL resolves relations at plan time, so a query naming
# hafd.applications fails on a HAF without it whatever to_regclass() says. The SQL goes
# through stdin because psql does not substitute :'app' in -c strings. -w: never wait for
# a password on stdin, which holds the SQL.
registry_probe() {
    PGCONNECT_TIMEOUT="${PGCONNECT_TIMEOUT:-5}" \
    psql "$POSTGRES_ACCESS" -X -w -Atq -v ON_ERROR_STOP=on \
        -v app=haf_block_explorer -v old_app=hafbe_app -v context=hafbe_app <<'EOF'
SELECT to_regclass('hafd.applications') IS NOT NULL AS has_registry \gset
\if :has_registry
SELECT CASE
  WHEN EXISTS (
    SELECT 1 FROM hafd.applications
    WHERE name = :'app'
      AND process_procedure IS NOT NULL
      AND to_regprocedure(process_procedure || '(hive.blocks_range)') IS NOT NULL)
  THEN 'driver'
  WHEN EXISTS (SELECT 1 FROM hafd.applications WHERE name = :'app')
  THEN 'broken'
  WHEN EXISTS (
    SELECT 1 FROM hafd.applications
    WHERE name = :'old_app' AND contexts @> ARRAY[ :'context' ]::TEXT[])
  THEN 'stale'
  WHEN EXISTS (
    SELECT 1 FROM hafd.applications
    WHERE name <> :'app' AND contexts @> ARRAY[ :'context' ]::TEXT[])
  THEN 'embedded'
  ELSE 'legacy'
END;
\else
SELECT 'legacy';
\endif
EOF
}

# Sets LOOP to the probe's answer, or to "error" (a query that failed on a live
# connection, e.g. a privilege missing: a retry would not change it) or "unreachable",
# with psql's first error line in PROBE_ERROR. Neither failure falls back to the legacy
# loop: for a context another application drives, that would start a second loop on it.
#
# psql exits 2 when it cannot connect. A database briefly down at start must not decide
# the loop for the container's whole life, so that is retried REGISTRY_PROBE_ATTEMPTS
# times, REGISTRY_PROBE_RETRY_SECONDS apart (about a minute by default); after that the
# restart policy retries. Runs in this shell, not in $( ), so that docker's SIGTERM is
# taken between attempts.
choose_loop() {
    local attempt=0 status errfile
    errfile="$(mktemp)"
    while :; do
        attempt=$((attempt + 1))
        status=0
        LOOP="$(registry_probe 2>"$errfile")" || status=$?
        PROBE_ERROR="$(grep -v '^[[:space:]]*$' "$errfile" | head -n 1 || true)"
        case "$status" in
            0) break ;;
            2) ;;
            *) LOOP="error"; break ;;
        esac
        if [ "$attempt" -ge "$REGISTRY_PROBE_ATTEMPTS" ]; then
            LOOP="unreachable"; break
        fi
        echo "Cannot connect to the database to check the HAF application registry (attempt $attempt of $REGISTRY_PROBE_ATTEMPTS): ${PROBE_ERROR}; retrying"
        sleep "$REGISTRY_PROBE_RETRY_SECONDS" & wait $!
    done
    rm -f "$errfile"
}

# haf_app_driver.py idles on the client side between ranges and calls nothing then, so the
# work that ends the massive sync, which hafbe would otherwise leave to its first LIVE block,
# runs from here while hafbe waits for HAF: after a replay, through HAF's index phase. It never
# runs in the driver's range transaction, whose reads of HAF's tables it would hold locked.
# hafbe_app.prepare_live_switch_idle() does one step per call, in its own transaction, and
# nothing unless hafbe has caught up with HAF near the chain head; it never overlaps the
# driver's range. Once HAF is ready it keeps running the steps that are left, between the
# non-forking ranges of irreversible blocks hafbe processes meanwhile: hafbe switches to forking
# only after the last. Polls every LIVE_SWITCH_PREP_INTERVAL seconds, the first time after one
# interval, and at once after a step; stops when hafbe_app is forking (its first LIVE block did
# the rest) or the driver ($1) is gone. Its server messages (each step's
# [LIVE SWITCH] start and duration NOTICEs) go to the log as they arrive, like the driver's.
LIVE_SWITCH_PREP_INTERVAL=30
live_switch_prep_log() {
    local log_file="$1" line
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        line="$(date -u +%Y-%m-%dT%H:%M:%SZ) live_switch_prep: $line"
        echo "$line"
        if [ -n "$log_file" ] && [ "$log_file" != "STDOUT" ]; then
            echo "$line" >> "$log_file"
        fi
    done
}
live_switch_prep() {
    local driver_pid="$1" log_file="$2" result forking errfile status pause=$LIVE_SWITCH_PREP_INTERVAL
    local access="${POSTGRES_ACCESS%%\?*}?application_name=block_explorer_live_switch_prep"
    errfile="$(mktemp)"
    # the step's messages reach the log through this, not through $(...)
    exec 3>&1
    while :; do
        while [ "$pause" -gt 0 ]; do
            kill -0 "$driver_pid" 2>/dev/null || { rm -f "$errfile"; return 0; }
            sleep 1
            pause=$((pause - 1))
        done
        pause=$LIVE_SWITCH_PREP_INTERVAL
        status=0
        forking="$(psql "$access" -X -w -Atq -v ON_ERROR_STOP=on -c "SELECT hive.app_is_forking('hafbe_app')" 2>"$errfile")" || status=$?
        live_switch_prep_log "$log_file" < "$errfile"
        if [ "$status" -eq 0 ] && [ "$forking" = "t" ]; then
            rm -f "$errfile"
            return 0
        fi
        if [ "$status" -eq 0 ]; then
            # search_path as the driver's process_blocks procedure sets it; the backend gives
            # up on a step once this process is gone. The step's messages are piped, not kept
            # until it ends: a step may run for an hour.
            result="$(PGOPTIONS="${PGOPTIONS:+$PGOPTIONS }-c search_path=${BTRACKER_SCHEMA} -c client_connection_check_interval=10s" \
                psql "$access" -X -w -At -v ON_ERROR_STOP=on \
                -c "SELECT hafbe_app.prepare_live_switch_idle('hafbe_app', '${BTRACKER_SCHEMA}')" \
                2> >(live_switch_prep_log "$log_file" >&3))" || status=$?
            [ "$status" -eq 0 ] && [ -n "$result" ] && pause=0
        fi
    done
}

# The generic HAF block-processing driver (haf#341) runs the registered
# hafbe_app.process_blocks procedure per delivered range (hafbe_app plus the
# embedded balance tracker context) and idles on its own connection between
# blocks. It ships with the psql base image. exec it from this shell, before the
# cleanup trap and the background job below, so that it takes this process's
# place (PID 1 in the container) and receives SIGTERM itself. The driver writes
# the optional log file and stamps its own timestamps.
run_driver() {
    local n_blocks="$1" log_file="$2"
    local limit_arg=() parallel_arg=()
    [ "$n_blocks" != "null" ] && limit_arg=(--stop-at-block="$n_blocks")
    # A value that is not a positive integer falls back to the serial path rather than
    # stopping the container.
    case "$BTRACKER_SYNC_PARALLELISM" in
        ''|*[!0-9]*|0)
            echo "WARNING: BTRACKER_SYNC_PARALLELISM='$BTRACKER_SYNC_PARALLELISM' is not a positive integer; using 1"
            BTRACKER_SYNC_PARALLELISM=1
            ;;
    esac
    if [ "$BTRACKER_SYNC_PARALLELISM" -gt 1 ]; then
        # btracker_parallel.py reads both itself; PYTHONPATH is how the driver's
        # --process-python import finds it. btracker_process_blocks, which
        # hafbe_app.log_and_process_blocks still calls, skips the range the processor
        # groups already applied in the driver's transaction.
        export BTRACKER_SYNC_PARALLELISM BTRACKER_SCHEMA
        export PYTHONPATH="${BTRACKER_SCRIPTS_DIR}${PYTHONPATH:+:${PYTHONPATH}}"
        parallel_arg=(--process-python=btracker_parallel:process_blocks)
    fi
    echo "Balance tracker massive-sync parallelism: $BTRACKER_SYNC_PARALLELISM"
    date -uIseconds > /tmp/block_processing_startup_time.txt
    # the exec below keeps this PID for the driver
    live_switch_prep "$$" "$log_file" &
    # the driver appends to the log file itself (STDOUT = none)
    exec haf_app_driver.py --app=haf_block_explorer --postgres-url="$POSTGRES_ACCESS" --lock=haf_block_explorer --log-file="$log_file" "${limit_arg[@]}" "${parallel_arg[@]}"
}

# Execs the driver, exits, or returns when the legacy CALL main() loop is the one to run.
select_loop() {
    trap 'exit 143' TERM INT
    choose_loop
    trap - TERM INT
    case "$LOOP" in
        driver)
            if command -v haf_app_driver.py >/dev/null 2>&1; then
                echo "haf_block_explorer is registered in the HAF application registry; running haf_app_driver.py"
                run_driver "$@"
            fi
            echo "WARNING: haf_app_driver.py not found, falling back to the legacy CALL main() loop"
            ;;
        broken)
            echo "ERROR: haf_block_explorer is in the HAF application registry, but its entry procedure"
            echo "       (hafbe_app.process_blocks) is missing. Reinstall haf_block_explorer"
            echo "       (scripts/install_app.sh)."
            exit 1
            ;;
        stale)
            echo "ERROR: the hafbe_app context is registered in the HAF application registry as"
            echo "       application hafbe_app, not haf_block_explorer. Replay haf_block_explorer from"
            echo "       scratch, or run SELECT hive.app_unregister('hafbe_app'); and reinstall"
            echo "       haf_block_explorer (scripts/install_app.sh)."
            exit 1
            ;;
        embedded)
            # Its loop already processes this context; a second one must not.
            echo "ERROR: the hafbe_app context belongs to another application in the HAF application"
            echo "       registry, whose block processing drives it. Not starting a second loop."
            exit 1
            ;;
        error)
            echo "ERROR: could not read the HAF application registry: ${PROBE_ERROR}"
            exit 1
            ;;
        unreachable)
            echo "ERROR: could not connect to the database to check the HAF application registry: ${PROBE_ERROR}"
            exit 1
            ;;
        legacy)
            echo "WARNING: the HAF application registry does not list haf_block_explorer (a HAF older than the"
            echo "         registry, 1.28.6 and older, has none); running the legacy CALL main() loop"
            ;;
        *)
            echo "ERROR: unexpected answer from the HAF application registry probe: '$LOOP'"
            exit 1
            ;;
    esac
}

select_loop "$PROCESS_BLOCK_LIMIT" "$LOG_FILE"

# shellcheck disable=SC2317
cleanup () {
  echo "Performing a cleanup - attempting to trigger app shutdown..."

  psql "$POSTGRES_ACCESS" -v "ON_ERROR_STOP=on" -c "\timing" -c "SELECT hafbe_app.stopProcessing();"

  echo "hafbe shutdown trigerred."

  echo "Waiting for hafbe block processing finish..."
  [ "$BLOCK_PROCESSING_JOB_PID" -eq 0 ] || wait $BLOCK_PROCESSING_JOB_PID || true
  echo "hafbe block processing finished."

  echo "Cleanup actions done."
}


# https://gist.github.com/CMCDragonkai/e2cde09b688170fb84268cafe7a2b509
# If we do `trap cleanup INT QUIT TERM` directly, then using `exit` command anywhere
# in the script will exit the script without triggering the cleanup
trap 'exit' INT QUIT TERM
trap cleanup EXIT


process_blocks() {
{
    local n_blocks="${1:-null}"
    local log_file="${2:-}"
    echo "Log file: $log_file"

    if command -v ts > /dev/null 2>&1; then
      timestamper="ts '%Y-%m-%d %H:%M:%.S'"
    elif command -v tai64nlocal > /dev/null 2>&1; then
      timestamper="tai64n | tai64nlocal"
    else
      timestamper="cat"
    fi

    # save off the startup time for use in health checks
    date -uIseconds > /tmp/block_processing_startup_time.txt

    if [[ "$log_file" == "STDOUT" ]]; then
        run_with_reconnect.sh -- psql "$POSTGRES_ACCESS" -v "ON_ERROR_STOP=on" -c "\timing" -c "SET temp_buffers = '16MB';" -c "SET SEARCH_PATH TO ${BTRACKER_SCHEMA};" -c "CALL hafbe_app.main('hafbe_app', '${BTRACKER_SCHEMA}', $n_blocks);"
    else
        run_with_reconnect.sh -- psql "$POSTGRES_ACCESS" -v "ON_ERROR_STOP=on" -c "\timing" -c "SET temp_buffers = '16MB';" -c "SET SEARCH_PATH TO ${BTRACKER_SCHEMA};" -c "CALL hafbe_app.main('hafbe_app', '${BTRACKER_SCHEMA}', $n_blocks);" 2>&1 | tee -i >(eval "$timestamper" > "$log_file")
    fi

} &
BLOCK_PROCESSING_JOB_PID=$!

echo "waiting for job finish: $BLOCK_PROCESSING_JOB_PID."
local status=0
wait $BLOCK_PROCESSING_JOB_PID || status=$?
return ${status}
}

process_blocks "$PROCESS_BLOCK_LIMIT" "$LOG_FILE"

