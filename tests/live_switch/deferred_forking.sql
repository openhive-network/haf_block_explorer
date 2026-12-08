-- The switch to forking once HAF is ready and steps of prepare_live_switch_step() are left, as the
-- block processor and scripts/process_blocks.sh's live_switch_prep interleave them: block ranges
-- (log_and_process_blocks()) of the group in the LIVE stage, not forking, and between them
-- prepare_live_switch_idle() with hafbe caught up with HAF's last irreversible block, made the
-- estimated head, and HAF ready. With two steps left:
--   1. a range is processed as a massive one by both applications (btracker_massive_processing(),
--      hafbe_app.massive_processing()), not by their LIVE paths, and leaves the contexts non-forking;
--   2. prepare_live_switch_idle() does the first step; the next range again stays non-forking;
--   3. prepare_live_switch_idle() does the second step, then nothing;
--   4. only the next range switches the contexts to forking (hive.app_context_set_forking()), and
--      processes its block through btracker_process_blocks() and hafbe_app.process_blocks(); the
--      range after it is LIVE without a further switch.
-- The steps, live_switch_steps_left(), the processing, the state providers and the first LIVE
-- block's finalize calls are replaced with recorders: the clone has no blocks past hafbe's, and
-- the switch needs a HAF at the chain head (hive.app_context_set_forking(), replaced, sets the
-- contexts' is_forking). Runs as a role that may update hafd tables and replace HAF's functions
-- (haf_admin). Skipped on a forking context. Everything is rolled back.

\set ON_ERROR_STOP on

SELECT
    hive.app_is_forking('hafbe_app') AS forking,
    has_table_privilege('hafd.hive_state', 'UPDATE') AND has_table_privilege('hafd.blocks', 'UPDATE')
    AND has_table_privilege('hafd.indexes_constraints', 'UPDATE') AND has_table_privilege('hafd.contexts', 'UPDATE')
    AND NOT EXISTS (
        SELECT 1
        FROM pg_proc AS p
        WHERE
            p.oid IN (
                'hive.app_context_set_forking(hive.contexts_group)'::regprocedure,
                'hive.app_state_providers_update(integer, integer, hafd.context_name)'::regprocedure
            )
            AND NOT pg_has_role(current_user, p.proowner, 'MEMBER')
    ) AS may_fake
\gset
\if :forking
\echo SKIPPED the deferred switch to forking: hafbe_app is forking
\quit
\endif
\if :may_fake
\else
\echo SKIPPED the deferred switch to forking: the role may not update the hafd tables that fake a ready HAF nor replace its functions
\quit
\endif

BEGIN;

SET LOCAL search_path = hafbe_bal;
SELECT set_config('live_switch_test.steps_left', '2', TRUE);
SELECT set_config('live_switch_test.calls', '', TRUE);

-- HAF's last irreversible block is hafbe's, made the estimated chain head; HAF ready; the group
-- in the LIVE stage
UPDATE hafd.hive_state SET consistent_block = hive.app_get_current_block_num('hafbe_app');
UPDATE hafd.blocks SET created_at = now()
WHERE num = hive.app_get_current_block_num('hafbe_app');
UPDATE hafd.indexes_constraints SET status = 'created'
WHERE contexts @> ARRAY[0] AND status <> 'created';
UPDATE hafd.contexts SET loop.current_stage = hive.live_stage()
WHERE name IN ('hafbe_app', 'hafbe_bal');

CREATE FUNCTION pg_temp.record(_call TEXT)
RETURNS VOID LANGUAGE sql VOLATILE AS $f$
  SELECT set_config('live_switch_test.calls', concat_ws(', ', NULLIF(current_setting('live_switch_test.calls'), ''), _call), TRUE)
$f$;

-- as its owner: the range runs as hafbe_owner
CREATE OR REPLACE FUNCTION hive.app_context_set_forking(_contexts hive.contexts_group)
RETURNS VOID LANGUAGE plpgsql VOLATILE SECURITY DEFINER AS $f$
BEGIN
  IF NOT hive.app_are_forking(_contexts) THEN
    PERFORM pg_temp.record('set_forking');
    UPDATE hafd.contexts SET is_forking = TRUE WHERE name::TEXT = ANY(_contexts);
  END IF;
END
$f$;
CREATE OR REPLACE FUNCTION hive.app_state_providers_update(_first_block INT, _last_block INT, _context hafd.context_name)
RETURNS VOID LANGUAGE sql VOLATILE AS $f$ SELECT $f$;

SET ROLE btracker_owner;
CREATE OR REPLACE PROCEDURE hafbe_bal.btracker_massive_processing(IN _from INT, IN _to INT, IN _logs BOOLEAN)
LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.record('btracker massive');
END
$f$;
CREATE OR REPLACE FUNCTION hafbe_bal.btracker_process_blocks(_context_name hive.context_name, _block_range hive.blocks_range, _logs BOOLEAN = TRUE)
RETURNS VOID LANGUAGE plpgsql VOLATILE AS $f$
BEGIN
  PERFORM pg_temp.record('btracker live');
END
$f$;
CREATE OR REPLACE FUNCTION hafbe_bal.finalize_massive_sync_before_forking(_context_name hive.context_name)
RETURNS VOID LANGUAGE sql VOLATILE AS $f$ SELECT $f$;

SET ROLE hafbe_owner;
CREATE OR REPLACE FUNCTION hafbe_app.live_switch_steps_left(_context_btracker hive.context_name)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $f$
  SELECT current_setting('live_switch_test.steps_left')::INT > 0
$f$;
CREATE OR REPLACE FUNCTION hafbe_app.prepare_live_switch_step(_last_block INT, _context_btracker hive.context_name, _rowid_budget INTERVAL)
RETURNS TEXT LANGUAGE plpgsql VOLATILE AS $f$
DECLARE
  __left CONSTANT INT := current_setting('live_switch_test.steps_left')::INT;
BEGIN
  IF __left = 0 THEN
    RETURN NULL;
  END IF;
  PERFORM set_config('live_switch_test.steps_left', (__left - 1)::TEXT, TRUE);
  PERFORM pg_temp.record('step');
  RETURN format('fake step, %s left', __left - 1);
END
$f$;
CREATE OR REPLACE PROCEDURE hafbe_app.massive_processing(IN _from INT, IN _to INT, IN _logs BOOLEAN)
LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.record('hafbe massive');
END
$f$;
CREATE OR REPLACE FUNCTION hafbe_app.process_blocks(_context_name hive.context_name, _block_range hive.blocks_range, _logs BOOLEAN = TRUE)
RETURNS VOID LANGUAGE plpgsql VOLATILE AS $f$
BEGIN
  PERFORM pg_temp.record('hafbe live');
END
$f$;
CREATE OR REPLACE FUNCTION hafbe_app.finalize_account_ops_count(_last_block INT)
RETURNS VOID LANGUAGE sql VOLATILE AS $f$ SELECT $f$;
CREATE OR REPLACE FUNCTION hafbe_app.request_tables_freeze()
RETURNS VOID LANGUAGE sql VOLATILE AS $f$ SELECT $f$;
CREATE OR REPLACE FUNCTION hafbe_app.register_comment_search_indexes()
RETURNS VOID LANGUAGE sql VOLATILE AS $f$ SELECT $f$;

DO $$
DECLARE
  __block CONSTANT INT := hive.app_get_current_block_num('hafbe_app');
  __log TEXT[] := '{}';
  __expected CONSTANT TEXT[] := ARRAY[
    'range: btracker massive, hafbe massive; forking f',
    'idle: fake step, 1 left',
    'range: btracker massive, hafbe massive; forking f',
    'idle: fake step, 0 left',
    'idle: <none>',
    'range: set_forking, btracker live, hafbe live; forking t',
    'range: btracker live, hafbe live; forking t'];
  __i INT := 0;
  __event TEXT;
BEGIN
  IF NOT hive.is_instance_ready() OR hive.get_current_stage_name('hafbe_app') <> (hive.live_stage()).name THEN
    RAISE EXCEPTION 'not as after HAF went live: ready %, stage %', hive.is_instance_ready(), hive.get_current_stage_name('hafbe_app');
  END IF;

  FOREACH __event IN ARRAY ARRAY['range', 'idle', 'range', 'idle', 'idle', 'range', 'range'] LOOP
    PERFORM set_config('live_switch_test.calls', '', TRUE);
    IF __event = 'range' THEN
      __i := __i + 1;
      PERFORM hafbe_app.log_and_process_blocks('hafbe_app', 'hafbe_bal', (__block + __i, __block + __i)::hive.blocks_range);
      __log := __log || format('range: %s; forking %s', current_setting('live_switch_test.calls'),
        CASE WHEN hive.app_is_forking('hafbe_app') THEN 't' ELSE 'f' END);
    ELSE
      __log := __log || format('idle: %s', COALESCE(hafbe_app.prepare_live_switch_idle('hafbe_app', 'hafbe_bal'), '<none>'));
    END IF;
    RAISE NOTICE '%', __log[cardinality(__log)];
  END LOOP;

  IF __log IS DISTINCT FROM __expected THEN
    RAISE EXCEPTION 'with HAF ready and two steps left the ranges and steps went %, not %', __log, __expected;
  END IF;
  RAISE NOTICE 'HAF ready, two steps left: the ranges stayed non-forking between the steps, the first after the last step switched to forking';
END
$$;

ROLLBACK;
