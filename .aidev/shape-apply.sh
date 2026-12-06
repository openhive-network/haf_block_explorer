#!/usr/bin/env bash
# performance.shape.apply (.aidev/project.yaml): installs this tree's database code
# (haf_block_explorer, and the balance tracker and reputation tracker submodules it
# installs into hafbe_bal and reptracker_app) on a copy of the db-shape, the way
# scripts/install_app.sh installs it, with l2_framework's tables only.
#
#   AIDEV_DB_SHAPE_PSQL=<psql invocation reading SQL on stdin> .aidev/shape-apply.sh
#
# The shape server has no network, so install_app.sh cannot be given a DSN: it runs
# unchanged from a scratch copy of the sources with .aidev/shape-psql.sh first on
# PATH as `psql`, which feeds each of its psql calls to $AIDEV_DB_SHAPE_PSQL on
# stdin. The files, their order and the statements between them are install_app.sh's
# own, with these stubs in the copy:
#   - db/builtin_roles.sql (all three apps) is empty, as in .aidev/run-checks.sh: the
#     shape restores the source's roles;
#   - db/hafbe_app.sql, the balance tracker's db/btracker_app.sql and the reputation
#     tracker's db/reptracker_app.sql are empty: they create each app's HAF context,
#     its tables and its block-processing procedures, and decide that from
#     hafd.contexts, which a shape restores without rows. The shape already carries
#     the source's tables with their statistics, which are what the plans need, and
#     no API statement calls the processing procedures. The copy of db/hafbe_app.sql
#     keeps the CREATE TABLE of the tables added since the shape was captured
#     (hafbe_app.wallet_stats_by_day, hafbe_app.witness_votes_cache_state,
#     hafbe_app.witness_votes_change_by_cause, its _state and _start), empty and without
#     statistics, and the copy of db/btracker_app.sql keeps the asset_table seed and
#     retry_history_tables_freeze(), which the balance tracker's installer needs;
#   - the balance tracker's db/order_stats_rollups.sql and db/withdraw_delayed_vests.sql
#     are empty, as in its own .aidev/shape-apply.sh: they create and register tables
#     in the HAF context the shape restores without rows;
#   - install_app.sh's call of hafbe_app.register_haf_indexes_before_index_phase()
#     (defined in db/hafbe_app.sql) is dropped: the shape registers no HAF index;
#   - db/drop_proposal_payments.sql is empty: it unregisters and drops the
#     proposal_payments ledger of installs made before it was removed, through the HAF
#     context the shape restores without rows, and no API statement reads the table;
#   - the version files are written here (a workflow checkout may have no git
#     metadata for the submodules), as in .aidev/run-checks.sh;
#   - l2_framework's scripts/install_app.sh creates only schema l2, its role type and
#     its authority tables and indexes (empty, without statistics: the shape was
#     captured without l2_framework), which the authority helpers read. Its context,
#     roles and block processing are not installed. The shape's source has no
#     l2_framework roles (and roles are cluster-wide on the shape server, so the copy
#     does not create them): the tables keep the applying role as owner and
#     hafbe_user is granted their SELECT directly, not through l2_framework_user.
# Everything else (types, views, backend and endpoint functions, grants) installs
# as install_app.sh installs it.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${AIDEV_DB_SHAPE_PSQL:?set by aidev db shape: the psql invocation reaching the shape copy}"
: "${AIDEV_DB_SHAPE_DATABASE:?set by aidev db shape: the shape copy psql reaches}"

for m in btracker reptracker l2_framework; do
    if [ ! -f "submodules/$m/scripts/install_app.sh" ]; then
        echo "submodules/$m is not checked out: the install needs all three submodules" >&2
        exit 1
    fi
done

stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/submodules"
cp -r db backend endpoints scripts "$stage/"
cp -r submodules/btracker submodules/reptracker submodules/l2_framework "$stage/submodules/"
for d in "$stage" "$stage/submodules/btracker" "$stage/submodules/reptracker"; do
    echo "-- the app's roles are restored with the shape" > "$d/db/builtin_roles.sql"
    printf '#!/bin/sh\n# versions are written by .aidev/shape-apply.sh\n' > "$d/scripts/generate_version_sql.sh"
done
for f in db/hafbe_app.sql submodules/btracker/db/btracker_app.sql submodules/reptracker/db/reptracker_app.sql; do
    echo "-- the shape carries this app's tables and statistics (.aidev/shape-apply.sh)" > "$stage/$f"
done
echo "-- the proposal_payments upgrade drop does not run on the shape (.aidev/shape-apply.sh)" \
    > "$stage/db/drop_proposal_payments.sql"
# The install's last step registers HAF table indexes through db/hafbe_app.sql's
# register_haf_indexes_before_index_phase(), which the stub leaves out: the shape
# registers no index, so the copy drops the call.
sed -i '/hafbe_app\.register_haf_indexes_before_index_phase()/d' "$stage/scripts/install_app.sh"
if grep -q "register_haf_indexes_before_index_phase" "$stage/scripts/install_app.sh"; then
    echo "scripts/install_app.sh calls register_haf_indexes_before_index_phase in an unexpected form: update .aidev/shape-apply.sh" >&2
    exit 1
fi
for f in db/order_stats_rollups.sql db/withdraw_delayed_vests.sql; do
    echo "-- this table is registered in the HAF context the shape restores without rows (.aidev/shape-apply.sh)" \
        > "$stage/submodules/btracker/$f"
done
# The balance tracker's backend/shared/nai_types.sql checks its NAI constants against
# asset_table, which btracker_app.sql seeds and the shape restores empty: keep the
# seed. (The copy's heaps are restored from the shape after the install, so the rows
# do not outlive it.)
# install_app.sh loads btracker_app.sql twice, hence ON CONFLICT.
sed -n '/INSERT INTO asset_table/,/;/p' submodules/btracker/db/btracker_app.sql \
    | sed 's/;[[:space:]]*$/ ON CONFLICT DO NOTHING;/' >> "$stage/submodules/btracker/db/btracker_app.sql"
if ! grep -q "INSERT INTO asset_table" "$stage/submodules/btracker/db/btracker_app.sql"; then
    echo "submodules/btracker/db/btracker_app.sql no longer seeds asset_table: update .aidev/shape-apply.sh" >&2
    exit 1
fi
# retry_history_tables_freeze and finalize_massive_sync_restore_indexes, which
# btracker_app.sql defines after the shape's capture and the balance tracker's
# install_app.sh then grants EXECUTE on: keep their definitions (plpgsql, their
# bodies are not checked here).
for fn in retry_history_tables_freeze finalize_massive_sync_restore_indexes; do
    {
        echo "SET ROLE btracker_owner;"
        sed -n "/^CREATE OR REPLACE FUNCTION $fn(/,/^\\\$\\\$;/p" submodules/btracker/db/btracker_app.sql
        echo "RESET ROLE;"
    } >> "$stage/submodules/btracker/db/btracker_app.sql"
    if ! grep -q "^CREATE OR REPLACE FUNCTION $fn(" "$stage/submodules/btracker/db/btracker_app.sql"; then
        echo "submodules/btracker/db/btracker_app.sql no longer defines $fn: update .aidev/shape-apply.sh" >&2
        exit 1
    fi
done
# The tables hafbe_app.sql adds after the shape was captured are not in the shape:
# create them (empty, without statistics) so the functions that read them can run.
{
    echo "SET ROLE hafbe_owner;"
    sed -n '/CREATE TABLE hafbe_app.wallet_stats_by_day/,/);/p' db/hafbe_app.sql \
        | sed 's/CREATE TABLE /CREATE TABLE IF NOT EXISTS /'
    sed -n '/CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_cache_state/,/);/p' db/hafbe_app.sql
    sed -n '/CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_change_by_cause (/,/);/p' db/hafbe_app.sql
    sed -n '/CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_change_by_cause_state/,/);/p' db/hafbe_app.sql
    sed -n '/CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_change_by_cause_start/,/);/p' db/hafbe_app.sql
    echo "RESET ROLE;"
} >> "$stage/db/hafbe_app.sql"
for t in wallet_stats_by_day witness_votes_cache_state witness_votes_change_by_cause witness_votes_change_by_cause_state \
         witness_votes_change_by_cause_start; do
    if ! grep -q "CREATE TABLE IF NOT EXISTS hafbe_app.$t" "$stage/db/hafbe_app.sql"; then
        echo "db/hafbe_app.sql no longer creates hafbe_app.$t: update .aidev/shape-apply.sh" >&2
        exit 1
    fi
done
# l2_framework's tables, from its db/l2_framework_app.sql (see the header).
l2_app_sql=submodules/l2_framework/db/l2_framework_app.sql
{
    echo "CREATE SCHEMA IF NOT EXISTS l2;"
    echo "SET search_path TO l2;"
    sed -n '1,/^\$\$;/p' "$l2_app_sql"
    sed -n '/CREATE TABLE IF NOT EXISTS authority_/,/);/p' "$l2_app_sql"
    sed -n '/^CREATE INDEX IF NOT EXISTS idx_authority/,/;/p' "$l2_app_sql"
    echo "GRANT USAGE ON SCHEMA l2 TO hafbe_user;"
    echo "GRANT SELECT ON ALL TABLES IN SCHEMA l2 TO hafbe_user;"
} > "$stage/submodules/l2_framework/shape_tables.sql"
if [ "$(grep -c "CREATE TABLE IF NOT EXISTS authority_\|CREATE TYPE authority_role" "$stage/submodules/l2_framework/shape_tables.sql")" != 4 ]; then
    echo "$l2_app_sql no longer creates l2's role type and three authority tables as expected: update .aidev/shape-apply.sh" >&2
    exit 1
fi
cat > "$stage/submodules/l2_framework/scripts/install_app.sh" <<'SH'
#!/bin/sh
# l2_framework on the shape: its tables only (.aidev/shape-apply.sh)
psql -f "$(dirname "$0")/../shape_tables.sql"
SH
# The same for hafbe_app.account_ops_count, whose DO block also fills and registers
# it in the HAF context the shape restores without rows: the copy keeps only its
# CREATE TABLE.
ops_count_sql="$stage/db/process_account_ops_count.sql"
sed -i '/^DO \$\$/,/^\$\$;/d' "$ops_count_sql"
{
    echo "SET ROLE hafbe_owner;"
    sed -n '/CREATE TABLE hafbe_app.account_ops_count/,/);/p' db/process_account_ops_count.sql \
        | sed 's/CREATE TABLE /CREATE TABLE IF NOT EXISTS /'
    echo "RESET ROLE;"
} >> "$ops_count_sql"
if grep -q '^DO \$\$' "$ops_count_sql" || ! grep -q "CREATE TABLE IF NOT EXISTS hafbe_app.account_ops_count" "$ops_count_sql"; then
    echo "db/process_account_ops_count.sql no longer creates hafbe_app.account_ops_count in one DO block: update .aidev/shape-apply.sh" >&2
    exit 1
fi
hash="$(git rev-parse HEAD 2>/dev/null || echo aidev)"
echo "TRUNCATE TABLE hafbe_app.version; INSERT INTO hafbe_app.version(git_hash) VALUES ('$hash');" \
    > "$stage/scripts/set_version_in_sql.pgsql"
for m in btracker reptracker; do
    hash="$(git -C "submodules/$m" rev-parse HEAD 2>/dev/null || echo aidev)"
    echo "TRUNCATE TABLE version; INSERT INTO version(git_hash) VALUES ('$hash');" \
        > "$stage/submodules/$m/scripts/set_version_in_sql.pgsql"
done
mkdir "$stage/bin"
ln -s "$PWD/.aidev/shape-psql.sh" "$stage/bin/psql"

shape_psql=()
eval "shape_psql=($AIDEV_DB_SHAPE_PSQL)"
# A shape restores every schema and object owned by postgres (pg_dump --no-owner),
# and the installers replace functions and types as each app's owner role. The
# schemas cannot be dropped as HAfAH's are (they hold the tables whose statistics the
# plans need), so give each app's schemas and objects back to the owner role they
# have in production, and let the app roles create schemas in the copy.
# The balance tracker's views and functions read columns and a table its
# btracker_app.sql defines after the shape's capture: add them first, catalog only
# (nullable, no rewrite, no statistics), with HAF's event triggers on registered
# tables off (replica role), as the balance tracker's own .aidev/shape-apply.sh does.
"${shape_psql[@]}" -v ON_ERROR_STOP=1 -v db="$AIDEV_DB_SHAPE_DATABASE" <<'SQL'
SET client_min_messages = warning;
GRANT CREATE, CONNECT ON DATABASE :"db" TO hafbe_owner, hafbe_user, btracker_owner, btracker_user, reptracker_owner, reptracker_user;
SET session_replication_role = replica;
ALTER TABLE hafbe_bal.account_balance_history ADD COLUMN IF NOT EXISTS op_type_id SMALLINT;
ALTER TABLE hafbe_bal.account_savings_history ADD COLUMN IF NOT EXISTS op_type_id SMALLINT;
CREATE TABLE IF NOT EXISTS hafbe_bal.balance_totals
  (nai SMALLINT NOT NULL, holders BIGINT NOT NULL, total NUMERIC NOT NULL, CONSTRAINT pk_balance_totals PRIMARY KEY (nai));
RESET session_replication_role;
DO $$
DECLARE
  r RECORD;
  owner_of CONSTANT JSONB := '{
    "hafbe_app": "hafbe_owner", "hafbe_backend": "hafbe_owner", "hafbe_endpoints": "hafbe_owner",
    "hafbe_bal": "btracker_owner", "btracker_backend": "btracker_owner", "btracker_endpoints": "btracker_owner",
    "reptracker_app": "reptracker_owner", "reptracker_backend": "reptracker_owner", "reptracker_endpoints": "reptracker_owner"
  }';
BEGIN
  FOR r IN SELECT n.nspname, owner_of ->> n.nspname AS owner FROM pg_namespace n WHERE owner_of ? n.nspname LOOP
    EXECUTE format('ALTER SCHEMA %I OWNER TO %I', r.nspname, r.owner);
  END LOOP;
  FOR r IN
    SELECT c.oid::regclass AS obj, owner_of ->> n.nspname AS owner,
           CASE c.relkind WHEN 'v' THEN 'VIEW' WHEN 'm' THEN 'MATERIALIZED VIEW' WHEN 'S' THEN 'SEQUENCE' WHEN 'f' THEN 'FOREIGN TABLE' ELSE 'TABLE' END AS kind
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE owner_of ? n.nspname AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO %I', r.kind, r.obj, r.owner);
  END LOOP;
  FOR r IN
    SELECT p.oid::regprocedure AS obj, owner_of ->> n.nspname AS owner, CASE p.prokind WHEN 'p' THEN 'PROCEDURE' WHEN 'a' THEN 'AGGREGATE' ELSE 'FUNCTION' END AS kind
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE owner_of ? n.nspname
  LOOP
    EXECUTE format('ALTER %s %s OWNER TO %I', r.kind, r.obj, r.owner);
  END LOOP;
  FOR r IN
    SELECT t.oid::regtype AS obj, owner_of ->> n.nspname AS owner
    FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
    WHERE owner_of ? n.nspname AND t.typtype IN ('c', 'e', 'd', 'r') AND (t.typrelid = 0 OR (SELECT relkind FROM pg_class WHERE oid = t.typrelid) = 'c')
  LOOP
    EXECUTE format('ALTER TYPE %s OWNER TO %I', r.obj, r.owner);
  END LOOP;
END $$;
SQL

(cd "$stage" && PATH="$stage/bin:$PATH" HAF_INSTALL_LOCK_HELD=1 bash scripts/install_app.sh --log-file=STDOUT)
