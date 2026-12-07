#!/usr/bin/env bash
# =============================================================================
# HAF Block Explorer: comment operations use the comment-search index
# =============================================================================
#
# Runs comment_operations_plan.sql against a database with hafbe synced and the
# hive_operations_comment_search_* indexes built: the queries of
# hafbe_backend.get_comment_operations and get_comment_operations_count, planned
# as generic plans, read hafd.operations through
# hive_operations_comment_search_permlink_author. Nothing is changed.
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

Checks that the comment operations queries use the comment-search index in generic plans.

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

if ! output="$(psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -f "$SCRIPT_DIR/comment_operations_plan.sql" 2>&1)"; then
    echo "$output"
    echo "FAILED"
    exit 1
fi
echo "$output"
echo "PASSED"
