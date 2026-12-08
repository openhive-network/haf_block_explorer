-- The range session of run_test.sh's overlap check, started while step_session.sql's step sleeps
-- (:step_seconds in all): a block range as the block processor starts it. hive.app_next_iteration()
-- takes HAF's contexts gate and the group's hafd.contexts rows, which the step must not hold (each
-- within a 2 s lock_timeout); then the range (wait_for_live_switch_step()) waits for the step to
-- commit, and no longer than the rest of it. Everything is rolled back.

\set ON_ERROR_STOP on

BEGIN;

SELECT set_config('live_switch_test.step_seconds', :'step_seconds', TRUE);
SET LOCAL lock_timeout = '2s';

DO $$
DECLARE
  __start_ts CONSTANT TIMESTAMPTZ := clock_timestamp();
  __contexts_ts TIMESTAMPTZ;
  __waited INTERVAL;
BEGIN
  IF to_regprocedure('hive.app_enter_contexts_gate()') IS NOT NULL THEN
    PERFORM hive.app_enter_contexts_gate();
  END IF;
  PERFORM 1 FROM hafd.contexts c WHERE c.name::TEXT IN ('hafbe_app', 'hafbe_bal') FOR NO KEY UPDATE;
  __contexts_ts := clock_timestamp();
  PERFORM set_config('lock_timeout', '0', TRUE);

  PERFORM hafbe_app.wait_for_live_switch_step();
  __waited := clock_timestamp() - __contexts_ts;
  IF EXISTS (SELECT 1 FROM pg_stat_activity a
             WHERE a.application_name = 'live_switch_test_step' AND a.datname = current_database()
               AND a.wait_event = 'PgSleep') THEN
    RAISE EXCEPTION 'the range started while the step still ran';
  END IF;
  IF __waited > make_interval(secs => current_setting('live_switch_test.step_seconds')::FLOAT) THEN
    RAISE EXCEPTION 'the range waited % for a step of % s', __waited, current_setting('live_switch_test.step_seconds');
  END IF;
  RAISE NOTICE 'the iteration took the contexts in % s, its range waited % s for the step',
    ROUND(EXTRACT(epoch FROM __contexts_ts - __start_ts), 3), ROUND(EXTRACT(epoch FROM __waited), 3);
END
$$;

ROLLBACK;
