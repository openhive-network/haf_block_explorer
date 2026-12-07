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
--   6. then, on a HAF with hive.app_create_rowid_index, prepare_live_switch_step() with a zero rowid
--      budget builds the hive_rowid index of exactly one registered table of hafbe_app or hafbe_bal,
--      the largest left; with an hour's budget it builds all the rest in one call, largest first
--      (by size before the call), and then does nothing; on an older HAF it does nothing
--      (set_forking builds them);
--   7. prepare_live_switch_idle() (hafbe caught up with HAF and waiting, made the estimated head):
--      with every step done, nothing; with hafbe and the balance tracker as their massive sync leaves
--      them and HAF in its index phase (not ready, only hafd.blocks' core indexes restored), nothing
--      far from the head, and near it, one step per call, the balance tracker's two steps and the
--      rowid indexes, but not the account_ops_count fill nor hafbe's indexes; once HAF restored the
--      hafd.account_operations indexes, those two, without registering the comment search indexes,
--      which create_hafbe_indexes() registers once HAF is ready.
-- Runs as a role that may update hafd tables (haf_admin). Each step logs its duration. Skipped on a
-- forking context. Everything is rolled back.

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

-- the registered tables without a valid rowid index, with their size, largest first
CREATE FUNCTION pg_temp.unindexed_tables()
RETURNS TABLE (tbl TEXT, size BIGINT) LANGUAGE sql STABLE AS $f$
  SELECT format('%I.%I', rt.origin_table_schema, rt.origin_table_name),
    pg_total_relation_size(format('%I.%I', rt.origin_table_schema, rt.origin_table_name)::regclass)
  FROM hafd.registered_tables rt
  JOIN hafd.contexts c ON c.id = rt.context_id
  WHERE c.name IN ('hafbe_app', 'hafbe_bal')
    AND NOT EXISTS (
      SELECT 1 FROM pg_index i
      WHERE i.indexrelid = to_regclass(format('%I.%I',
              rt.origin_table_schema, hive.get_rowid_index_name(rt.origin_table_schema, rt.origin_table_name)))
        AND i.indisvalid)
  ORDER BY 2 DESC
$f$;

CREATE FUNCTION pg_temp.rowid_index_oid(_tbl TEXT)
RETURNS OID LANGUAGE sql STABLE AS $f$
  SELECT to_regclass(format('%I.%I', n.nspname, hive.get_rowid_index_name(n.nspname, c.relname)))::OID
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.oid = _tbl::regclass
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
  __before TEXT[];
  __sizes  BIGINT[];
  __built  TEXT[];
  __built_sizes BIGINT[];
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
    __step := hafbe_app.prepare_live_switch_step(__block, 'hafbe_bal', INTERVAL '0');
    EXIT WHEN __step IS NULL OR __step LIKE 'rowid indexes:%' OR cardinality(__steps) > 4;
    __steps := __steps || __step;
  END LOOP;
  IF __step LIKE 'rowid indexes:%' THEN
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
  IF __can_build AND __unindexed > 0 THEN
    SELECT array_agg(tbl ORDER BY size DESC), array_agg(size ORDER BY size DESC) INTO __before, __sizes
    FROM pg_temp.unindexed_tables();
    __step := hafbe_app.prepare_live_switch_step(__block, 'hafbe_bal', INTERVAL '0');
    SELECT array_agg(b.tbl) INTO __built
    FROM unnest(__before, __sizes) AS b(tbl, size)
    WHERE b.tbl NOT IN (SELECT tbl FROM pg_temp.unindexed_tables());
    IF __step IS DISTINCT FROM format('rowid indexes: 1 built, %s left', __unindexed - 1)
       OR cardinality(__built) IS DISTINCT FROM 1 THEN
      RAISE EXCEPTION 'prepare_live_switch_step() with a zero budget did % and built %, not one rowid index',
        __step, __built;
    END IF;
    IF (SELECT b.size FROM unnest(__before, __sizes) AS b(tbl, size) WHERE b.tbl = __built[1]) <> __sizes[1] THEN
      RAISE EXCEPTION 'prepare_live_switch_step() with a zero budget built % first, not the largest %',
        __built[1], __before[1];
    END IF;
    RAISE NOTICE '% (%)', __step, __built[1];
    __unindexed := __unindexed - 1;
    __rowid_steps := __rowid_steps + 1;
  END IF;

  IF __can_build AND __unindexed > 0 THEN
    SELECT array_agg(tbl ORDER BY size DESC), array_agg(size ORDER BY size DESC) INTO __before, __sizes
    FROM pg_temp.unindexed_tables();
    __step := hafbe_app.prepare_live_switch_step(__block, 'hafbe_bal', INTERVAL '1 hour');
    IF __step IS DISTINCT FROM format('rowid indexes: %s built, 0 left', __unindexed) THEN
      RAISE EXCEPTION 'prepare_live_switch_step() with an hour''s budget did %, not all % rowid indexes left',
        __step, __unindexed;
    END IF;
    -- creation order: a later index gets a higher oid
    SELECT array_agg(b.tbl ORDER BY pg_temp.rowid_index_oid(b.tbl)),
      array_agg(b.size ORDER BY pg_temp.rowid_index_oid(b.tbl))
    INTO __built, __built_sizes
    FROM unnest(__before, __sizes) AS b(tbl, size);
    IF EXISTS (SELECT 1 FROM generate_subscripts(__built_sizes, 1) i
               WHERE i > 1 AND __built_sizes[i] > __built_sizes[i - 1]) THEN
      RAISE EXCEPTION 'prepare_live_switch_step() built % with sizes %, not largest first', __built, __built_sizes;
    END IF;
    RAISE NOTICE '% in one call, largest first: %', __step, __built;
    __rowid_steps := __rowid_steps + 1;
  END IF;

  __step := hafbe_app.prepare_live_switch_step(__block, 'hafbe_bal', INTERVAL '1 hour');
  IF __step IS NOT NULL THEN
    RAISE EXCEPTION 'prepare_live_switch_step() did % after all its steps were done', __step;
  END IF;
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

-- hafbe caught up with HAF's last irreversible block and waiting (prepare_live_switch_idle()), as
-- after a replay while HAF restores its indexes.
DO $$
DECLARE
  __block CONSTANT INT := hive.app_get_current_block_num('hafbe_app');
  __steps TEXT[] := '{}';
  __step  TEXT;
BEGIN
  IF hive.app_is_forking('hafbe_app') THEN
    RETURN;
  END IF;

  -- HAF's last irreversible block is hafbe's, made the estimated chain head
  SET LOCAL ROLE NONE;
  IF NOT (has_table_privilege('hafd.hive_state', 'UPDATE') AND has_table_privilege('hafd.blocks', 'UPDATE')
          AND has_table_privilege('hafd.indexes_constraints', 'UPDATE')
          AND has_table_privilege('hafd.indexes_constraints', 'DELETE')) THEN
    RAISE NOTICE 'SKIPPED prepare_live_switch_idle(): % may not update the hafd tables that fake HAF''s index phase', current_user;
    RETURN;
  END IF;
  UPDATE hafd.hive_state SET consistent_block = __block;
  UPDATE hafd.blocks SET created_at = now() WHERE num = __block;
  SET LOCAL ROLE hafbe_owner;
  IF NOT hafbe_app.is_near_head(__block) THEN
    RAISE EXCEPTION 'block % is not near the estimated head %', __block, hive.get_estimated_hive_head_block();
  END IF;

  -- every step done by the blocks above: nothing left, as for the first LIVE block
  __step := hafbe_app.prepare_live_switch_idle('hafbe_app', 'hafbe_bal');
  IF __step IS NOT NULL THEN
    RAISE EXCEPTION 'prepare_live_switch_idle() did % with every step done', __step;
  END IF;

  -- HAF's index phase: no core index restored but those of hafd.blocks, the comment search
  -- indexes not registered yet
  SET LOCAL ROLE NONE;
  UPDATE hafd.indexes_constraints SET status = 'missing' WHERE contexts @> ARRAY[0] AND table_name <> 'hafd.blocks';
  UPDATE hafd.indexes_constraints SET status = 'created' WHERE contexts @> ARRAY[0] AND table_name = 'hafd.blocks';
  DELETE FROM hafd.indexes_constraints WHERE index_constraint_name LIKE 'hive\_operations\_comment\_search\_%';
  SET LOCAL ROLE hafbe_owner;
  IF hive.is_instance_ready() OR hafbe_app.haf_core_indexes_created('hafd.account_operations')
     OR NOT hafbe_app.haf_core_indexes_created('hafd.blocks') THEN
    RAISE EXCEPTION 'not as in HAF''s index phase: ready %, hafd.account_operations indexes %, hafd.blocks indexes %',
      hive.is_instance_ready(), hafbe_app.haf_core_indexes_created('hafd.account_operations'),
      hafbe_app.haf_core_indexes_created('hafd.blocks');
  END IF;

  -- hafbe and the balance tracker as their massive sync leaves them
  DELETE FROM hafbe_app.account_ops_count;
  DELETE FROM hafbe_app.account_ops_count_kept;
  DROP INDEX hafbe_app.account_proxies_history_source_op;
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
  IF hafbe_app.account_ops_count_filled() OR hafbe_app.isIndexesCreated()
     OR hafbe_bal.isIndexesCreated() OR hafbe_bal.period_rollups_maintained() THEN
    RAISE EXCEPTION 'not as the massive sync leaves it: account_ops_count filled %, hafbe indexes %, hafbe_bal indexes %, rollups maintained %',
      hafbe_app.account_ops_count_filled(), hafbe_app.isIndexesCreated(),
      hafbe_bal.isIndexesCreated(), hafbe_bal.period_rollups_maintained();
  END IF;

  -- caught up, far from the head: nothing
  SET LOCAL ROLE NONE;
  UPDATE hafd.blocks SET created_at = now() - INTERVAL '1 year' WHERE num = __block;
  SET LOCAL ROLE hafbe_owner;
  __step := hafbe_app.prepare_live_switch_idle('hafbe_app', 'hafbe_bal');
  IF __step IS NOT NULL OR hafbe_bal.period_rollups_maintained() THEN
    RAISE EXCEPTION 'prepare_live_switch_idle() did % % blocks from the estimated head',
      __step, hive.get_estimated_hive_head_block() - __block;
  END IF;
  RAISE NOTICE 'caught up, % blocks from the estimated head: no step', hive.get_estimated_hive_head_block() - __block;

  -- caught up near the head in the index phase: the steps that need no missing core index, one per call
  SET LOCAL ROLE NONE;
  UPDATE hafd.blocks SET created_at = now() WHERE num = __block;
  SET LOCAL ROLE hafbe_owner;
  LOOP
    __step := hafbe_app.prepare_live_switch_idle('hafbe_app', 'hafbe_bal');
    EXIT WHEN __step IS NULL OR cardinality(__steps) > 100;
    __steps := __steps || __step;
  END LOOP;
  RAISE NOTICE 'index phase: %', __steps;
  IF __steps[1:2] IS DISTINCT FROM ARRAY[
       'finalize_massive_sync_before_forking (balance tracker)',
       'finalize_massive_sync_restore_indexes (balance tracker)']
     OR EXISTS (SELECT 1 FROM unnest(__steps[3:]) s WHERE s NOT LIKE 'rowid indexes:%') THEN
    RAISE EXCEPTION 'in the index phase prepare_live_switch_idle() did %, not the balance tracker''s two steps then rowid indexes', __steps;
  END IF;
  IF NOT hafbe_bal.period_rollups_maintained() OR NOT hafbe_bal.isIndexesCreated()
     OR hafbe_app.account_ops_count_filled() OR hafbe_app.isIndexesCreated()
     OR hive.app_is_forking('hafbe_bal') OR hive.app_is_forking('hafbe_app') THEN
    RAISE EXCEPTION 'after the index phase steps: rollups maintained %, hafbe_bal indexes %, account_ops_count filled %, hafbe indexes %, forking %',
      hafbe_bal.period_rollups_maintained(), hafbe_bal.isIndexesCreated(), hafbe_app.account_ops_count_filled(),
      hafbe_app.isIndexesCreated(), hive.app_is_forking('hafbe_app');
  END IF;

  -- HAF restored the hafd.account_operations indexes, still in its index phase: the fill, then
  -- hafbe's indexes, which leave the comment search indexes unregistered
  SET LOCAL ROLE NONE;
  UPDATE hafd.indexes_constraints SET status = 'created' WHERE contexts @> ARRAY[0] AND table_name = 'hafd.account_operations';
  SET LOCAL ROLE hafbe_owner;
  __steps := '{}';
  LOOP
    __step := hafbe_app.prepare_live_switch_idle('hafbe_app', 'hafbe_bal');
    EXIT WHEN __step IS NULL OR cardinality(__steps) > 100;
    __steps := __steps || __step;
  END LOOP;
  IF __steps IS DISTINCT FROM ARRAY['fill_account_ops_count_ahead', 'create_hafbe_indexes'] THEN
    RAISE EXCEPTION 'with hafd.account_operations indexed prepare_live_switch_idle() did %, not the fill then hafbe''s indexes', __steps;
  END IF;
  IF NOT hafbe_app.account_ops_count_filled() OR NOT hafbe_app.isIndexesCreated() OR hive.is_instance_ready() THEN
    RAISE EXCEPTION 'after the fill and hafbe''s indexes: filled %, indexes %, HAF ready %',
      hafbe_app.account_ops_count_filled(), hafbe_app.isIndexesCreated(), hive.is_instance_ready();
  END IF;
  IF EXISTS (SELECT 1 FROM hafd.indexes_constraints WHERE index_constraint_name LIKE 'hive\_operations\_comment\_search\_%') THEN
    RAISE EXCEPTION 'create_hafbe_indexes() registered the comment search indexes in HAF''s index phase';
  END IF;
  RAISE NOTICE 'hafd.account_operations indexed: %', __steps;

  -- HAF ready: create_hafbe_indexes() (as from the first LIVE block's
  -- register_comment_search_indexes()) registers them
  SET LOCAL ROLE NONE;
  UPDATE hafd.indexes_constraints SET status = 'created' WHERE contexts @> ARRAY[0];
  SET LOCAL ROLE hafbe_owner;
  PERFORM hafbe_app.create_hafbe_indexes();
  IF (SELECT count(*) FROM hafd.indexes_constraints WHERE index_constraint_name LIKE 'hive\_operations\_comment\_search\_%') <> 3 THEN
    RAISE EXCEPTION 'create_hafbe_indexes() on a ready HAF did not register the three comment search indexes';
  END IF;
END
$$;

ROLLBACK;
