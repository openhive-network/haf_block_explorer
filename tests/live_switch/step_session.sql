-- The step session of run_test.sh's overlap check, as scripts/process_blocks.sh's live_switch_prep
-- (application_name live_switch_test_step): prepare_live_switch_idle() with hafbe caught up with
-- HAF's last irreversible block, made the estimated head, and its step replaced by one that sleeps
-- for :step_seconds and returns 'sleeping step':
--   1. HAF ready and no step left that keeps the contexts non-forking (live_switch_steps_left()
--      replaced with FALSE): no step (the first LIVE block comes next and does the rest);
--   2. HAF in its index phase: the step, which run_test.sh's range session overlaps.
-- Runs as a role that may update hafd tables (haf_admin). Skipped on a forking context. Everything
-- is rolled back.

\set ON_ERROR_STOP on

SELECT
    hive.app_is_forking('hafbe_app') AS forking,
    has_table_privilege('hafd.hive_state', 'UPDATE') AND has_table_privilege('hafd.blocks', 'UPDATE')
    AND has_table_privilege('hafd.indexes_constraints', 'UPDATE') AS may_fake
\gset
\if :forking
\echo SKIPPED the step overlap check: hafbe_app is forking
\quit
\endif
\if :may_fake
\else
\echo SKIPPED the step overlap check: the role may not update the hafd tables that fake the index phase of HAF
\quit
\endif

BEGIN;

SELECT set_config('live_switch_test.step_seconds', :'step_seconds', TRUE);

-- HAF's last irreversible block is hafbe's, made the estimated chain head
UPDATE hafd.hive_state SET consistent_block = hive.app_get_current_block_num('hafbe_app');
UPDATE hafd.blocks SET created_at = now()
WHERE num = hive.app_get_current_block_num('hafbe_app');

SET ROLE hafbe_owner;
CREATE OR REPLACE FUNCTION hafbe_app.prepare_live_switch_step(_last_block INT, _context_btracker hive.context_name, _rowid_budget INTERVAL)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  PERFORM pg_sleep(current_setting('live_switch_test.step_seconds')::FLOAT);
  RETURN 'sleeping step';
END
$$;
CREATE OR REPLACE FUNCTION hafbe_app.live_switch_steps_left(_context_btracker hive.context_name)
RETURNS BOOLEAN
LANGUAGE sql STABLE
AS
$$
  SELECT FALSE
$$;
RESET ROLE;

-- HAF ready
UPDATE hafd.indexes_constraints SET status = 'created'
WHERE contexts @> ARRAY[0] AND status <> 'created';
DO $$
DECLARE
  __step TEXT;
BEGIN
  IF NOT hive.is_instance_ready() THEN
    RAISE EXCEPTION 'HAF is not ready with every core index created';
  END IF;
  __step := hafbe_app.prepare_live_switch_idle('hafbe_app', 'hafbe_bal');
  IF __step IS NOT NULL THEN
    RAISE EXCEPTION 'prepare_live_switch_idle() did % with HAF ready and no step left', __step;
  END IF;
  RAISE NOTICE 'HAF ready, no step left: no step';
END
$$;

-- HAF's index phase: no core index restored but those of hafd.blocks
UPDATE hafd.indexes_constraints SET status = 'missing'
WHERE contexts @> ARRAY[0] AND table_name <> 'hafd.blocks';
DO $$
DECLARE
  __start_ts CONSTANT TIMESTAMPTZ := clock_timestamp();
  __step TEXT;
BEGIN
  IF hive.is_instance_ready() THEN
    RAISE EXCEPTION 'HAF is ready with its core indexes missing';
  END IF;
  __step := hafbe_app.prepare_live_switch_idle('hafbe_app', 'hafbe_bal');
  IF __step IS DISTINCT FROM 'sleeping step' THEN
    RAISE EXCEPTION 'prepare_live_switch_idle() did % in HAF''s index phase, not the step', __step;
  END IF;
  RAISE NOTICE 'index phase: % in % s', __step, ROUND(EXTRACT(epoch FROM clock_timestamp() - __start_ts), 3);
END
$$;

ROLLBACK;
