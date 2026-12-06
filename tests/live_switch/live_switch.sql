-- The work that ends the massive sync, run ahead of the first LIVE block (hafbe_app.prepare_live_switch).
--
-- On a context synced and not forking yet (the run's synced clone), with account_ops_count emptied as
-- the massive sync leaves it:
--   1. prepare_live_switch() does nothing far from the chain head (the clone's head is years old);
--   2. process_account_ops_count() does nothing before the table is filled;
--   3. fill_account_ops_count_ahead() at the block 10000 blocks before the context's block, then
--      process_account_ops_count() over the rest, as the massive iterations after the fill add them,
--      gives every account the count a fill at the context's block gives;
--   4. a second finalize_account_ops_count() (the first LIVE block's) changes nothing;
--   5. with the balance tracker (hafbe_bal) put back as its massive sync leaves it (app indexes
--      dropped through HAF, rollups empty and not backfilled), prepare_live_switch_step() does its
--      finalize_massive_sync_before_forking() in one call and its
--      finalize_massive_sync_restore_indexes() in the next, which leave the rollups backfilled and
--      maintained, the indexes restored and both contexts non-forking; a further step and both
--      balance tracker steps called again change no rollup row;
--   6. then, on a HAF with hive.app_create_rowid_index, prepare_live_switch_step() builds the
--      hive_rowid index of one registered table of hafbe_app or hafbe_bal per call, until every one
--      has a valid index, and then does nothing; on an older HAF it does nothing (set_forking builds
--      them).
-- Each step logs its duration. Skipped on a forking context. Everything is rolled back.

\set ON_ERROR_STOP on

BEGIN;

SET ROLE hafbe_owner;

DO $$
DECLARE
  __to    CONSTANT INT := hive.app_get_current_block_num('hafbe_app');
  __split CONSTANT INT := __to - 10000;
  __ts    TIMESTAMPTZ;
  __rows  INT;
  __diff  INT;
BEGIN
  IF hive.app_is_forking('hafbe_app') THEN
    RAISE NOTICE 'SKIPPED: hafbe_app is forking (LIVE already)';
    RETURN;
  END IF;

  DELETE FROM hafbe_app.account_ops_count;
  DELETE FROM hafbe_app.account_ops_count_kept;
  IF hafbe_app.account_ops_count_filled() THEN
    RAISE EXCEPTION 'account_ops_count_filled() is true before any fill on a non-forking context';
  END IF;

  __ts := clock_timestamp();
  PERFORM hafbe_app.prepare_live_switch(__split, 'hafbe_bal');
  IF hafbe_app.account_ops_count_filled() OR EXISTS (SELECT 1 FROM hafbe_app.account_ops_count) THEN
    RAISE EXCEPTION 'prepare_live_switch(%) filled account_ops_count % blocks from the estimated head',
      __split, hive.get_estimated_hive_head_block() - __split;
  END IF;
  RAISE NOTICE 'prepare_live_switch far from the head: % s', ROUND(EXTRACT(epoch FROM clock_timestamp() - __ts), 3);

  PERFORM hafbe_app.process_account_ops_count(__split + 1, __to);
  IF EXISTS (SELECT 1 FROM hafbe_app.account_ops_count) THEN
    RAISE EXCEPTION 'process_account_ops_count(%, %) wrote to account_ops_count before it was filled', __split + 1, __to;
  END IF;

  __ts := clock_timestamp();
  PERFORM hafbe_app.fill_account_ops_count_ahead(__split);
  SELECT count(*) INTO __rows FROM hafbe_app.account_ops_count;
  RAISE NOTICE 'fill_account_ops_count_ahead(%): % accounts in % s', __split, __rows, ROUND(EXTRACT(epoch FROM clock_timestamp() - __ts), 3);
  IF __rows = 0 OR NOT hafbe_app.account_ops_count_filled() THEN
    RAISE EXCEPTION 'fill_account_ops_count_ahead(%) filled % accounts, account_ops_count_filled() %',
      __split, __rows, hafbe_app.account_ops_count_filled();
  END IF;

  __ts := clock_timestamp();
  PERFORM hafbe_app.process_account_ops_count(__split + 1, __to);
  RAISE NOTICE 'process_account_ops_count(%, %): % s', __split + 1, __to, ROUND(EXTRACT(epoch FROM clock_timestamp() - __ts), 3);

  __ts := clock_timestamp();
  PERFORM hafbe_app.finalize_account_ops_count(__to);
  RAISE NOTICE 'finalize_account_ops_count(%) once filled: % s', __to, ROUND(EXTRACT(epoch FROM clock_timestamp() - __ts), 3);

  SELECT count(*) INTO __diff
  FROM hafbe_app.account_ops_count aoc
  FULL JOIN hafbe_app.account_ops_counts_until(__to) r ON r.account_id = aoc.account_id
  WHERE aoc.ops_count IS DISTINCT FROM r.ops_count;
  IF __diff <> 0 THEN
    RAISE EXCEPTION '% accounts differ between a fill at block % plus blocks <%, %> and a fill at block %',
      __diff, __split, __split + 1, __to, __to;
  END IF;
  SELECT count(*) INTO __rows FROM hafbe_app.account_ops_count;
  RAISE NOTICE 'all % accounts match a fill at block %', __rows, __to;
END
$$;

CREATE FUNCTION pg_temp.tables_without_rowid_index()
RETURNS INT LANGUAGE sql STABLE AS $f$
  SELECT count(*)::INT
  FROM hafd.registered_tables rt
  JOIN hafd.contexts c ON c.id = rt.context_id
  WHERE c.name IN ('hafbe_app', 'hafbe_bal')
    AND NOT EXISTS (
      SELECT 1 FROM pg_index i
      WHERE i.indexrelid = to_regclass(format('%I.%I',
              rt.origin_table_schema, hive.get_rowid_index_name(rt.origin_table_schema, rt.origin_table_name)))
        AND i.indisvalid)
$f$;

CREATE FUNCTION pg_temp.rollup_counts()
RETURNS TEXT LANGUAGE sql STABLE AS $f$
  SELECT format('balance day %s, balance month %s, saving day %s, saving month %s, backfill markers %s',
    (SELECT count(*) FROM hafbe_bal.balance_history_by_day), (SELECT count(*) FROM hafbe_bal.balance_history_by_month),
    (SELECT count(*) FROM hafbe_bal.saving_history_by_day), (SELECT count(*) FROM hafbe_bal.saving_history_by_month),
    (SELECT count(*) FROM hafbe_bal.period_rollups_backfilled))
$f$;

DO $$
DECLARE
  __block CONSTANT INT := hive.app_get_current_block_num('hafbe_app');
  __steps TEXT[] := '{}';
  __step  TEXT;
  __counts TEXT;
  __can_build CONSTANT BOOLEAN :=
    to_regprocedure('hive.app_create_rowid_index(hafd.context_name, text, text)') IS NOT NULL;
  __unindexed INT;
  __rowid_steps INT := 0;
BEGIN
  IF hive.app_is_forking('hafbe_app') THEN
    RETURN;
  END IF;

  SET LOCAL ROLE btracker_owner;
  IF hafbe_bal.isIndexesCreated() THEN
    PERFORM hive.app_save_and_drop_indexes('hafbe_bal');
  END IF;
  DELETE FROM hafbe_bal.period_rollups_backfilled;
  DELETE FROM hafbe_bal.balance_history_by_day;
  DELETE FROM hafbe_bal.balance_history_by_month;
  DELETE FROM hafbe_bal.saving_history_by_day;
  DELETE FROM hafbe_bal.saving_history_by_month;
  SET LOCAL ROLE hafbe_owner;
  IF hafbe_bal.isIndexesCreated() OR hafbe_bal.period_rollups_maintained() OR hive.app_is_forking('hafbe_bal') THEN
    RAISE EXCEPTION 'hafbe_bal not as massive sync leaves it (indexes %, rollups maintained %, forking %)',
      hafbe_bal.isIndexesCreated(), hafbe_bal.period_rollups_maintained(), hive.app_is_forking('hafbe_bal');
  END IF;

  LOOP
    __step := hafbe_app.prepare_live_switch_step(__block, 'hafbe_bal');
    EXIT WHEN __step IS NULL OR __step LIKE 'rowid index %' OR cardinality(__steps) > 4;
    __steps := __steps || __step;
  END LOOP;
  IF __step LIKE 'rowid index %' THEN
    __rowid_steps := 1;
    RAISE NOTICE 'first rowid index step: %', __step;
  END IF;
  -- the sync leaves hafbe's own steps done, though the indexes may be left to here
  IF array_remove(__steps, 'create_hafbe_indexes') IS DISTINCT FROM ARRAY[
       'finalize_massive_sync_before_forking (balance tracker)',
       'finalize_massive_sync_restore_indexes (balance tracker)'] THEN
    RAISE EXCEPTION 'prepare_live_switch_step() did %, not the balance tracker''s two steps one per call', __steps;
  END IF;
  IF NOT hafbe_bal.period_rollups_maintained() OR NOT hafbe_bal.isIndexesCreated()
     OR hive.app_is_forking('hafbe_bal') OR hive.app_is_forking('hafbe_app') THEN
    RAISE EXCEPTION 'after the steps: rollups maintained %, indexes %, forking hafbe_bal %, hafbe_app %',
      hafbe_bal.period_rollups_maintained(), hafbe_bal.isIndexesCreated(),
      hive.app_is_forking('hafbe_bal'), hive.app_is_forking('hafbe_app');
  END IF;
  IF NOT EXISTS (SELECT FROM hafbe_bal.balance_history_by_day) THEN
    RAISE EXCEPTION 'finalize_massive_sync_before_forking() backfilled no balance_history_by_day row';
  END IF;
  __counts := pg_temp.rollup_counts();
  RAISE NOTICE 'balance tracker steps done: %', __counts;

  PERFORM hafbe_bal.finalize_massive_sync_before_forking('hafbe_bal');
  PERFORM hafbe_bal.finalize_massive_sync_restore_indexes('hafbe_bal');
  IF pg_temp.rollup_counts() <> __counts THEN
    RAISE EXCEPTION 'the balance tracker steps called again changed the rollups: % then %', __counts, pg_temp.rollup_counts();
  END IF;

  __unindexed := pg_temp.tables_without_rowid_index();
  RAISE NOTICE 'hive.app_create_rowid_index %, % registered tables without a rowid index after % rowid step(s)',
    CASE WHEN __can_build THEN 'present' ELSE 'absent' END, __unindexed, __rowid_steps;
  IF NOT __can_build AND __rowid_steps <> 0 THEN
    RAISE EXCEPTION 'prepare_live_switch_step() built a rowid index on a HAF without hive.app_create_rowid_index';
  END IF;
  LOOP
    __step := hafbe_app.prepare_live_switch_step(__block, 'hafbe_bal');
    EXIT WHEN __step IS NULL;
    IF NOT __can_build OR __step NOT LIKE 'rowid index %' THEN
      RAISE EXCEPTION 'prepare_live_switch_step() did % after all its steps were done', __step;
    END IF;
    IF pg_temp.tables_without_rowid_index() <> __unindexed - 1 THEN
      RAISE EXCEPTION '% left % registered tables without a rowid index, not %',
        __step, pg_temp.tables_without_rowid_index(), __unindexed - 1;
    END IF;
    __unindexed := __unindexed - 1;
    __rowid_steps := __rowid_steps + 1;
  END LOOP;
  IF __can_build AND pg_temp.tables_without_rowid_index() <> 0 THEN
    RAISE EXCEPTION 'prepare_live_switch_step() stopped with % registered tables without a rowid index',
      pg_temp.tables_without_rowid_index();
  END IF;
  IF hive.app_is_forking('hafbe_bal') OR hive.app_is_forking('hafbe_app') THEN
    RAISE EXCEPTION 'building the rowid indexes switched a context to forking';
  END IF;
  RAISE NOTICE 'rowid index steps: %', __rowid_steps;
END
$$;

ROLLBACK;
