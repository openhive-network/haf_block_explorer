-- noqa: disable=CP03
/**
 * HAF Block Explorer Core Application Schema
 * ==========================================
 *
 * This file defines the core HAF Block Explorer application, including:
 * - HAF context registration and synchronization stages
 * - All database tables for tracking block/witness/account data
 * - Control functions for application lifecycle
 * - Block processing dispatch functions
 * - Index creation for API performance
 *
 * Table Groups:
 * -------------
 * 1. CONTROL TABLES
 *    - app_status: Processing control flag and timing info
 *    - version: Schema version tracking (git hash)
 *
 * 2. BLOCK OPERATIONS
 *    - block_operations: Aggregated operation counts per block/type
 *
 * 3. ACCOUNT PARAMETERS
 *    - account_parameters: Account metadata cache (voting, mining, recovery)
 *    - wallet_stats_by_day: Daily count of newly created accounts
 *    - account_ops_count: Operation count per account (db/process_account_ops_count.sql)
 *
 * 4. WITNESS VOTES & PROXIES
 *    - witness_votes_history: Complete vote change history
 *    - current_witness_votes: Current active witness votes
 *    - account_proxies_history: Complete proxy change history
 *    - current_account_proxies: Current proxy assignments
 *
 * 4a. PROPOSALS
 *    - proposal_votes_history: Complete proposal vote change history
 *    - current_proposal_votes: Current active proposal votes
 *    - current_proposals: Proposal metadata (create/update/remove state)
 *
 * 5. TRANSACTION STATISTICS
 *    - transaction_stats_by_month: Monthly aggregated transaction stats
 *    - transaction_stats_by_day: Daily aggregated transaction stats
 *
 * 5a. OPERATION TYPE STATISTICS
 *    - operation_type_stats_by_month: Monthly aggregated op-type counts
 *    - operation_type_stats_by_day: Daily aggregated op-type counts
 *
 * 6. WITNESS STATISTICS
 *    - current_witnesses: Witness metadata (url, price feed, version, etc.)
 *
 * 7. SYNC LOGGING
 *    - sync_time_logs: Performance metrics for block processing
 *
 * 8. CACHE TABLES (LIVE stage only)
 *    - account_vest_stats_cache: Cached vest statistics per account
 *    - witness_votes_cache: Cached witness vote counts
 *    - witness_rank_cache: Cached witness rankings
 *    - witness_votes_change_cache: Cached daily vote changes
 *    - proposal_vote_stats_cache: Cached stake-weighted proposal vote totals
 *    - witness_votes_change_by_cause: Witness vote change by cause, today and 7 days
 *    - witness_votes_change_by_cause_start: Witness votes and rank at each window's start
 *
 * HAF Synchronization Stages:
 * ---------------------------
 * - MASSIVE_PROCESSING: Initial sync, processes blocks in batches of 10000
 * - LIVE: Real-time sync, processes blocks one at a time
 *
 * Processing Flow:
 * ----------------
 * 1. main() starts the application loop (handles both hafbe + btracker contexts)
 * 2. log_and_process_blocks() orchestrates timing and both processors
 * 3. process_blocks() dispatches to massive or single processing
 * 4. Individual process_* functions handle specific data types
 *
 * Account authorities (owner/active/posting/memo) are read from the l2_framework
 * app's l2.authority_* tables (backend/endpoint_helpers/authority.sql), so
 * l2_framework must be installed first.
 *
 * @see builtin_roles.sql for database role definitions
 * @see db/process_*.sql files for individual processing logic
 */

SET ROLE hafbe_owner;

-- ============================================================================
-- REQUIRED APPLICATIONS
-- ============================================================================
-- Checked from the catalogs, which need no privilege on the l2 schema, so the
-- failure names the missing application rather than a relation.
DO $$
BEGIN
  IF NOT hive.app_context_exists('l2') OR (
    SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'l2' AND c.relname IN ('authority_threshold', 'authority_key', 'authority_account')
  ) <> 3 THEN
    RAISE EXCEPTION 'haf_block_explorer requires the l2_framework application (context and schema l2 with its authority tables): install l2_framework first';
  END IF;
END
$$;

-- ============================================================================
-- SCHEMA AND TABLE CREATION
-- ============================================================================

DO $$
  DECLARE synchronization_stages hive.application_stages;
BEGIN
  -- Check if context already exists - if so, skip table creation
  IF hive.app_context_exists('hafbe_app') THEN
    RAISE NOTICE 'Context hafbe_app already exists, skipping table creation';
    RETURN;
  END IF;

  CREATE SCHEMA IF NOT EXISTS hafbe_app AUTHORIZATION hafbe_owner;

  synchronization_stages := ARRAY[hive.stage( 'MASSIVE_PROCESSING', 101, 10000, '20 seconds' ), hive.live_stage()]::hive.application_stages;

  PERFORM hive.app_create_context(
     _name =>'hafbe_app',
     _schema => 'hafbe_app',
     _is_forking => current_setting('custom.is_forking')::BOOLEAN,
     _stages => synchronization_stages
  );

  RAISE NOTICE 'Attempting to create an application schema tables...';

  -- Register state providers for hafbe_app
  PERFORM hive.app_state_provider_import('METADATA', 'hafbe_app');

  ------------- CONTROL TABLES ----------------

  /*
   * app_status: Processing control and timing state
   * ------------------------------------------------
   * Single-row table controlling the main processing loop lifecycle.
   * Used by scripts/process_blocks.sh to start/stop block processing.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.app_status (
    continue_processing   BOOLEAN   NULL,  -- FALSE signals main loop to exit gracefully
    started_processing_at TIMESTAMP NULL,  -- When current processing session began
    last_reported_at      TIMESTAMP NULL,  -- Last progress report timestamp (for timing)
    if_hf11               BOOLEAN   NULL,  -- TRUE after hardfork 11 has been processed
    blocksearch_indexes   BOOLEAN   NOT NULL DEFAULT FALSE  -- TRUE to create optional block search indexes
  );

  INSERT INTO hafbe_app.app_status (continue_processing, started_processing_at, last_reported_at, if_hf11, blocksearch_indexes)
  VALUES (TRUE, NULL, NULL, FALSE, FALSE);

  /*
   * version: Schema version tracking
   * --------------------------------
   * Stores the git hash of the deployed schema for debugging and audit.
   * Updated by scripts/set_version_in_sql.pgsql during deployment.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.version (
    git_hash TEXT NULL  -- Git commit hash of deployed schema version
  );

  INSERT INTO hafbe_app.version VALUES('unspecified (generate and apply set_version_in_sql.pgsql)');

  -- Insert-only and insert-mostly history tables are created WITH a small
  -- autovacuum_vacuum_insert_scale_factor (hafd.account_operations has 0.005):
  -- the default 0.2 waits for another fifth of the table to be inserted, which
  -- for block_operations is years of live sync. autovacuum_freeze_min_age = 0
  -- freezes each page on that visit, so the tables stay all-visible (index-only
  -- scans skip the heap) and the anti-wraparound vacuum has nothing left to do.

  ------------- BLOCK OPERATIONS ----------------

  /*
   * block_operations: Aggregated operation counts per block
   * -------------------------------------------------------
   * Pre-computed counts of each operation type per block for fast API queries.
   * Populated by process_block_operations() during block sync.
   * Used by get_op_count_in_block() and block statistics endpoints.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.block_operations (
    block_num  INT NOT NULL,  -- Block number containing the operations
    op_type_id INT NOT NULL,  -- Operation type ID (from hive.operation_types)
    op_count   INT NOT NULL   -- Count of this operation type in the block
  ) WITH (autovacuum_vacuum_insert_scale_factor = 0.005, autovacuum_freeze_min_age = 0);

  PERFORM hive.app_register_table( 'hafbe_app', 'block_operations', 'hafbe_app' );

  ------------- ACCOUNT PARAMETERS ----------------

  /*
   * account_parameters: Account metadata cache
   * ------------------------------------------
   * Stores computed account properties extracted from various operations.
   * Populated by process_account_stats() during block sync.
   *
   * NULL HANDLING: Columns allow NULL to indicate "unknown/not yet processed".
   * API layer uses COALESCE with hafbe_backend constants to provide defaults:
   *   - hafbe_backend.default_can_vote()
   *   - hafbe_backend.default_mined()
   *   - hafbe_backend.default_recovery_account()
   *   - hafbe_backend.default_timestamp()
   *   - hafbe_backend.default_pending_claimed_accounts()
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.account_parameters (
    account                  INT       NOT NULL,  -- Account ID (FK to hive.accounts_view)
    can_vote                 BOOLEAN   NULL,      -- FALSE if decline_voting_rights was set
    mined                    BOOLEAN   NULL,      -- TRUE if account was created via PoW mining
    recovery_account         TEXT      NULL,      -- Designated recovery account name
    last_account_recovery    TIMESTAMP NULL,      -- When account was last recovered
    created                  TIMESTAMP NULL,      -- Account creation timestamp
    pending_claimed_accounts INT       NULL,      -- Unclaimed account creation tokens

    CONSTRAINT pk_account_parameters PRIMARY KEY (account)
  );

  PERFORM hive.app_register_table( 'hafbe_app', 'account_parameters', 'hafbe_app' );

  ------------- WITNESS VOTES & PROXIES ----------------

  /*
   * witness_votes_history: Complete witness vote change history
   * -----------------------------------------------------------
   * Append-only log of all witness vote changes (approvals and removals).
   * Used by get_witness_votes_history() for vote timeline queries.
   * Populated by process_witness_votes() during block sync.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_history (
    witness_id INT     NOT NULL,  -- Witness account ID being voted for
    voter_id   INT     NOT NULL,  -- Account ID casting the vote
    approve    BOOLEAN NOT NULL,  -- TRUE=vote added, FALSE=vote removed
    source_op  BIGINT  NOT NULL   -- Operation ID that triggered this change
  ) WITH (autovacuum_vacuum_insert_scale_factor = 0.005, autovacuum_freeze_min_age = 0);
  PERFORM hive.app_register_table( 'hafbe_app', 'witness_votes_history', 'hafbe_app' );

  /*
   * current_witness_votes: Current active witness votes
   * ----------------------------------------------------
   * Snapshot of currently active votes (only approved, not removed).
   * Updated via UPSERT/DELETE by process_witness_votes().
   * Used by get_witness_voters() and vote count queries.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.current_witness_votes (
    voter_id   INT    NOT NULL,  -- Account ID that cast the vote
    witness_id INT    NOT NULL,  -- Witness account ID being voted for
    source_op  BIGINT NOT NULL,  -- Operation ID of the vote

    CONSTRAINT pk_current_witness_votes PRIMARY KEY (voter_id, witness_id)
  );
  PERFORM hive.app_register_table( 'hafbe_app', 'current_witness_votes', 'hafbe_app' );

  /*
   * account_proxies_history: Complete proxy change history
   * ------------------------------------------------------
   * Append-only log of all proxy setting changes.
   * Used by get_account_proxy_history() for proxy timeline queries.
   * Populated by process_witness_votes() during block sync.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.account_proxies_history (
    account_id INT     NOT NULL,  -- Account ID setting the proxy
    proxy_id   INT     NOT NULL,  -- Account ID being set as proxy
    proxy      BOOLEAN NOT NULL,  -- TRUE=proxy set, FALSE=proxy cleared
    source_op  BIGINT  NOT NULL   -- Operation ID that triggered this change
  ) WITH (autovacuum_vacuum_insert_scale_factor = 0.005, autovacuum_freeze_min_age = 0);
  PERFORM hive.app_register_table( 'hafbe_app', 'account_proxies_history', 'hafbe_app' );

  /*
   * current_account_proxies: Current proxy assignments
   * --------------------------------------------------
   * Snapshot of currently active proxy relationships.
   * One account can have at most one proxy (enforced by PK).
   * Updated via UPSERT/DELETE by process_witness_votes().
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.current_account_proxies (
    account_id INT    NOT NULL,  -- Account ID that delegated voting
    proxy_id   INT    NOT NULL,  -- Account ID receiving delegated votes
    source_op  BIGINT NOT NULL,  -- Operation ID of the proxy assignment

    CONSTRAINT pk_current_account_proxies PRIMARY KEY (account_id)
  );
  PERFORM hive.app_register_table( 'hafbe_app', 'current_account_proxies', 'hafbe_app' );

  ------------- PROPOSALS ----------------

  /*
   * proposal_votes_history: Complete proposal vote change history
   * -------------------------------------------------------------
   * Append-only log of all proposal vote changes (approvals and removals).
   * One row per (voter, proposal) pair per update_proposal_votes_operation,
   * since each op may target multiple proposals via its proposal_ids array.
   * Used by get_proposal_votes_history() for vote timeline queries.
   * Populated by process_proposals() during block sync (the unified
   * row-by-row processor; see db/process_proposals.sql).
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.proposal_votes_history (
    proposal_id INT     NOT NULL,
    voter_id    INT     NOT NULL,
    approve     BOOLEAN NOT NULL,
    source_op   BIGINT  NOT NULL
  ) WITH (autovacuum_vacuum_insert_scale_factor = 0.005, autovacuum_freeze_min_age = 0);
  PERFORM hive.app_register_table( 'hafbe_app', 'proposal_votes_history', 'hafbe_app' );

  /*
   * current_proposals: proposal metadata mirror
   * -------------------------------------------
   * One row per proposal, INSERTed at create_proposal+proposal_fee pairing.
   * `removed` is the only mutable lifecycle flag; rows are NEVER deleted so
   * historical joins (vote history / payments) stay intact. daily_pay is the
   * raw precision-3 HBD amount (milli-HBD).
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.current_proposals (
    proposal_id INT       NOT NULL,
    creator_id  INT       NOT NULL,
    receiver_id INT       NOT NULL,
    start_date  TIMESTAMP NOT NULL,
    end_date    TIMESTAMP NOT NULL,
    daily_pay   BIGINT    NOT NULL,  -- HBD amount in precision-3 units (milli-HBD)
    subject     TEXT      NOT NULL,
    permlink    TEXT      NOT NULL,
    removed     BOOLEAN   NOT NULL DEFAULT FALSE,
    paid_amount BIGINT    NOT NULL DEFAULT 0,  -- running total of DHF payments (milli-HBD)
    source_op   BIGINT    NOT NULL,  -- op id of the latest create/update affecting this row

    CONSTRAINT pk_current_proposals PRIMARY KEY (proposal_id)
  );
  PERFORM hive.app_register_table( 'hafbe_app', 'current_proposals', 'hafbe_app' );

  /*
   * current_proposal_votes: active proposal approvals
   * -------------------------------------------------
   * Currently-active approve rows. UPSERTed by update_proposal_votes_operation
   * handling in process_proposals; explicitly deleted when a proposal is
   * removed or when a voter loses voting rights / has their account expired.
   * Backs /proposals/votes and proposal_vote_stats_cache refresh.
   * process_proposal_vote_op only inserts here for proposals that exist and are
   * not removed (mirroring hived, which skips votes for nonexistent/removed
   * proposals -- common in pre-HF28 history). The FK to current_proposals is
   * therefore a backstop that should never fire, not the primary enforcement;
   * ON DELETE CASCADE is a defensive guard if a proposal row is ever deleted.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.current_proposal_votes (
    voter_id    INT    NOT NULL,
    proposal_id INT    NOT NULL,
    source_op   BIGINT NOT NULL,

    CONSTRAINT pk_current_proposal_votes PRIMARY KEY (voter_id, proposal_id),
    CONSTRAINT fk_current_proposal_votes_proposal
      FOREIGN KEY (proposal_id) REFERENCES hafbe_app.current_proposals (proposal_id)
      ON DELETE CASCADE
      DEFERRABLE
  );
  PERFORM hive.app_register_table( 'hafbe_app', 'current_proposal_votes', 'hafbe_app' );

  ------------- TRANSACTION STATISTICS ----------------

  /*
   * transaction_stats_by_month: Monthly aggregated transaction statistics
   * ---------------------------------------------------------------------
   * Pre-aggregated monthly transaction counts for dashboard queries.
   * One row per month (keyed by first day of month in updated_at).
   * Populated by process_transaction_stats() during block sync.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.transaction_stats_by_month (
    trx_count      INT       NOT NULL,  -- Total transactions in the month
    count_blocks   INT       NOT NULL,  -- Number of blocks processed in month
    min_trx        INT       NOT NULL,  -- Minimum transactions in a single block
    max_trx        INT       NOT NULL,  -- Maximum transactions in a single block
    last_block_num INT       NOT NULL,  -- Last block number included in stats
    updated_at     TIMESTAMP NOT NULL,  -- First day of month (serves as PK)

    CONSTRAINT pk_transaction_stats_by_month PRIMARY KEY (updated_at)
  );
  PERFORM hive.app_register_table( 'hafbe_app', 'transaction_stats_by_month', 'hafbe_app' );

  /*
   * transaction_stats_by_day: Daily aggregated transaction statistics
   * -----------------------------------------------------------------
   * Pre-aggregated daily transaction counts for dashboard queries.
   * One row per day (keyed by date in updated_at).
   * Populated by process_transaction_stats() during block sync.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.transaction_stats_by_day (
    trx_count      INT       NOT NULL,  -- Total transactions on this day
    count_blocks   INT       NOT NULL,  -- Number of blocks processed on this day
    min_trx        INT       NOT NULL,  -- Minimum transactions in a single block
    max_trx        INT       NOT NULL,  -- Maximum transactions in a single block
    last_block_num INT       NOT NULL,  -- Last block number included in stats
    updated_at     TIMESTAMP NOT NULL,  -- Date of statistics (serves as PK)

    CONSTRAINT pk_transaction_stats_by_day PRIMARY KEY (updated_at)
  ) WITH (autovacuum_vacuum_insert_scale_factor = 0.005, autovacuum_freeze_min_age = 0);
  PERFORM hive.app_register_table( 'hafbe_app', 'transaction_stats_by_day', 'hafbe_app' );

  ------------- OPERATION TYPE STATISTICS ----------------

  /*
   * operation_type_stats_by_month: Monthly per-op-type counts
   * ---------------------------------------------------------
   * Pre-aggregated monthly operation counts grouped by op_type_id.
   * One row per (month, op_type_id). Populated by process_block_operations()
   * in the same scan that writes per-block counts.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.operation_type_stats_by_month (
    updated_at     TIMESTAMP NOT NULL,  -- First day of month (part of PK)
    op_type_id     SMALLINT  NOT NULL,  -- Operation type id (part of PK)
    op_count       BIGINT    NOT NULL,  -- Total operations of this type in month
    last_block_num INT       NOT NULL,  -- Last block included in this period+type

    CONSTRAINT pk_operation_type_stats_by_month PRIMARY KEY (updated_at, op_type_id)
  );
  PERFORM hive.app_register_table( 'hafbe_app', 'operation_type_stats_by_month', 'hafbe_app' );

  /*
   * operation_type_stats_by_day: Daily per-op-type counts
   * -----------------------------------------------------
   * Pre-aggregated daily operation counts grouped by op_type_id.
   * One row per (day, op_type_id). Populated by process_block_operations().
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.operation_type_stats_by_day (
    updated_at     TIMESTAMP NOT NULL,  -- Date of statistics (part of PK)
    op_type_id     SMALLINT  NOT NULL,  -- Operation type id (part of PK)
    op_count       BIGINT    NOT NULL,  -- Total operations of this type in day
    last_block_num INT       NOT NULL,  -- Last block included in this period+type

    CONSTRAINT pk_operation_type_stats_by_day PRIMARY KEY (updated_at, op_type_id)
  ) WITH (autovacuum_vacuum_insert_scale_factor = 0.005, autovacuum_freeze_min_age = 0);
  PERFORM hive.app_register_table( 'hafbe_app', 'operation_type_stats_by_day', 'hafbe_app' );

  ------------- WITNESS STATISTICS ----------------

  /*
   * current_witnesses: Witness metadata and configuration
   * -----------------------------------------------------
   * Stores current witness properties extracted from witness_update operations.
   * Updated by process_witness_stats() during block sync.
   * Used by get_witness() and witness listing endpoints.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.current_witnesses (
    witness_id             INT       NOT NULL,  -- Witness account ID (PK)
    url                    TEXT      NULL,      -- Witness URL/website from witness_update
    price_feed             FLOAT     NULL,      -- Current HIVE/HBD price feed value
    bias                   NUMERIC   NULL,      -- Price feed bias percentage
    feed_updated_at        TIMESTAMP NULL,      -- When price feed was last published
    block_size             INT       NULL,      -- Preferred maximum block size
    signing_key            TEXT      NULL,      -- Public signing key for block production
    version                TEXT      NULL,      -- Witness node software version
    hbd_interest_rate      INT       NULL,      -- Proposed HBD interest rate (basis points)
    last_created_block_num INT       NULL,      -- Most recent block produced by witness
    account_creation_fee   INT       NULL,      -- Fee for creating accounts (in HIVE)
    missed_blocks          INT       NULL,      -- Cumulative count of missed blocks
    created                TIMESTAMP NULL,      -- When witness was first registered

    CONSTRAINT pk_current_witnesses PRIMARY KEY (witness_id)
  );
  PERFORM hive.app_register_table( 'hafbe_app', 'current_witnesses', 'hafbe_app' );

  ------------- SYNC LOGGING ----------------

  /*
   * sync_time_logs: Block processing performance metrics
   * ----------------------------------------------------
   * Stores timing data for each processed block range.
   * Used for performance monitoring and optimization.
   * Populated by log_and_process_blocks() during sync.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.sync_time_logs (
    block_num INT   NOT NULL,  -- First block of the processed range (PK)
    time_json JSONB NOT NULL,  -- JSON with timing breakdown (btracker, hafbe, state_provider)

    CONSTRAINT pk_massive_sync_time_logs PRIMARY KEY (block_num)
  );
  PERFORM hive.app_register_table( 'hafbe_app', 'sync_time_logs', 'hafbe_app' );

  ------------- CACHE TABLES (LIVE stage only) ----------------
  /*
   * Cache tables are populated exclusively during LIVE synchronization.
   * They provide fast access to computed values that would otherwise
   * require expensive joins across multiple tables.
   *
   * Updated by process_witness_votes_cache(_block) at each block during live sync:
   * incrementally from the block's impacted accounts, or recomputed in full when
   * the block can change what they track (see db/process_witness_votes.sql).
   * Not registered with HAF; witness_votes_cache_state carries what the refresh
   * needs to notice a fork.
   */

  /*
   * account_vest_stats_cache: Cached vest statistics per account
   * ------------------------------------------------------------
   * Pre-computed voting power for accounts (voters and proxies).
   * Used by witness vote weight calculations.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.account_vest_stats_cache (
    account_id    INT    NOT NULL,  -- Account ID (PK)
    vests         BIGINT NOT NULL,  -- Total effective vests (account + proxied)
    account_vests BIGINT NOT NULL,  -- Account's own vesting shares
    proxied_vests BIGINT NOT NULL,  -- Vests delegated via proxy

    CONSTRAINT pk_account_vest_stats_cache PRIMARY KEY (account_id)
  );

  /*
   * witness_votes_cache: Cached witness vote totals
   * -----------------------------------------------
   * Pre-computed total votes and voter counts per witness.
   * Used by get_witnesses() for sorting by votes.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_cache (
    witness_id INT    NOT NULL,  -- Witness account ID (PK)
    votes      BIGINT NOT NULL,  -- Total weighted votes (sum of voter vests)
    voters_num INT    NOT NULL,  -- Count of unique voters

    CONSTRAINT pk_witness_votes_cache PRIMARY KEY (witness_id)
  );

  /*
   * witness_rank_cache: Cached witness rankings
   * -------------------------------------------
   * Pre-computed witness rank based on total votes.
   * Rank 1 = most votes. Used for witness listing display.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.witness_rank_cache (
    witness_id INT NOT NULL,  -- Witness account ID (PK)
    rank       INT NOT NULL,  -- Current rank (1 = highest votes)

    CONSTRAINT pk_witness_rank_cache PRIMARY KEY (witness_id)
  );

  /*
   * witness_votes_change_cache: Cached daily vote changes
   * -----------------------------------------------------
   * Pre-computed changes in votes and voter counts since 00:00 UTC.
   * Used by get_witnesses() for showing vote trends.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_change_cache (
    witness_id              INT    NOT NULL,  -- Witness account ID (PK)
    votes_daily_change      BIGINT NOT NULL,  -- Change in votes since 00:00 UTC
    voters_num_daily_change INT    NOT NULL,  -- Change in voter count since 00:00 UTC

    CONSTRAINT pk_witness_votes_change_cache PRIMARY KEY (witness_id)
  );

  /*
   * proposal_vote_stats_cache: Cached stake-weighted proposal vote totals
   * ---------------------------------------------------------------------
   * Per-proposal sum of governance vests across direct (non-proxied) voters,
   * matching hived's `database_api.list_proposals` ranking. Refreshed each
   * LIVE block by process_proposal_vote_stats_cache(), which joins
   * current_proposal_votes with account_vest_stats_cache and excludes
   * voters who have set a governance proxy.
   *
   * LIVE-only cache: not HAF-registered (not subject to fork rollback).
   *
   * Powers /proposals?order-by=by_total_votes and provides voters_num for
   * the proposal response.
   */
  CREATE TABLE IF NOT EXISTS hafbe_app.proposal_vote_stats_cache (
    proposal_id INT    NOT NULL,
    total_votes BIGINT NOT NULL,  -- sum of vests across direct (non-proxied) approvers
    voters_num  INT    NOT NULL,  -- count of direct (non-proxied) approvers

    CONSTRAINT pk_proposal_vote_stats_cache PRIMARY KEY (proposal_id)
  );

  ------------- SWITCH TO NON-FORKING FOR MASSIVE SYNC ----------------
  -- Context is created as forking (required for state provider table registration),
  -- but we switch to non-forking now to avoid creating hive_rowid indexes
  -- during massive sync. Will switch back to forking at LIVE transition.
  --
  -- IMPORTANT: set_non_forking detaches/reattaches the context at the current
  -- irreversible block, which would skip all block processing if HAF already has data.
  -- We must detach and reset the position to 0 so processing starts from the beginning.
  -- app_next_iteration() will auto-attach when processing begins.
  PERFORM hive.app_context_set_non_forking('hafbe_app');
  PERFORM hive.app_context_detach('hafbe_app');
  PERFORM hive.app_set_current_block_num('hafbe_app', 0);

END
$$;

-- Installs made before authorities moved to l2_framework imported the KEYAUTH
-- state provider; dropping it removes its hafd.hafbe_app_keyauth_*,
-- hafd.hafbe_app_accountauth_a and hafd.hafbe_app_authority_definition tables.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM hafd.state_providers_registered sp
    JOIN hafd.contexts c ON c.id = sp.context_id
    WHERE c.name = 'hafbe_app' AND sp.state_provider = 'KEYAUTH'
  ) THEN
    PERFORM hive.app_state_provider_drop('KEYAUTH', 'hafbe_app');
  END IF;
END
$$;

------------- WITNESS VOTE CACHE STATE ----------------

/*
 * witness_votes_cache_state: The block the witness vote caches were last refreshed for
 * ------------------------------------------------------------------------------------
 * One row, written by process_witness_votes_cache(_block) in the block's transaction:
 * the block number and the daily-change window (_first_block_num) it used. The next
 * block updates the caches incrementally only when it is block_num + 1 and its window
 * is the same; any other block takes the full recompute.
 *
 * Deliberately NOT registered with HAF, like the caches it describes: a fork reverts
 * the registered tables the caches are computed from but neither the caches nor this
 * row, and the block HAF hands over next (at or below block_num) is what tells the
 * refresh the caches hold reverted values.
 *
 * Created outside the context-creation block so that a deployment whose context
 * already exists gets it on reinstall.
 */
CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_cache_state (
  singleton       BOOLEAN NOT NULL DEFAULT TRUE,  -- Always TRUE: at most one row (PK)
  block_num       INT     NOT NULL,               -- Block the caches were last refreshed for
  first_block_num INT     NULL,                   -- Daily-change window that refresh used

  CONSTRAINT pk_witness_votes_cache_state PRIMARY KEY (singleton),
  CONSTRAINT witness_votes_cache_state_singleton CHECK (singleton)
);

------------- WITNESS VOTE CHANGE BY CAUSE ----------------

/*
 * witness_votes_change_by_cause: Each witness's vote change by cause, per window
 * ------------------------------------------------------------------------------
 * Refreshed every 100 LIVE blocks by process_witness_votes_change_by_cause(_block)
 * (db/process_witness_votes_change_by_cause.sql). One row per witness, window and
 * cause that moved it, plus a 'total' row per witness and window whose vests is the
 * sum of that witness's cause rows. A few thousand rows.
 *
 * Not registered with HAF, like the witness vote caches; witness_votes_change_by_cause_state
 * carries the block it was refreshed for. Created outside the context-creation block
 * so that a deployment whose context already exists gets it on reinstall.
 */
CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_change_by_cause (
  witness_id  INT    NOT NULL,  -- Witness account ID
  time_window TEXT   NOT NULL,  -- 'today' (since 00:00 UTC) or '7d'
  cause       TEXT   NOT NULL,  -- What moved the votes, or 'total'
  vests       BIGINT NOT NULL,  -- Change in the witness's votes, in VESTS
  voters      INT    NOT NULL,  -- Distinct voters of the witness whose events moved it

  CONSTRAINT pk_witness_votes_change_by_cause PRIMARY KEY (witness_id, time_window, cause),
  CONSTRAINT witness_votes_change_by_cause_time_window CHECK (time_window IN ('today', '7d')),
  CONSTRAINT witness_votes_change_by_cause_cause CHECK (cause IN (
    'total', 'votes_cast', 'votes_removed', 'power_down', 'power_up', 'producer_reward',
    'claimed_reward', 'proxy', 'expired', 'declined'
  ))
);

/*
 * witness_votes_change_by_cause_state: The block witness_votes_change_by_cause holds
 * --------------------------------------------------------------------------------
 * One row: the last processed block when it was refreshed (as_of_block) and the
 * first block of each window it used.
 */
CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_change_by_cause_state (
  singleton         BOOLEAN NOT NULL DEFAULT TRUE,  -- Always TRUE: at most one row (PK)
  as_of_block       INT     NOT NULL,               -- Block the breakdown was refreshed for
  today_first_block INT     NULL,                   -- First block of the today window
  week_first_block  INT     NOT NULL,               -- First block of the 7-day window

  CONSTRAINT pk_witness_votes_change_by_cause_state PRIMARY KEY (singleton),
  CONSTRAINT witness_votes_change_by_cause_state_singleton CHECK (singleton)
);

/*
 * witness_votes_change_by_cause_start: Each witness's votes at each window's start
 * --------------------------------------------------------------------------------
 * Written with witness_votes_change_by_cause, for the same as_of_block: votes is
 * witness_votes_cache.votes (refreshed for that block just before) minus the
 * window's total, rank_start its rank then, ranked like witness_rank_cache.rank
 * (votes, voters_num, witness_id). One row per current witness and window.
 */
CREATE TABLE IF NOT EXISTS hafbe_app.witness_votes_change_by_cause_start (
  witness_id  INT    NOT NULL,  -- Witness account ID
  time_window TEXT   NOT NULL,  -- 'today' or '7d'
  votes       BIGINT NOT NULL,  -- The witness's votes at the window's start, in VESTS
  rank_start  INT    NOT NULL,  -- Its rank by votes then

  CONSTRAINT pk_witness_votes_change_by_cause_start PRIMARY KEY (witness_id, time_window),
  CONSTRAINT witness_votes_change_by_cause_start_time_window CHECK (time_window IN ('today', '7d'))
);

------------- WALLET STATISTICS ----------------

/*
 * wallet_stats_by_day: Daily count of newly created wallets (accounts)
 * --------------------------------------------------------------------
 * One row per day: the number of hafbe_app.account_parameters rows whose
 * `created` falls on that day. Maintained by process_account_stats() in the
 * statement that sets `created`, read by get_total_wallet_address_aggregation().
 *
 * Created outside the context-creation block above so that a deployment whose
 * context already exists gets it on reinstall: the block backfills it from
 * account_parameters (empty on a fresh install) before registering it, so the
 * backfill is not recorded as a change of the context's current, possibly
 * reversible, block. Registration gives rows already in a table hive_rowid 0,
 * and HAF's revert functions address rows by hive_rowid, so the backfilled rows
 * carry their own: negative, which HAF's sequence for the table never issues.
 */
DO $$
BEGIN
  IF to_regclass('hafbe_app.wallet_stats_by_day') IS NOT NULL THEN
    RETURN;
  END IF;

  CREATE TABLE hafbe_app.wallet_stats_by_day (
    day         DATE   NOT NULL,            -- Day the wallets were created (PK)
    new_wallets INT    NOT NULL,            -- Wallets created on this day
    hive_rowid  BIGINT NOT NULL DEFAULT 0,  -- HAF row identity, see above

    CONSTRAINT pk_wallet_stats_by_day PRIMARY KEY (day)
  ) WITH (autovacuum_vacuum_insert_scale_factor = 0.005, autovacuum_freeze_min_age = 0);

  INSERT INTO hafbe_app.wallet_stats_by_day (day, new_wallets, hive_rowid)
  SELECT
    ap.created::DATE,
    COUNT(*)::INT,
    -ROW_NUMBER() OVER (ORDER BY ap.created::DATE)
  FROM hafbe_app.account_parameters ap
  WHERE ap.created IS NOT NULL
  GROUP BY ap.created::DATE;

  PERFORM hive.app_register_table( 'hafbe_app', 'wallet_stats_by_day', 'hafbe_app' );
END
$$;

-- ============================================================================
-- CONTROL FUNCTIONS
-- ============================================================================
-- These functions manage the application processing lifecycle.
-- Used by scripts/process_blocks.sh to control block processing.

/**
 * continueProcessing()
 * --------------------
 * Check if the application should continue processing blocks.
 * Called in the main loop to allow graceful shutdown.
 *
 * @returns TRUE if processing should continue, FALSE to stop
 */
CREATE OR REPLACE FUNCTION hafbe_app.continueProcessing()
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
AS
$$
BEGIN
  RETURN continue_processing FROM hafbe_app.app_status LIMIT 1;
END
$$;

/**
 * allowProcessing()
 * -----------------
 * Enable block processing. Called at application startup
 * to reset the processing flag after a previous stop.
 */
CREATE OR REPLACE FUNCTION hafbe_app.allowProcessing()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  UPDATE hafbe_app.app_status SET continue_processing = True;
END
$$;

/**
 * stopProcessing()
 * ----------------
 * Signal the application to stop processing after the current block.
 * Must be called from a separate session and committed to take effect.
 * The main loop will exit gracefully on next iteration check.
 *
 * Usage: Call from psql or separate connection, then COMMIT.
 */
CREATE OR REPLACE FUNCTION hafbe_app.stopProcessing()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  UPDATE hafbe_app.app_status SET continue_processing = False;
END
$$;

/**
 * isIndexesCreated()
 * ------------------
 * Check if hafbe performance indexes have been created.
 * Used to determine if we're transitioning from MASSIVE to LIVE stage.
 * Indexes are created once before entering LIVE processing.
 *
 * The probe names the most recently ADDED index, not an arbitrary one, so that a
 * newly added index also reaches databases that are already LIVE. Anyone adding an
 * index to create_hafbe_indexes() must retarget it here too, otherwise the new index
 * silently never exists on an existing deployment. This is a stopgap: the project has
 * no schema-version mechanism, and a monotonic version compared against a code
 * constant would generalise it.
 *
 * @returns TRUE if indexes exist, FALSE otherwise
 */
CREATE OR REPLACE FUNCTION hafbe_app.isIndexesCreated()
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
AS
$$
BEGIN
  -- Sentinel = the most recently ADDED index, not an arbitrary one. An already-LIVE
  -- database never re-enters the gate that calls create_hafbe_indexes(), so pointing
  -- this at the newest index is what makes a newly added index reach existing
  -- deployments. Re-firing is safe: every statement in create_hafbe_indexes() is
  -- CREATE INDEX IF NOT EXISTS, register_haf_indexes() registers IF NOT EXISTS
  -- commands, and the two cache seeds beside it are re-run by single_processing on
  -- the same block regardless.
  RETURN EXISTS(
      SELECT true FROM pg_index WHERE indexrelid =
      (
        SELECT oid FROM pg_class WHERE relname = 'account_proxies_history_source_op'
      )
    );
END
$$;

/**
 * isCommentSearchIndexesCreated()
 * -------------------------------
 * Check if comment search indexes exist on hive operations.
 * Used by validators to verify comment search capability is available.
 *
 * @returns TRUE if comment search indexes exist, FALSE otherwise
 */
CREATE OR REPLACE FUNCTION hafbe_app.isCommentSearchIndexesCreated()
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
AS
$$
BEGIN
  RETURN EXISTS(
      SELECT true FROM pg_index WHERE indexrelid =
      (
        SELECT oid FROM pg_class WHERE relname = 'hive_operations_comment_search_permlink_author'
      )
    );
END
$$;

/**
 * isBlockSearchIndexesCreated()
 * -----------------------------
 * Check if block search indexes exist on hive operations.
 * Used by validators to verify block search capability is available.
 *
 * @returns TRUE if block search indexes exist, FALSE otherwise
 */
CREATE OR REPLACE FUNCTION hafbe_app.isBlockSearchIndexesCreated()
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
AS
$$
BEGIN
  RETURN EXISTS(
      SELECT true FROM pg_index WHERE indexrelid =
      (
        SELECT oid FROM pg_class WHERE relname = 'hive_operations_vote_author_permlink'
      )
    );
END
$$;

-- ============================================================================
-- BLOCK PROCESSING FUNCTIONS
-- ============================================================================
-- These functions handle block processing dispatch and execution.
-- Called by the main loop for each block range to sync.

/**
 * process_blocks()
 * ----------------
 * Main dispatch function for block processing.
 * Routes to either massive or single processing based on current HAF stage.
 *
 * Behavior by stage:
 * - MASSIVE_PROCESSING: Calls massive_processing() for batch sync,
 *   requests vacuum on witness/proxy tables during the initial sync only
 *   (HAF also uses this stage for catch-ups of more than 101 blocks)
 * - LIVE: Creates indexes (once), calls single_processing(),
 *   requests vacuum on cache tables
 *
 * @param _context_name  HAF context name (typically 'hafbe_app')
 * @param _block_range   Range of blocks to process (first_block, last_block)
 * @param _logs          Enable progress logging (default: true)
 */
CREATE OR REPLACE FUNCTION hafbe_app.process_blocks(
    _context_name hive.context_name,
    _block_range hive.blocks_range,
    _logs BOOLEAN = true
)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  IF hive.get_current_stage_name(_context_name) = 'MASSIVE_PROCESSING' THEN
    CALL hafbe_app.massive_processing(_block_range.first_block, _block_range.last_block, _logs);
    -- Initial sync only. HAF re-enters MASSIVE_PROCESSING for any catch-up of
    -- more than 101 blocks (restart, stack switch, live drift), and HAF runs
    -- every vacuum request as VACUUM FULL ANALYZE under an ACCESS EXCLUSIVE
    -- lock, which stalls the next iteration and every API reader of these
    -- tables for the rewrite. Catch-ups are short and autovacuum covers them;
    -- the full rewrite only pays for itself over the genesis replay
    -- (balance_tracker#64 for the same pattern on a 69 GB table).
    -- isIndexesCreated() is false until prepare_live_switch() while hafbe
    -- waits for HAF near the head, or the first LIVE iteration.
    IF NOT hafbe_app.isIndexesCreated() THEN
      PERFORM hive.app_request_table_vacuum('hafbe_app', 'current_witness_votes', interval '30 minutes');
      PERFORM hive.app_request_table_vacuum('hafbe_app', 'current_witnesses', interval '30 minutes');
      PERFORM hive.app_request_table_vacuum('hafbe_app', 'current_account_proxies', interval '30 minutes');
      PERFORM hive.app_request_table_vacuum('hafbe_app', 'current_proposal_votes', interval '30 minutes');
      PERFORM hive.app_request_table_vacuum('hafbe_app', 'current_proposals', interval '30 minutes');
    END IF;

    RETURN;
  END IF;
  -- Normally done by prepare_live_switch() while hafbe waits for HAF; the
  -- caches are then filled by single_processing() below, whose first
  -- process_witness_votes_cache(_block) is a full recompute.
  IF NOT hafbe_app.isIndexesCreated() THEN
    PERFORM hafbe_app.create_hafbe_indexes();
    -- First entry into LIVE: seed all cache tables so API endpoints that
    -- depend on them (get_witness_voters, get_account_proxies_power,
    -- /proposals?order-by=by_total_votes) return correct data immediately
    -- instead of waiting for the first LIVE block. During MASSIVE, the
    -- cache refresh functions are never called, so the caches are empty
    -- at this point.
    PERFORM hafbe_app.process_witness_votes_cache();
    PERFORM hafbe_app.process_proposal_vote_stats_cache();
  END IF;
  CALL hafbe_app.single_processing(_block_range.first_block, _logs);
  -- cache tables needs to be vacuumed, due to change from `TRUNCATE TABLE` to `DELETE FROM` in block processing
  PERFORM hive.app_request_table_vacuum('hafbe_app', 'account_vest_stats_cache',   interval '10 minutes');
  PERFORM hive.app_request_table_vacuum('hafbe_app', 'witness_votes_cache',        interval '10 minutes');
  PERFORM hive.app_request_table_vacuum('hafbe_app', 'witness_rank_cache',         interval '10 minutes');
  PERFORM hive.app_request_table_vacuum('hafbe_app', 'witness_votes_change_cache', interval '10 minutes');
  PERFORM hive.app_request_table_vacuum('hafbe_app', 'proposal_vote_stats_cache',  interval '10 minutes');
  PERFORM hive.app_request_table_vacuum('hafbe_app', 'witness_votes_change_by_cause', interval '10 minutes');
  PERFORM hive.app_request_table_vacuum('hafbe_app', 'witness_votes_change_by_cause_start', interval '10 minutes');
END
$$;

/**
 * massive_processing()
 * --------------------
 * Process a range of blocks during initial sync (MASSIVE_PROCESSING stage).
 * Optimized for throughput with synchronous_commit OFF.
 *
 * Processing order per range:
 * 1. Account stats (account_parameters updates)
 * 2. Block operations (per-block op counts + per-day/month op-type rollups in one pass)
 * 3. Transaction stats (daily/monthly aggregations)
 * 4. Witness stats (witness metadata updates)
 * 5. Witness votes (vote history and current state)
 *
 * @param _from  First block number to process
 * @param _to    Last block number to process
 * @param _logs  Enable progress logging
 */
CREATE OR REPLACE PROCEDURE hafbe_app.massive_processing(
    IN _from INT,
    IN _to INT,
    IN _logs BOOLEAN
)
LANGUAGE plpgsql
AS
$$
DECLARE
  __start_ts TIMESTAMPTZ;
  __end_ts   TIMESTAMPTZ;
BEGIN
  PERFORM set_config('synchronous_commit', 'OFF', false);

  IF _logs THEN
    RAISE NOTICE 'Hafbe is attempting to process a block range: <%, %>', _from, _to;
    __start_ts := clock_timestamp();
  END IF;

  PERFORM hafbe_app.process_account_stats(_from, _to);
  PERFORM hafbe_app.process_account_ops_count(_from, _to);
  PERFORM hafbe_app.process_block_operations(_from, _to);
  PERFORM hafbe_app.process_transaction_stats(_from, _to);
  PERFORM hafbe_app.process_witness_stats(_from, _to);
  PERFORM hafbe_app.process_witness_votes(_from, _to);
  -- process_proposals is the unified row-by-row processor for ALL proposal
  -- ops (create/update/remove/pay/vote + decline/expired cleanup). Its
  -- internal order-of-ops design is what guarantees fresh-sync correctness;
  -- see process_proposals.sql.
  PERFORM hafbe_app.process_proposals(_from, _to);

  IF _logs THEN
    __end_ts := clock_timestamp();
    RAISE NOTICE 'Hafbe processed block range: <%, %> successfully in % s
    ', _from, _to, (extract(epoch FROM __end_ts - __start_ts));
  END IF;
END
$$;

/**
 * request_tables_freeze()
 * -----------------------
 * Ask HAF for one VACUUM (FREEZE, ANALYZE) of every table the massive sync
 * writes, which hafbe calls once its initial sync is done. The sync only
 * inserts and updates, and autovacuum's insert trigger scales with the table, so
 * without it a large share of their pages is not all-visible when the node goes
 * live, and all of the freezing is left to a forced anti-wraparound vacuum.
 * hafbe keeps its indexes and never calls hive.app_restore_indexes(), which
 * would request this itself.
 *
 * VACUUM cannot run inside the application's transaction: hived runs the
 * requests after the requesting transaction commits.
 *
 * The current_* tables are left out: process_blocks() requests their VACUUM FULL
 * during massive sync and autovacuum keeps them small after it. The caches are
 * filled only in LIVE and get their own periodic VACUUM FULL.
 *
 * Needs the request kind of hive/haf#360 (the _kind argument of
 * hive.app_request_table_vacuum). Without it the requests are skipped with a
 * NOTICE: the only other kind is VACUUM FULL, a rewrite under an ACCESS
 * EXCLUSIVE lock that leaves no visibility map either.
 */
CREATE OR REPLACE FUNCTION hafbe_app.request_tables_freeze()
RETURNS VOID
LANGUAGE 'plpgsql' VOLATILE
AS
$$
DECLARE
  __table TEXT;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc
    WHERE pronamespace = 'hive'::regnamespace
      AND proname = 'app_request_table_vacuum'
      AND pronargs = 4
  ) THEN
    RAISE NOTICE 'hafbe: HAF has no non-FULL vacuum request kind; skipping the VACUUM (FREEZE, ANALYZE) of hafbe_app''s tables after its massive sync';
    RETURN;
  END IF;

  FOREACH __table IN ARRAY ARRAY[
    'block_operations',
    'account_parameters',
    'account_ops_count',
    'wallet_stats_by_day',
    'witness_votes_history',
    'account_proxies_history',
    'proposal_votes_history',
    'transaction_stats_by_day',
    'transaction_stats_by_month',
    'operation_type_stats_by_day',
    'operation_type_stats_by_month',
    'sync_time_logs'
  ] LOOP
    PERFORM hive.app_request_table_vacuum('hafbe_app', __table, _kind => 'freeze');
  END LOOP;
END
$$;

/**
 * log_live_switch_step()
 * ----------------------
 * Logs a step of the first LIVE block with its duration, for
 * log_and_process_blocks().
 *
 * @param _log    Log only when TRUE (the first LIVE block)
 * @param _step   Step name
 * @param _since  When the step started
 * @returns       Now, the start of the next step
 */
CREATE OR REPLACE FUNCTION hafbe_app.log_live_switch_step(_log BOOLEAN, _step TEXT, _since TIMESTAMPTZ)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  __now TIMESTAMPTZ := clock_timestamp();
BEGIN
  IF _log THEN
    RAISE NOTICE '[LIVE SWITCH] %: % s', _step, ROUND(EXTRACT(epoch FROM __now - _since), 3);
  END IF;
  RETURN __now;
END
$$;

/**
 * tables_without_rowid_index()
 * ----------------------------
 * The tables registered in the given contexts that have no valid hive_rowid
 * index yet and that create_rowid_indexes() can index ahead of
 * hive.app_context_set_forking(), with their total size: none on a HAF without
 * hive.app_create_rowid_index or with the lite schema, and none of a context
 * whose owner the caller cannot act as.
 *
 * @param _contexts  Names of the contexts whose registered tables to list
 */
CREATE OR REPLACE FUNCTION hafbe_app.tables_without_rowid_index(_contexts TEXT[])
RETURNS TABLE (context TEXT, schema TEXT, name TEXT, size BIGINT, id BIGINT)
LANGUAGE plpgsql STABLE
AS
$$
BEGIN
  IF to_regprocedure('hive.app_create_rowid_index(hafd.context_name, text, text)') IS NULL THEN
    RETURN;
  END IF;
  -- not in the condition above: an older HAF may not have it
  IF hive.is_lite_schema() THEN
    RETURN;
  END IF;

  RETURN QUERY
  SELECT c.name::TEXT, rt.origin_table_schema::TEXT, rt.origin_table_name::TEXT,
    pg_total_relation_size(format('%I.%I', rt.origin_table_schema, rt.origin_table_name)::regclass),
    rt.id::BIGINT
  FROM hafd.registered_tables rt
  JOIN hafd.contexts c ON c.id = rt.context_id
  WHERE c.name::TEXT = ANY(_contexts)
    -- hive.app_create_rowid_index() raises for any other context
    AND hive.can_impersonate(current_user, c.owner)
    AND NOT EXISTS (
      SELECT 1
      FROM pg_index i
      WHERE i.indexrelid = to_regclass(format('%I.%I',
              rt.origin_table_schema, hive.get_rowid_index_name(rt.origin_table_schema, rt.origin_table_name)))
        AND i.indisvalid
    );
END
$$;

/**
 * create_rowid_indexes()
 * ----------------------
 * Builds the hive_rowid indexes of the tables registered in the given contexts
 * that have no valid one yet, through hive.app_create_rowid_index(), in the
 * caller's transaction: largest table first (pg_total_relation_size when the
 * call starts), until _budget has passed since the call started, at least one.
 * hive.app_context_set_forking() otherwise builds all of them in the first LIVE
 * transaction; it skips the ones built here. Logs each index built with its
 * duration and then how many are left.
 *
 * Does nothing on a HAF without hive.app_create_rowid_index (set_forking then
 * builds them all, as before) or with the lite schema (registered tables have
 * no hive_rowid there). Skips the contexts whose owner the caller cannot act as
 * (tables_without_rowid_index()).
 *
 * @param _contexts    Names of the contexts whose registered tables to index
 * @param _last_block  Last block of the massive range just processed, for the log
 * @param _budget      Time after which no further index is started
 * @returns 'rowid indexes: <built> built, <left> left', NULL when none was left
 *          to build or the HAF cannot build them ahead
 */
DROP FUNCTION IF EXISTS hafbe_app.create_next_rowid_index(TEXT[]);
CREATE OR REPLACE FUNCTION hafbe_app.create_rowid_indexes(_contexts TEXT[], _last_block INT, _budget INTERVAL)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  __start_ts TIMESTAMPTZ := clock_timestamp();
  __index_ts TIMESTAMPTZ;
  __contexts TEXT[];
  __schemas  TEXT[];
  __tables   TEXT[];
  __left     INT;
  __built    INT := 0;
BEGIN
  SELECT
    array_agg(t.context ORDER BY t.size DESC, t.id),
    array_agg(t.schema ORDER BY t.size DESC, t.id),
    array_agg(t.name ORDER BY t.size DESC, t.id)
  INTO __contexts, __schemas, __tables
  FROM hafbe_app.tables_without_rowid_index(_contexts) t;

  __left := COALESCE(cardinality(__tables), 0);
  IF __left = 0 THEN
    RETURN NULL;
  END IF;
  RAISE NOTICE '[LIVE SWITCH] rowid indexes at block % before LIVE: % left, starting, HAF ready: %',
    _last_block, __left, hive.is_instance_ready();

  LOOP
    __built := __built + 1;
    __left := __left - 1;
    __index_ts := clock_timestamp();
    PERFORM hive.app_create_rowid_index(__contexts[__built]::hafd.context_name, __schemas[__built], __tables[__built]);
    RAISE NOTICE '[LIVE SWITCH] rowid index %.% at block % before LIVE: % s',
      __schemas[__built], __tables[__built], _last_block,
      ROUND(EXTRACT(epoch FROM clock_timestamp() - __index_ts), 3);
    EXIT WHEN __left = 0 OR clock_timestamp() - __start_ts >= _budget;
  END LOOP;

  RAISE NOTICE '[LIVE SWITCH] rowid indexes at block % before LIVE: % built in % s, % left',
    _last_block, __built, ROUND(EXTRACT(epoch FROM clock_timestamp() - __start_ts), 3), __left;
  RETURN format('rowid indexes: %s built, %s left', __built, __left);
END
$$;

/**
 * haf_core_indexes_created()
 * --------------------------
 * Whether HAF's core indexes of the hafd table _table exist now, without
 * waiting for them as hive.wait_for_core_indexes() does: HAF's index phase
 * restores them after a replay. On a HAF without hive.are_core_indexes_created(),
 * whether HAF is ready: its core indexes are restored before it is.
 */
CREATE OR REPLACE FUNCTION hafbe_app.haf_core_indexes_created(_table TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
AS
$$
BEGIN
  -- by name, whatever its signature
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'are_core_indexes_created'
                   AND pronamespace = 'hive'::regnamespace) THEN
    RETURN hive.is_instance_ready();
  END IF;
  RETURN hive.are_core_indexes_created(_table);
END
$$;

/**
 * haf_tables_restored()
 * ---------------------
 * Whether HAF's index phase has restored the core indexes of every hafd table
 * among _relations (tables, or views, resolved to the tables they read) and of
 * every hafd table the current transaction has locked so far
 * (haf_core_indexes_created()). A step of prepare_live_switch_step() runs only
 * when this holds for what it reads: it keeps those locks until it commits, and
 * HAF's restore of a table's primary key or unique constraint needs an ACCESS
 * EXCLUSIVE lock on it, which a read would hold off for the whole step.
 *
 * @param _relations  Relations the step reads besides what is locked already
 */
CREATE OR REPLACE FUNCTION hafbe_app.haf_tables_restored(_relations TEXT[])
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
AS
$$
BEGIN
  RETURN NOT EXISTS (
    WITH RECURSIVE rel(oid) AS (
      SELECT to_regclass(r)::OID FROM unnest(_relations) r
      UNION
      SELECT l.relation
      FROM pg_locks l
      WHERE l.pid = pg_backend_pid() AND l.locktype = 'relation'
        AND l.database = (SELECT d.oid FROM pg_database d WHERE d.datname = current_database())
      UNION
      -- the relations a view reads
      SELECT dep.refobjid
      FROM rel
      JOIN pg_rewrite rw ON rw.ev_class = rel.oid
      JOIN pg_depend dep ON dep.classid = 'pg_rewrite'::regclass AND dep.objid = rw.oid
        AND dep.refclassid = 'pg_class'::regclass AND dep.refobjid <> rel.oid
    )
    SELECT 1
    FROM rel
    JOIN pg_class c ON c.oid = rel.oid
    WHERE c.relnamespace = 'hafd'::regnamespace AND c.relkind IN ('r', 'p')
      AND NOT hafbe_app.haf_core_indexes_created(format('hafd.%I', c.relname))
  );
END
$$;

/**
 * schema_size()
 * -------------
 * Total size of the tables of a schema, their indexes and TOAST included, for
 * the log of prepare_live_switch_step().
 */
CREATE OR REPLACE FUNCTION hafbe_app.schema_size(_schema TEXT)
RETURNS BIGINT
LANGUAGE sql STABLE
AS
$$
  SELECT COALESCE(sum(pg_total_relation_size(c.oid)), 0)::BIGINT
  FROM pg_class c
  WHERE c.relnamespace = to_regnamespace(_schema) AND c.relkind = 'r'
$$;

/**
 * finalize_step_name()
 * --------------------
 * The name prepare_live_switch_step() logs and returns for the balance
 * tracker's next finalize_massive_sync_before_forking_step() call: the phase it
 * runs ('order_balance_history' before the first call), as its progress table
 * holds it, and what of the phase the call does: for a rollup chunk the account
 * it starts after; for a chunk of a history table's key-order rewrite its stage
 * (prepare, stage from page N of M, truncate, copy back key range N of M,
 * finish), so that each chunk's time shows apart in the log. Without the step
 * function, the monolithic call's name.
 *
 * @param _context_btracker  The embedded balance tracker's context (its schema)
 */
CREATE OR REPLACE FUNCTION hafbe_app.finalize_step_name(_context_btracker hive.context_name)
RETURNS TEXT
LANGUAGE plpgsql STABLE
AS
$$
DECLARE
  __phase TEXT;
  __detail TEXT;
BEGIN
  IF to_regproc(format('%I.finalize_massive_sync_before_forking_step', _context_btracker)) IS NULL THEN
    RETURN 'finalize_massive_sync_before_forking (balance tracker)';
  END IF;

  EXECUTE format(
    $q$SELECT p.phase,
       CASE
         WHEN p.phase = 'balance_rollups' THEN 'after account ' || p.balance_through
         WHEN p.phase = 'saving_rollups' THEN 'after account ' || p.saving_through
         WHEN p.phase NOT LIKE 'order\_%%' THEN NULL
         WHEN p.order_heap_pages IS NULL THEN 'prepare'
         WHEN p.order_staged_pages < p.order_heap_pages THEN format('stage from page %%s of %%s', p.order_staged_pages, p.order_heap_pages)
         WHEN NOT p.order_truncated THEN 'truncate'
         WHEN p.order_copied_parts < p.order_parts THEN format('copy back key range %%s of %%s', p.order_copied_parts + 1, p.order_parts)
         ELSE 'finish'
       END
     FROM %I.period_rollups_backfill_progress p$q$, _context_btracker)
  INTO __phase, __detail;
  IF __phase IS NULL THEN
    __phase := 'order_balance_history';
    __detail := 'prepare';
  END IF;
  RETURN format('finalize_massive_sync_before_forking_step %s%s (balance tracker)', __phase, ' ' || __detail);
END
$$;

/**
 * prepare_live_switch_step()
 * --------------------------
 * Does the next step of the work that ends the massive sync (see
 * prepare_live_switch()) that can run now, logging its start and then its
 * duration, the size of the schema it writes and by how much the step changed
 * it (committed with the step), and whether HAF was ready; or nothing once all
 * are done.
 *
 * A step runs only once HAF's index phase has restored every hafd table it reads
 * (directly or through the context's views) and every one the caller's
 * transaction has locked before it (haf_tables_restored()), so that it holds no
 * lock HAF still needs; a HAF-reading step that cannot run yet waits for a later
 * call and the steps after it run. The caller commits each step on its own.
 *
 * Steps, in order, each skipped once done:
 * 1. fill_account_ops_count_ahead(_last_block): process_account_ops_count() then
 *    adds every later range, massive or LIVE, to the filled table. Reads
 *    hafd.account_operations and the context's accounts_view (hafd.accounts);
 *    until it is done, the next step waits too
 * 2. create_hafbe_indexes(): the later massive iterations maintain them, and
 *    process_blocks() skips its own call on the first LIVE block
 * 3. the balance tracker's finalize_massive_sync_before_forking_step(): one chunk
 *    per call of its history key-order rewrite and rollup backfill, named by the
 *    phase it runs (finalize_step_name()); done once period_rollups_maintained()
 *    (with its last chunk), after which its massive batches keep the rollups
 *    current. A balance tracker without the step function does it all in one
 *    call (finalize_massive_sync_before_forking()). Reads its context's
 *    blocks_view (hafd.blocks). The monolithic call cannot be split: its start
 *    logs a WARNING that a range waits for it
 * 4. the balance tracker's finalize_massive_sync_restore_indexes(): its index
 *    restore; done once its isIndexesCreated(). The context stays non-forking.
 * 5. create_rowid_indexes(): the hive_rowid indexes of the registered tables of
 *    hafbe_app and the balance tracker, largest first, until _rowid_budget is
 *    spent (at least one per call), which hive.app_context_set_forking() then
 *    finds built; it logs them itself
 * Steps 3 and 4 need a balance tracker that has
 * finalize_massive_sync_restore_indexes (looked up dynamically); an older one
 * leaves them to the first LIVE block. They are SECURITY DEFINER, executable by
 * btracker_owner, of which hafbe_owner is a member. Step 5 needs a HAF with
 * hive.app_create_rowid_index; an older one leaves the indexes to
 * hive.app_context_set_forking().
 *
 * @param _last_block        Last block the context has processed
 * @param _context_btracker  The embedded balance tracker's context (its schema)
 * @param _rowid_budget      Time after which step 5 starts no further index
 * @returns The step done, NULL when none was left that can run now
 */
DROP FUNCTION IF EXISTS hafbe_app.prepare_live_switch_step(INT, hive.context_name);
CREATE OR REPLACE FUNCTION hafbe_app.prepare_live_switch_step(_last_block INT, _context_btracker hive.context_name, _rowid_budget INTERVAL)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  __ready CONSTANT BOOLEAN := hive.is_instance_ready();
  __start_ts TIMESTAMPTZ;
  __step TEXT;
  __schema TEXT := 'hafbe_app';
  __size BIGINT;
  __done BOOLEAN;
BEGIN
  IF NOT hafbe_app.account_ops_count_filled() THEN
    IF hafbe_app.haf_tables_restored(ARRAY['hafd.account_operations', 'hafbe_app.accounts_view', 'hafd.applications']) THEN
      __step := 'fill_account_ops_count_ahead';
    END IF;
  ELSIF NOT hafbe_app.isIndexesCreated() THEN
    __step := 'create_hafbe_indexes';
  END IF;

  IF __step IS NULL AND to_regproc(format('%I.finalize_massive_sync_restore_indexes', _context_btracker)) IS NOT NULL THEN
    __schema := _context_btracker;
    EXECUTE format('SELECT %I.period_rollups_maintained()', _context_btracker) INTO __done;
    IF NOT __done THEN
      IF hafbe_app.haf_tables_restored(ARRAY[format('%I.blocks_view', _context_btracker)]) THEN
        __step := hafbe_app.finalize_step_name(_context_btracker);
      END IF;
    ELSE
      EXECUTE format('SELECT %I.isIndexesCreated()', _context_btracker) INTO __done;
      IF NOT __done THEN
        __step := 'finalize_massive_sync_restore_indexes (balance tracker)';
      END IF;
    END IF;
  END IF;

  -- any step keeps what the transaction locked so far (the caller's checks, the
  -- choice above) to its commit
  IF NOT hafbe_app.haf_tables_restored('{}') THEN
    RETURN NULL;
  END IF;

  IF __step IS NULL THEN
    RETURN hafbe_app.create_rowid_indexes(ARRAY['hafbe_app', _context_btracker], _last_block, _rowid_budget);
  END IF;

  RAISE NOTICE '[LIVE SWITCH] % at block % before LIVE: started, HAF ready: %', __step, _last_block, __ready;
  IF __step = 'finalize_massive_sync_before_forking (balance tracker)' THEN
    RAISE WARNING '[LIVE SWITCH] % at block % before LIVE: one transaction that cannot be split; a block range that arrives meanwhile waits for it',
      __step, _last_block;
  END IF;
  __start_ts := clock_timestamp();
  __size := hafbe_app.schema_size(__schema);
  CASE __step
    WHEN 'fill_account_ops_count_ahead' THEN
      PERFORM hafbe_app.fill_account_ops_count_ahead(_last_block);
    WHEN 'create_hafbe_indexes' THEN
      PERFORM hafbe_app.create_hafbe_indexes();
    WHEN 'finalize_massive_sync_before_forking (balance tracker)' THEN
      EXECUTE format('SELECT %I.finalize_massive_sync_before_forking(%L)', _context_btracker, _context_btracker);
    WHEN 'finalize_massive_sync_restore_indexes (balance tracker)' THEN
      EXECUTE format('SELECT %I.finalize_massive_sync_restore_indexes(%L)', _context_btracker, _context_btracker);
    ELSE
      EXECUTE format('SELECT %I.finalize_massive_sync_before_forking_step(%L)', _context_btracker, _context_btracker);
  END CASE;

  RAISE NOTICE '[LIVE SWITCH] % at block % before LIVE: % s, schema % % (% by the step), HAF ready: %',
    __step, _last_block, ROUND(EXTRACT(epoch FROM clock_timestamp() - __start_ts), 3),
    __schema, pg_size_pretty(hafbe_app.schema_size(__schema)), pg_size_pretty(hafbe_app.schema_size(__schema) - __size), __ready;
  RETURN __step;
END
$$;

/**
 * prepare_live_switch()
 * ---------------------
 * Does the one-time work that ends the massive sync, which the first LIVE block
 * would otherwise do in its one transaction, ahead of it instead: one step per
 * call (prepare_live_switch_step()), each committed on its own. A long first
 * LIVE transaction delays going live and holds back the xmin horizon of the
 * whole database for its duration. Called only by prepare_live_switch_idle()
 * while hafbe waits for HAF, never inside a block range's transaction: that one
 * reads HAF's tables, whose locks a step would keep for its whole duration.
 *
 * Starts only within __distance blocks of the estimated chain head, so that a
 * short replay (CI's), which HAF follows with millions of blocks of massive
 * sync, does not build the indexes those batches would then maintain. Whether
 * HAF is ready does not matter: a step that reads a hafd table HAF has not
 * restored yet waits for a later call. A sync that reaches LIVE before the steps
 * are done stays non-forking and runs the rest between its ranges
 * (live_switch_steps_left()).
 *
 * @param _last_block        Last block the context has processed
 * @param _context_btracker  The embedded balance tracker's context (its schema)
 * @returns The step done, NULL when none was done
 */
DROP FUNCTION IF EXISTS hafbe_app.prepare_live_switch(INT);
DROP FUNCTION IF EXISTS hafbe_app.prepare_live_switch(INT, hive.context_name);
CREATE OR REPLACE FUNCTION hafbe_app.prepare_live_switch(_last_block INT, _context_btracker hive.context_name)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  -- rowid indexes started per call once the other steps are done; the 50+
  -- registered tables then fit in the iterations left before LIVE
  __rowid_budget CONSTANT INTERVAL := '60 seconds';
BEGIN
  IF NOT hafbe_app.is_near_head(_last_block) THEN
    RETURN NULL;
  END IF;

  RETURN hafbe_app.prepare_live_switch_step(_last_block, _context_btracker, __rowid_budget);
END
$$;

/**
 * is_near_head()
 * --------------
 * Whether _block is close enough to the estimated chain head for
 * prepare_live_switch() to start: about ten 10000-block iterations before LIVE.
 * FALSE when HAF cannot estimate the head.
 */
CREATE OR REPLACE FUNCTION hafbe_app.is_near_head(_block INT)
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
AS
$$
DECLARE
  -- about 3.5 days of blocks
  __distance CONSTANT INT := 100000;
BEGIN
  RETURN COALESCE(hive.get_estimated_hive_head_block() - _block <= __distance, FALSE);
END
$$;

/**
 * live_switch_steps_left()
 * ------------------------
 * Whether prepare_live_switch_step() has a step left (whether or not it can run
 * now) that keeps the contexts from switching to forking: while it has, a LIVE
 * range of the non-forking contexts is processed as a massive one and the steps
 * run between ranges (log_and_process_blocks(), prepare_live_switch_idle()).
 * FALSE while the balance tracker's finalize is left and it has no
 * finalize_massive_sync_before_forking_step(), only the call that does it all
 * in one transaction: the first LIVE block does that, as before, with a WARNING.
 *
 * @param _context_btracker  The embedded balance tracker's context (its schema)
 */
CREATE OR REPLACE FUNCTION hafbe_app.live_switch_steps_left(_context_btracker hive.context_name)
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
AS
$$
DECLARE
  __done BOOLEAN;
BEGIN
  IF to_regproc(format('%I.finalize_massive_sync_restore_indexes', _context_btracker)) IS NOT NULL THEN
    EXECUTE format('SELECT %I.period_rollups_maintained()', _context_btracker) INTO __done;
    IF NOT __done THEN
      RETURN to_regproc(format('%I.finalize_massive_sync_before_forking_step', _context_btracker)) IS NOT NULL;
    END IF;
    EXECUTE format('SELECT %I.isIndexesCreated()', _context_btracker) INTO __done;
    IF NOT __done THEN
      RETURN TRUE;
    END IF;
  END IF;

  RETURN NOT hafbe_app.account_ops_count_filled()
    OR NOT hafbe_app.isIndexesCreated()
    OR EXISTS (SELECT 1 FROM hafbe_app.tables_without_rowid_index(ARRAY['hafbe_app', _context_btracker]));
END
$$;

/**
 * live_switch_step_lock_key()
 * ---------------------------
 * The transaction advisory lock a step of prepare_live_switch_idle() holds to
 * its commit and every block range's transaction from its start
 * (wait_for_live_switch_step()), so that the two never overlap.
 */
CREATE OR REPLACE FUNCTION hafbe_app.live_switch_step_lock_key()
RETURNS BIGINT
LANGUAGE sql IMMUTABLE
AS
$$
  SELECT hashtext('hafbe_app live switch step')::BIGINT
$$;

/**
 * wait_for_live_switch_step()
 * ---------------------------
 * Called first in every block range's transaction: takes the lock of
 * live_switch_step_lock_key() to its commit, so that prepare_live_switch_idle()
 * starts no step meanwhile; if a step holds it, logs the step's session and
 * how long it has run, and waits for it to commit (one step at most: none
 * starts while HAF has blocks past hafbe's).
 */
CREATE OR REPLACE FUNCTION hafbe_app.wait_for_live_switch_step()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  __key CONSTANT BIGINT := hafbe_app.live_switch_step_lock_key();
  __start_ts TIMESTAMPTZ;
  __pid INT;
  __running INTERVAL;
BEGIN
  IF pg_try_advisory_xact_lock(__key) THEN
    RETURN;
  END IF;

  __start_ts := clock_timestamp();
  SELECT a.pid, __start_ts - a.xact_start INTO __pid, __running
  FROM pg_locks l
  JOIN pg_stat_activity a ON a.pid = l.pid
  WHERE l.locktype = 'advisory' AND l.granted AND l.database = (SELECT d.oid FROM pg_database d WHERE d.datname = current_database())
    AND l.classid = ((__key >> 32) & 4294967295)::OID AND l.objid = (__key & 4294967295)::OID AND l.objsubid = 1
  LIMIT 1;
  RAISE NOTICE '[LIVE SWITCH] block range waits for the step of prepare_live_switch_idle() in pid %, running for % s',
    __pid, ROUND(EXTRACT(epoch FROM __running), 3);
  PERFORM pg_advisory_xact_lock(__key);
  RAISE NOTICE '[LIVE SWITCH] block range waited % s for the step of prepare_live_switch_idle()',
    ROUND(EXTRACT(epoch FROM clock_timestamp() - __start_ts), 3);
END
$$;

/**
 * prepare_live_switch_idle()
 * --------------------------
 * prepare_live_switch() while hafbe has nothing to process: after a replay hafbe
 * catches up with HAF's replay head and then gets no block until HAF has
 * restored its indexes and gone live, which took about 2 hours on mainnet; once
 * HAF is ready, between the non-forking LIVE ranges of irreversible blocks that
 * hafbe processes while steps are left (live_switch_steps_left()). Called by
 * main() when hive.app_next_iteration() delivers nothing, and by
 * scripts/process_blocks.sh beside haf_app_driver.py, which calls nothing between
 * ranges; the caller commits each step.
 *
 * Starts no step once _context_hafbe is forking (its first LIVE block did the
 * rest), once HAF is ready (hive.is_instance_ready()) and no step that keeps the
 * contexts non-forking is left (the first LIVE block comes next and does the
 * rest), or unless it has processed HAF's last irreversible block. A step never
 * overlaps a block range: it takes the lock of
 * live_switch_step_lock_key() (none when a range holds it) and then checks the
 * group's hafd.contexts rows (FOR NO KEY UPDATE SKIP LOCKED, which the block
 * processor's iteration updates at its start) in a subtransaction it rolls back,
 * so that it holds neither them nor HAF's contexts gate for the step: the next
 * iteration starts at once and its range waits for the step's commit in
 * wait_for_live_switch_step().
 *
 * @param _context_hafbe     hafbe's context, the group's lead
 * @param _context_btracker  The embedded balance tracker's context (its schema)
 * @returns The step done, NULL when none was done
 */
CREATE OR REPLACE FUNCTION hafbe_app.prepare_live_switch_idle(_context_hafbe hive.context_name, _context_btracker hive.context_name)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  __contexts CONSTANT TEXT[] := ARRAY[_context_hafbe, _context_btracker];
  __locked INT;
BEGIN
  -- the checks are repeated after the contexts' check; these keep the
  -- far-from-head massive sync from taking any lock
  IF hive.app_is_forking(_context_hafbe)
     OR (hive.is_instance_ready() AND NOT hafbe_app.live_switch_steps_left(_context_btracker))
     OR hive.app_get_current_block_num(_context_hafbe) < hive.app_get_irreversible_block()
     OR NOT hafbe_app.is_near_head(hive.app_get_current_block_num(_context_hafbe)) THEN
    RETURN NULL;
  END IF;

  IF NOT pg_try_advisory_xact_lock(hafbe_app.live_switch_step_lock_key()) THEN
    RETURN NULL;
  END IF;

  -- rolled back to release the rows and the gate: an iteration that locks them
  -- after this waits for the step only once its range starts
  BEGIN
    -- as hive.app_next_iteration() does before it touches hafd.contexts
    IF to_regprocedure('hive.app_enter_contexts_gate()') IS NOT NULL THEN
      PERFORM hive.app_enter_contexts_gate();
    END IF;
    PERFORM 1 FROM hafd.contexts c WHERE c.name::TEXT = ANY(__contexts) FOR NO KEY UPDATE SKIP LOCKED;
    GET DIAGNOSTICS __locked = ROW_COUNT;
    RAISE SQLSTATE 'HBE01';
  EXCEPTION WHEN SQLSTATE 'HBE01' THEN
    NULL;
  END;
  IF __locked < cardinality(__contexts)
     OR hive.app_is_forking(_context_hafbe)
     OR (hive.is_instance_ready() AND NOT hafbe_app.live_switch_steps_left(_context_btracker))
     OR hive.app_get_current_block_num(_context_hafbe) < hive.app_get_irreversible_block() THEN
    RETURN NULL;
  END IF;

  RETURN hafbe_app.prepare_live_switch(hive.app_get_current_block_num(_context_hafbe), _context_btracker);
END
$$;

/**
 * log_and_process_blocks()
 * ------------------------
 * High-level orchestrator that coordinates multi-component processing.
 * Manages both Balance Tracker and HAF Block Explorer processing with timing.
 *
 * Execution sequence:
 * 0. Wait for a step of prepare_live_switch_idle() in flight, if any, and keep
 *    the next from starting (wait_for_live_switch_step())
 * 1. Log block range or block number (based on stage); on the first LIVE
 *    block, the end of the massive sync and the switch to forking, each step
 *    logged with its duration ([LIVE SWITCH] NOTICEs). A LIVE range of the
 *    non-forking contexts while steps are left (live_switch_steps_left()) is
 *    not the first LIVE block: it is processed as a massive one, and the
 *    contexts stay non-forking (irreversible blocks only) until a range finds
 *    the last step committed
 * 2. Call btracker_process_blocks() (Balance Tracker) - measure time
 * 3. Call hafbe_app.process_blocks() (HAF Block Explorer) - measure time
 * 4. Call hive.app_state_providers_update() (HAF core state) - measure time
 * 5. Insert timing metrics into sync_time_logs
 * 6. Update app_status with reporting timestamps
 * The end-of-sync steps of hafbe and the balance tracker are not run here but
 * between ranges, each in its own transaction (prepare_live_switch_idle()).
 *
 * @param _context_hafbe    HAF context name for hafbe
 * @param _context_btracker HAF context name for balance tracker
 * @param _block_range      Range of blocks to process
 */
CREATE OR REPLACE FUNCTION hafbe_app.log_and_process_blocks(
    _context_hafbe hive.context_name,
    _context_btracker hive.context_name,
    _block_range hive.blocks_range
)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  __start_ts TIMESTAMPTZ;
  __end_ts   TIMESTAMPTZ;
  _time      JSONB = '{}'::JSONB;
  __massive  BOOLEAN := hive.get_current_stage_name(_context_hafbe) = 'MASSIVE_PROCESSING';
  -- a LIVE range of the non-forking contexts while steps are left
  __pre_live BOOLEAN := FALSE;
  -- the LIVE range that switches the contexts to forking
  __first_live BOOLEAN := FALSE;
  __step_ts  TIMESTAMPTZ;
  __finalized BOOLEAN;
BEGIN
  PERFORM hafbe_app.wait_for_live_switch_step();
  -- after the wait: the step it waited for may have been the last
  IF NOT __massive AND NOT hive.app_is_forking(_context_hafbe) THEN
    __pre_live := hafbe_app.live_switch_steps_left(_context_btracker);
    __first_live := NOT __pre_live;
  END IF;
  __step_ts := clock_timestamp();
  IF __massive THEN
    RAISE NOTICE '[MASSIVE] Attempting to process a block range: <%, %>', _block_range.first_block, _block_range.last_block;
  ELSIF __pre_live THEN
    -- btracker_process_blocks() would run the balance tracker's whole finalize
    -- here, and the switch to forking needs the steps done
    RAISE NOTICE '[LIVE SWITCH] block range <%, %> before LIVE: steps left, processed as massive, not forking yet',
      _block_range.first_block, _block_range.last_block;
  ELSE
    IF __first_live THEN
      RAISE NOTICE '[LIVE SWITCH] first LIVE block %: ending the massive sync', _block_range.first_block;
    END IF;
    -- Transition both contexts to forking together on first LIVE block.
    -- This MUST happen here (not in individual processors) because
    -- set_forking reattaches contexts at irreversible_block. If only one
    -- context transitions, they desync and app_next_iteration fails with
    -- "Contexts {hafbe_app,hafbe_bal} are not synchronized".
    -- Idempotent in HAF: no-op after first LIVE block.
    --
    -- BEFORE forking is enabled, fill account_ops_count (massive sync leaves it to
    -- this point), up to the block before this range, which single_processing()
    -- adds. First in the transaction: it may wait for hived to restore
    -- hafd.account_operations, and must not hold locks of the writes below while
    -- hived re-attaches the constraints of its tables.
    PERFORM hafbe_app.finalize_account_ops_count(_block_range.first_block - 1);
    __step_ts := hafbe_app.log_live_switch_step(__first_live, 'finalize_account_ops_count', __step_ts);
    --
    -- Then let the balance tracker do the part of its
    -- massive-sync finalization that bulk-writes registered tables (it backfills
    -- ~70M deferred by-day/by-month rollup rows). Once the contexts are forking,
    -- HAF's rewind triggers copy every inserted row into the shadow tables; doing
    -- the backfill after this point left hafd.shadow_hafbe_bal_balance_history_by_day
    -- as a 6.7 GB file of empty pages, which never shrinks and which HAF's
    -- per-block cleanup scans in full: 0.4-1.1 s lost on every later block
    -- (haf#346). Left to itself the balance tracker would only get to it inside
    -- btracker_process_blocks() below, i.e. too late. The function is a no-op
    -- once done, so calling it on every LIVE block costs one index lookup; a
    -- sync that ran prepare_live_switch()'s balance tracker steps leaves it, and
    -- the index restore in btracker_process_blocks() below, nothing to do.
    -- Looked up dynamically so this keeps working against an older balance
    -- tracker that does not have it yet.
    IF to_regproc('finalize_massive_sync_before_forking') IS NOT NULL THEN
      IF __first_live AND to_regproc(format('%I.period_rollups_maintained', _context_btracker)) IS NOT NULL THEN
        EXECUTE format('SELECT %I.period_rollups_maintained()', _context_btracker) INTO __finalized;
        IF NOT __finalized THEN
          RAISE WARNING '[LIVE SWITCH] first LIVE block %: HAF went live before the steps between ranges finished the balance tracker''s finalize; it runs here from %',
            _block_range.first_block, hafbe_app.finalize_step_name(_context_btracker);
        END IF;
      END IF;
      EXECUTE format('SELECT finalize_massive_sync_before_forking(%L)', _context_btracker);
    END IF;
    __step_ts := hafbe_app.log_live_switch_step(__first_live, 'finalize_massive_sync_before_forking (balance tracker)', __step_ts);
    -- After those bulk writes, once.
    IF __first_live THEN
      PERFORM hafbe_app.request_tables_freeze();
    END IF;
    __step_ts := hafbe_app.log_live_switch_step(__first_live, 'request_tables_freeze', __step_ts);
    -- HAF builds the hive_rowid index of every registered table of both contexts
    -- that prepare_live_switch() did not build ahead
    PERFORM hive.app_context_set_forking(ARRAY[_context_hafbe, _context_btracker]);
    __step_ts := hafbe_app.log_live_switch_step(__first_live, 'hive.app_context_set_forking', __step_ts);
    -- create_hafbe_indexes() leaves them to here when it ran in HAF's index phase
    IF __first_live THEN
      PERFORM hafbe_app.register_comment_search_indexes();
    END IF;
    __step_ts := hafbe_app.log_live_switch_step(__first_live, 'register_comment_search_indexes', __step_ts);
    RAISE DEBUG '[SINGLE]  Attempting to process block: <%>', _block_range.first_block;
  END IF;

  SELECT hafbe_backend.get_sync_time(_time, 'time_on_start') INTO _time;
  IF __pre_live THEN
    CALL btracker_massive_processing(_block_range.first_block, _block_range.last_block, false);
  ELSE
    PERFORM btracker_process_blocks(_context_btracker, _block_range, false);
  END IF;
  SELECT hafbe_backend.get_sync_time(_time, 'btracker') INTO _time;
  __step_ts := hafbe_app.log_live_switch_step(__first_live, 'btracker_process_blocks', __step_ts);

  SELECT hafbe_backend.get_sync_time(_time, 'time_on_start') INTO _time;
  IF __pre_live THEN
    CALL hafbe_app.massive_processing(_block_range.first_block, _block_range.last_block, false);
  ELSE
    PERFORM hafbe_app.process_blocks(_context_hafbe, _block_range, false);
  END IF;
  SELECT hafbe_backend.get_sync_time(_time, 'hafbe') INTO _time;
  __step_ts := hafbe_app.log_live_switch_step(__first_live, 'hafbe_app.process_blocks', __step_ts);

  SELECT hafbe_backend.get_sync_time(_time, 'time_on_start') INTO _time;
  PERFORM hive.app_state_providers_update(_block_range.first_block, _block_range.last_block, _context_hafbe);
  SELECT hafbe_backend.get_sync_time(_time, 'state_provider') INTO _time;
  __step_ts := hafbe_app.log_live_switch_step(__first_live, 'hive.app_state_providers_update', __step_ts);

  INSERT INTO hafbe_app.sync_time_logs (block_num, time_json) VALUES (_block_range.first_block, _time);

  -- per-range timing: a batch summary in massive sync, one line per block at
  -- head - the driver's periodic summary covers the latter, so DEBUG there
  IF __massive OR __pre_live THEN
    RAISE NOTICE 'Processed blocks in % seconds',
    ROUND(EXTRACT(epoch FROM (SELECT clock_timestamp() - last_reported_at FROM hafbe_app.app_status LIMIT 1)), 3);
    RAISE NOTICE 'Block processing running for % minutes',
    ROUND((EXTRACT(epoch FROM (SELECT clock_timestamp() - started_processing_at FROM hafbe_app.app_status LIMIT 1)) / 60)::NUMERIC, 2);
  ELSE
    RAISE DEBUG 'Processed block in % seconds',
    ROUND(EXTRACT(epoch FROM (SELECT clock_timestamp() - last_reported_at FROM hafbe_app.app_status LIMIT 1)), 3);
  END IF;
  UPDATE hafbe_app.app_status SET last_reported_at = clock_timestamp();

END
$$;

-- ============================================================================
-- APPLICATION ENTRY POINT
-- ============================================================================

/**
 * main()
 * ------
 * Application entry point that starts the block processing loop.
 * Called by scripts/process_blocks.sh to begin syncing.
 *
 * Behavior:
 * 1. Initializes timing timestamps in app_status
 * 2. Enables processing via allowProcessing()
 * 3. Enters infinite loop calling hive.app_next_iteration()
 * 4. Processes each block range via log_and_process_blocks(); when there is
 *    none, does the next step of the work that ends the massive sync
 *    (prepare_live_switch_idle()), if any
 * 5. Exits when continueProcessing() returns FALSE
 *
 * To stop: Call stopProcessing() from another session and commit.
 *
 * @param _appContext         HAF context name for hafbe
 * @param _appContext_btracker HAF context name for balance tracker
 * @param _maxBlockLimit      Optional maximum block to process (for testing)
 */
CREATE OR REPLACE PROCEDURE hafbe_app.main(
    IN _appContext hive.context_name,
    IN _appContext_btracker hive.context_name,
    IN _maxBlockLimit INT = NULL
)
LANGUAGE plpgsql
AS
$$
DECLARE
  _blocks_range hive.blocks_range := (0,0);
BEGIN
  -- Block until any active haf_block_explorer installer releases its
  -- exclusive lock; held by this session until main() returns. Covers the
  -- hafbe_app and embedded hafbe_bal contexts driven by this loop. A HAF older
  -- than the lock helpers has none: run without the lock, as install_app.sh
  -- does when its lock wrapper is absent.
  IF to_regprocedure('hive.acquire_app_block_processor_locks(text[])') IS NOT NULL THEN
    PERFORM hive.acquire_app_block_processor_locks(ARRAY['haf_block_explorer']);
  ELSE
    RAISE WARNING 'This HAF has no hive.acquire_app_block_processor_locks; processing blocks without the haf_block_explorer application lock';
  END IF;

  IF _maxBlockLimit IS NOT NULL THEN
    RAISE NOTICE 'Max block limit is specified as: %', _maxBlockLimit;
  END IF;

  --used in time logs
  UPDATE hafbe_app.app_status
  SET last_reported_at = clock_timestamp(),
      started_processing_at = clock_timestamp();

  PERFORM hafbe_app.allowProcessing();

  RAISE NOTICE 'Last block processed by application: %', hive.app_get_current_block_num(_appContext);

  RAISE NOTICE 'Entering application main loop...';

  LOOP
    CALL hive.app_next_iteration(
      ARRAY[_appContext, _appContext_btracker],
      _blocks_range,
      _override_max_batch => NULL,
      _limit => _maxBlockLimit);

    IF NOT hafbe_app.continueProcessing() THEN
      ROLLBACK;
      RAISE NOTICE 'Exiting application main loop at processed block: %.', hive.app_get_current_block_num(_appContext);
      RETURN;
    END IF;

    IF _blocks_range IS NULL THEN
      -- committed by the next hive.app_next_iteration()
      IF hafbe_app.prepare_live_switch_idle(_appContext, _appContext_btracker) IS NULL THEN
        RAISE INFO 'Waiting for next block...';
      END IF;
      CONTINUE;
    END IF;

    PERFORM hafbe_app.log_and_process_blocks(_appContext, _appContext_btracker, _blocks_range);
  END LOOP;

  ASSERT FALSE, 'Cannot reach this point';
END
$$;

-- ============================================================================
-- INDEX CREATION
-- ============================================================================

/**
 * register_haf_indexes()
 * -----------------------
 * Register indexes on HAF tables (hafd.operations, hafd.blocks)
 * that are needed by hafbe's API endpoints.
 *
 * Only registers the indexes (status='missing' in hafd.indexes_constraints,
 * 'created' for one that already exists); hived builds them. Who builds them
 * depends on when this runs:
 * - before HAF's index phase (register_haf_indexes_before_index_phase() at
 *   install): hive.restore_indexes, with a plain CREATE INDEX alongside HAF's
 *   own indexes, while early-start apps keep processing blocks;
 * - after it (create_hafbe_indexes() at hafbe's MASSIVE->LIVE switch): hived's
 *   poll_and_create_indexes() thread, with CREATE INDEX CONCURRENTLY, which
 *   holds back the xmin horizon of every other app for the whole build.
 * Registering an already registered command is a no-op, so both may run. * The comment search indexes are not among them: see
 * register_comment_search_indexes().
 */
CREATE OR REPLACE FUNCTION hafbe_app.register_haf_indexes()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  __blocksearch BOOLEAN;
BEGIN
  SELECT blocksearch_indexes INTO __blocksearch FROM hafbe_app.app_status LIMIT 1;

  RAISE NOTICE 'Registering HAF index dependencies for hafbe_app...';

  -- Always-on: block hash lookup (used by get_input_type)
  PERFORM hive.app_register_index_dependency(
    'hafbe_app',
    'CREATE UNIQUE INDEX IF NOT EXISTS uq_blocks_hash ON hafd.blocks USING btree (hash)'
  );

  -- Optional: block search indexes
  IF __blocksearch THEN
    RAISE NOTICE 'Registering block search indexes...';

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_vote_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 0$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 1$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_parent_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'parent_author'), jsonb_extract_path_text(body_value,'parent_permlink')) WHERE op_type_id = 1$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_delete_comment_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id IN (17, 73)$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_options_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 19$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_author_reward_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 51$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_curation_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 52$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_benefactor_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 63$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_payout_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 61$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_reward_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 53$idx$);

    PERFORM hive.app_register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_effective_vote_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 72$idx$);
  ELSE
    RAISE NOTICE 'Skipping block search indexes (blocksearch_indexes is false).';
  END IF;

  RAISE NOTICE 'HAF indexes registered.';
END
$$;

/**
 * register_comment_search_indexes()
 * ---------------------------------
 * Register the three hive_operations_comment_search_* indexes on hafd.operations,
 * which only get_comment_operations and get_comment_permlinks read (behind
 * validate_comment_search_indexes()).
 *
 * Called from create_hafbe_indexes() once HAF is ready and from hafbe's first
 * LIVE block, never at install nor in HAF's index phase: built
 * in HAF's index phase they were its critical path (35, 6.3 and 4.9 GB, over an
 * hour each on mainnet). Registered after it, hived's poll_and_create_indexes()
 * builds them with CREATE INDEX CONCURRENTLY, deferred while any context finalizes
 * its sync. Registering an already registered or existing index is a no-op.
 */
CREATE OR REPLACE FUNCTION hafbe_app.register_comment_search_indexes()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  RAISE NOTICE 'Registering comment search indexes for hafbe_app...';

  PERFORM hive.app_register_index_dependency(
    'hafbe_app',
    $cmd$
    CREATE INDEX IF NOT EXISTS hive_operations_comment_search_permlink ON hafd.operations USING btree
    (
        (body_value ->>'author'),
        hafd.operation_id_to_block_num(id) DESC
    )
    WHERE op_type_id = 1
    $cmd$
  );

  PERFORM hive.app_register_index_dependency(
    'hafbe_app',
    $cmd$
    CREATE INDEX IF NOT EXISTS hive_operations_comment_search_permlink_parent_author ON hafd.operations USING btree
    (
        (body_value ->>'author'),
        (body_value ->>'parent_author'),
        hafd.operation_id_to_block_num(id) DESC
    )
    WHERE op_type_id = 1
    $cmd$
  );

  PERFORM hive.app_register_index_dependency(
    'hafbe_app',
    $cmd$
    CREATE INDEX IF NOT EXISTS hive_operations_comment_search_permlink_author ON hafd.operations USING btree
    (
        (body_value ->>'author'),
        (body_value ->>'permlink')
    )
    WHERE op_type_id IN (0, 1, 17, 19, 51, 52, 53, 61, 63, 72, 73)
    $cmd$
  );

  RAISE NOTICE 'Comment search indexes registered.';
END
$$;

/**
 * register_haf_indexes_before_index_phase()
 * -----------------------------------------
 * Install-time registration of the HAF table indexes: registers them only while
 * HAF has not finished its index phase (hive.is_instance_ready() is false: hived
 * not started yet, or still replaying), so that hive.restore_indexes builds them
 * in that phase. Onto a HAF that is already ready it registers nothing and leaves
 * them to create_hafbe_indexes() at hafbe's MASSIVE->LIVE switch, as an install
 * onto a live HAF would otherwise start concurrent builds on hafd.operations
 * before hafbe has synced at all.
 *
 * Reads app_status.blocksearch_indexes, so it must run after install_app.sh sets it.
 */
CREATE OR REPLACE FUNCTION hafbe_app.register_haf_indexes_before_index_phase()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  IF hive.is_instance_ready() THEN
    RAISE NOTICE 'HAF has finished its index phase: HAF indexes are registered when haf_block_explorer goes LIVE.';
    RETURN;
  END IF;

  PERFORM hafbe_app.register_haf_indexes();
END
$$;

/**
 * create_hafbe_indexes()
 * ----------------------
 * Create performance indexes on hafbe's own tables and HAF tables for API queries.
 * Called once when transitioning from MASSIVE to LIVE processing.
 *
 * Indexes are deferred until after initial sync because:
 * 1. Building indexes on empty/small tables is fast
 * 2. Maintaining indexes during bulk inserts is slow
 * 3. Better to bulk load then index
 *
 * Index Purposes:
 * ---------------
 * Witness Votes:
 *   - current_witness_votes_witness_id: Filter by witness
 *   - witness_votes_history_witness_id_source_op: Time-ordered history
 *   - witness_votes_history_witness_voter: Efficient voter filtering
 *   - witness_votes_history_source_op_brin: Block-range suffix scans with no witness
 *     filter (the daily-change cache refresh)
 *
 * Account Proxies:
 *   - account_proxies_history_account_id_source_op: Time-ordered history (also serves account filtering)
 *   - account_proxies_history_source_op: Block-range scans with no account filter
 *     (the witness vote change by cause)
 *   - current_account_proxies_proxy_id: Filter by proxy
 *
 * Block Operations:
 *   - block_operations_block_num: Filter by block
 *   - block_operations_op_type_id_block_num: Unique constraint on type+block
 */
CREATE OR REPLACE FUNCTION hafbe_app.create_hafbe_indexes()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  -- Indexes on hafbe_app's own tables
  CREATE INDEX IF NOT EXISTS current_witness_votes_witness_id ON hafbe_app.current_witness_votes USING btree (witness_id);

  --Can only vote once every 3 seconds, so sorting by block_num is sufficient
  CREATE INDEX IF NOT EXISTS witness_votes_history_witness_id_source_op ON hafbe_app.witness_votes_history USING btree (witness_id, hafd.operation_id_to_block_num( source_op ));

  -- Index for efficient voter filtering in get_witness_votes_history endpoint
  CREATE INDEX IF NOT EXISTS witness_votes_history_witness_voter ON hafbe_app.witness_votes_history USING btree (witness_id, voter_id);

  -- Cache 4 of process_witness_votes_cache() reads a source_op range suffix of this
  -- table on every LIVE block and has no witness filter, so neither index above can
  -- serve it (both lead with witness_id). source_op rises monotonically with
  -- insertion order, which is the ideal shape for BRIN: near-zero maintenance cost
  -- and a tiny index, versus a seq scan of a forever-growing table every ~3 seconds.
  -- autosummarize: this table is append-only and gets no vacuum request of its own
  -- (only the cache tables do), so without it the newest ranges -- exactly the ones
  -- the daily-change scan targets -- stay unsummarized until an autovacuum happens to
  -- fire, and unsummarized ranges always test as matching.
  CREATE INDEX IF NOT EXISTS witness_votes_history_source_op_brin ON hafbe_app.witness_votes_history USING brin (source_op) WITH (autosummarize = on);

  CREATE INDEX IF NOT EXISTS account_proxies_history_account_id_source_op ON hafbe_app.account_proxies_history USING btree (account_id, source_op);
  -- The witness vote change by cause reads the proxy changes of a window, a
  -- source_op range with no account filter.
  CREATE INDEX IF NOT EXISTS account_proxies_history_source_op ON hafbe_app.account_proxies_history USING btree (source_op);
  CREATE INDEX IF NOT EXISTS current_account_proxies_proxy_id ON hafbe_app.current_account_proxies USING btree (proxy_id);
  CREATE INDEX IF NOT EXISTS block_operations_block_num ON hafbe_app.block_operations USING btree (block_num);
  CREATE UNIQUE INDEX IF NOT EXISTS block_operations_op_type_id_block_num ON hafbe_app.block_operations USING btree (op_type_id, block_num);

  -- Operation type stats: PK covers (updated_at, op_type_id). Secondary index for
  -- filtered-by-op_type lookups (e.g. `op-types` query parameter on the endpoint).
  CREATE INDEX IF NOT EXISTS operation_type_stats_by_day_op_type_idx
    ON hafbe_app.operation_type_stats_by_day USING btree (op_type_id, updated_at);
  CREATE INDEX IF NOT EXISTS operation_type_stats_by_month_op_type_idx
    ON hafbe_app.operation_type_stats_by_month USING btree (op_type_id, updated_at);
  CREATE INDEX IF NOT EXISTS account_parameters_created ON hafbe_app.account_parameters USING btree (created) WHERE created IS NOT NULL;

  -- Proposal votes: time-ordered lookup per proposal (mirrors witness_votes_history pattern)
  CREATE INDEX IF NOT EXISTS proposal_votes_history_proposal_id_source_op ON hafbe_app.proposal_votes_history USING btree (proposal_id, hafd.operation_id_to_block_num(source_op));
  -- Proposal votes: voter-filtered lookup per proposal
  CREATE INDEX IF NOT EXISTS proposal_votes_history_proposal_voter ON hafbe_app.proposal_votes_history USING btree (proposal_id, voter_id);
  -- Current proposal votes: covers by_proposal_voter sort (proposal_id, voter_id).
  -- The PK (voter_id, proposal_id) already covers by_voter_proposal.
  CREATE INDEX IF NOT EXISTS current_proposal_votes_proposal_voter ON hafbe_app.current_proposal_votes USING btree (proposal_id, voter_id);

  -- Proposals listing: sort by start_date/end_date (PK already covers proposal_id sort).
  -- creator_id index is omitted: the endpoint sorts by account name (string),
  -- not by creator_id, so a btree on creator_id cannot back that ORDER BY.
  CREATE INDEX IF NOT EXISTS current_proposals_start_date   ON hafbe_app.current_proposals USING btree (start_date, proposal_id);
  CREATE INDEX IF NOT EXISTS current_proposals_end_date     ON hafbe_app.current_proposals USING btree (end_date, proposal_id);

  -- total_votes index omitted: proposal_vote_stats_cache is sparse (proposals
  -- with zero votes have no row) so COALESCE(vsc.total_votes, 0) in ORDER BY
  -- prevents the planner from using a btree index. Revisit if the cache is
  -- made dense.

  -- Register indexes on HAF tables an install onto a ready HAF left out (see
  -- register_haf_indexes_before_index_phase()); a no-op for the ones it registered.
  PERFORM hafbe_app.register_haf_indexes();
  -- Never registered at install nor in HAF's index phase (prepare_live_switch_idle()
  -- may get here then), so that the phase does not build them; the first LIVE
  -- block registers them then.
  IF hive.is_instance_ready() THEN
    PERFORM hafbe_app.register_comment_search_indexes();
  END IF;

  -- For a database whose massive sync is finished from outside the main loop
  -- (CI's sync job): prepare_live_switch() or the first LIVE block does it
  -- otherwise, after which this is a no-op.
  PERFORM hafbe_app.finalize_account_ops_count(hive.app_get_current_block_num('hafbe_app'));
  IF NOT hive.app_is_forking('hafbe_app') THEN
    PERFORM hafbe_app.request_tables_freeze();
  END IF;
END
$$;


-- ============================================================================
-- GENERIC DRIVER ENTRY POINT AND APPLICATION REGISTRY (haf#341)
-- ============================================================================

/**
 * process_blocks()
 * ----------------
 * Entry point for the generic HAF block-processing driver (haf_app_driver.py):
 * processes one range delivered by hive.app_next_iteration for the
 * hafbe_app + embedded balance-tracker context group. The driver owns the
 * transaction, so this must not COMMIT. search_path is set to the embedded
 * balance tracker's schema because its functions use unqualified names (the
 * legacy loop got it from process_blocks.sh); temp_buffers as the legacy
 * session had.
 *
 * @param _block_range  Range of blocks to process
 */
DO $$
DECLARE
  __btracker_schema VARCHAR;
  __stale_app TEXT;
  __btracker_app TEXT;
BEGIN
  -- this file is loaded with search_path set to the embedded balance tracker schema
  SHOW SEARCH_PATH INTO __btracker_schema;

  EXECUTE format(
    $BODY$
      CREATE OR REPLACE PROCEDURE hafbe_app.process_blocks( _block_range hive.blocks_range )
      LANGUAGE plpgsql
      SET search_path = %I, pg_catalog
      SET temp_buffers = '16MB'
      AS
      $pb$
      BEGIN
        -- main() stamped the start of a processing session for the timing logs;
        -- a gap since the last report means a (re)started processor
        UPDATE hafbe_app.app_status
        SET started_processing_at = clock_timestamp(),
            last_reported_at = clock_timestamp()
        WHERE started_processing_at IS NULL
           OR last_reported_at < clock_timestamp() - interval '5 minutes';

        PERFORM hafbe_app.log_and_process_blocks( 'hafbe_app', %L, _block_range );
      END
      $pb$
    $BODY$, __btracker_schema, __btracker_schema);

  -- A HAF older than the application registry (haf#341; 1.28.6 and older) has
  -- none: install anyway and leave block processing to the legacy main() loop.
  -- scripts/process_blocks.sh asks the registry before it starts the driver, so
  -- the two agree. PL/pgSQL plans the queries below only when they run, so this
  -- check is enough.
  IF to_regclass('hafd.applications') IS NULL THEN
    RAISE WARNING 'This HAF has no application registry (older than haf#341); not registering haf_block_explorer. Block processing will use the legacy main() loop';
    RETURN;
  END IF;

  -- The application registers under the name it locks (--lock=haf_block_explorer in
  -- scripts/process_blocks.sh): HAF's lock helpers find its row by that name. A row
  -- holding the hafbe_app context under another name is left from an install that
  -- registered as hafbe_app; hive.app_register would leave it in place with a NOTICE
  -- and no block processor would start, so refuse rather than migrate it.
  SELECT a.name INTO __stale_app
  FROM hafd.applications a
  WHERE a.name <> 'haf_block_explorer' AND a.contexts @> ARRAY[ 'hafbe_app' ]::TEXT[]
  LIMIT 1;
  IF __stale_app IS NOT NULL THEN
    RAISE EXCEPTION 'The hafbe_app context is registered in the HAF application registry as application %, not haf_block_explorer. Replay haf_block_explorer from scratch, or run SELECT hive.app_unregister(%); and reinstall', __stale_app, quote_literal( __stale_app );
  END IF;

  -- The embedded balance tracker registered its context as an application of its
  -- own during its install (under whichever name it uses); this loop drives it
  -- instead.
  FOR __btracker_app IN
    SELECT a.name FROM hafd.applications a
    WHERE a.name <> 'haf_block_explorer' AND a.contexts @> ARRAY[ __btracker_schema ]::TEXT[]
  LOOP
    PERFORM hive.app_unregister( __btracker_app );
  END LOOP;
  PERFORM hive.app_register( 'haf_block_explorer', ARRAY[ 'hafbe_app', __btracker_schema ]::hive.contexts_group, 'hafbe_app.process_blocks' );

  -- Let the group process irreversible blocks while hived still replays
  -- (psql-massive-index-policy = keep-monotonic). A group starts early only when
  -- every one of its contexts opted in. Block processing reads hafd tables by
  -- block or operation id range, through indexes that policy keeps; the one step
  -- that needs a deferred index waits for it (finalize_account_ops_count). A HAF
  -- older than haf#379 has no such option and starts the group once its indexes
  -- are all restored, as before.
  IF to_regprocedure('hive.app_context_set_early_block_processing(hive.contexts_group, boolean)') IS NOT NULL THEN
    PERFORM hive.app_context_set_early_block_processing( ARRAY[ 'hafbe_app', __btracker_schema ]::hive.contexts_group );
  ELSE
    RAISE NOTICE 'HAF has no hive.app_context_set_early_block_processing: haf_block_explorer starts after HAF''s index restore';
  END IF;
END
$$;

RESET ROLE;
