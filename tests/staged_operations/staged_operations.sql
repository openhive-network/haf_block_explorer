-- hafbe_app.count_ops_in_range over HAF's operation stage (hive/haf#561) and over operations_view.
--
-- On the latest 1000 blocks hafbe_app processed, count_ops_in_range gives the counts of
-- operations_view:
--   1. through whatever stage the installed HAF has (none before haf#561: operations_view);
--   2. against a test double of hive.app_attach_staged_operations (when the installed HAF lacks
--      it) holding every operation of the range and of the blocks around it: a multi-block range
--      it covers is counted from the stage (an operation taken out of the stage changes the
--      count), while a single block, a range the stage does not cover and a stage lacking an
--      operation type are counted from operations_view, without reading the stage.
-- Needs a role that may create functions in schema hive (haf_admin). Everything is rolled back.

\set ON_ERROR_STOP on

BEGIN;

CREATE TEMP TABLE t_range AS
SELECT
    c.current_block_num AS to_block,
    c.current_block_num - 999 AS from_block
FROM hafd.contexts AS c
WHERE c.name = 'hafbe_app';

CREATE FUNCTION pg_temp.expected_counts(_from INT, _to INT)
RETURNS TEXT[] LANGUAGE sql STABLE
AS $f$
  SELECT array_agg(format('%s:%s:%s', s.block_num, s.op_type_id, s.op_count) ORDER BY s.block_num, s.op_type_id)
  FROM (
    SELECT ov.block_num, ov.op_type_id, count(*) AS op_count
    FROM hafbe_app.operations_view ov
    WHERE ov.block_num BETWEEN _from AND _to
    GROUP BY ov.block_num, ov.op_type_id
  ) s
$f$;

CREATE FUNCTION pg_temp.actual_counts(_from INT, _to INT)
RETURNS TEXT[] LANGUAGE sql VOLATILE
AS $f$
  SELECT array_agg(format('%s:%s:%s', s.block_num, s.op_type_id, s.op_count) ORDER BY s.block_num, s.op_type_id)
  FROM hafbe_app.count_ops_in_range(_from, _to) s
$f$;

CREATE FUNCTION pg_temp.expect_counts(_from INT, _to INT, _what TEXT)
RETURNS VOID LANGUAGE plpgsql
AS $f$
DECLARE
  __expected TEXT[] := pg_temp.expected_counts(_from, _to);
  __actual TEXT[] := pg_temp.actual_counts(_from, _to);
BEGIN
  IF __expected IS NULL OR __actual IS DISTINCT FROM __expected THEN
    RAISE EXCEPTION '%: count_ops_in_range(%, %) gives % (block, type) rows, operations_view has %',
      _what, _from, _to, coalesce(cardinality(__actual), 0), coalesce(cardinality(__expected), 0);
  END IF;
END
$f$;

DO $$
DECLARE
  __from CONSTANT INT := (SELECT from_block FROM t_range);
  __to   CONSTANT INT := (SELECT to_block FROM t_range);
BEGIN
  IF __from IS NULL OR __from < 1 THEN
    RAISE EXCEPTION 'hafbe_app has not processed 1000 blocks: the test would prove nothing';
  END IF;
  PERFORM pg_temp.expect_counts(__from, __to, 'with the installed HAF');
  RAISE NOTICE 'PASS: count_ops_in_range gives the counts of operations_view with the installed HAF';
END
$$;

-- The double: a chunk holding every operation of the range and of the block on each side of
-- it, covering the blocks in test_stage_cover with the types in test_stage_types; every attach
-- is recorded in test_stage_calls.
DO $$
DECLARE
  __from CONSTANT INT := (SELECT from_block FROM t_range);
  __to   CONSTANT INT := (SELECT to_block FROM t_range);
BEGIN
  IF EXISTS (SELECT FROM pg_proc WHERE pronamespace = 'hive'::REGNAMESPACE AND proname = 'app_attach_staged_operations') THEN
    RAISE NOTICE 'SKIP: the installed HAF has hive.app_attach_staged_operations; only the case above ran';
    RETURN;
  END IF;

  CREATE TEMP TABLE test_stage_chunk AS
  SELECT ov.id, ov.block_num, ov.trx_in_block, ov.op_pos, ov.op_type_id, ov.body_value
  FROM hafbe_app.operations_view ov
  WHERE ov.block_num BETWEEN __from - 1 AND __to + 1;
  CREATE TEMP TABLE test_stage_cover AS SELECT __from - 1 AS first_block, __to + 1 AS last_block;
  CREATE TEMP TABLE test_stage_types AS SELECT array_agg(ot.id ORDER BY ot.id)::SMALLINT[] AS types FROM hafd.operation_types ot;
  CREATE TEMP TABLE test_stage_calls (context TEXT, first_block INT, last_block INT);

  CREATE FUNCTION hive.operation_stage_op_types()
  RETURNS SMALLINT[] LANGUAGE sql STABLE
  AS $double$ SELECT t.types FROM pg_temp.test_stage_types t $double$;

  CREATE FUNCTION hive.app_attach_staged_operations(_context TEXT, _first_block INT, _last_block INT)
  RETURNS REGCLASS LANGUAGE plpgsql
  AS $double$
  BEGIN
    INSERT INTO pg_temp.test_stage_calls VALUES (_context, _first_block, _last_block);
    IF NOT EXISTS (SELECT FROM pg_temp.test_stage_cover c WHERE _first_block >= c.first_block AND _last_block <= c.last_block) THEN
      RETURN NULL;
    END IF;
    RETURN 'pg_temp.test_stage_chunk'::REGCLASS;
  END
  $double$;
END
$$;

DO $$
DECLARE
  __from CONSTANT INT := (SELECT from_block FROM t_range);
  __to   CONSTANT INT := (SELECT to_block FROM t_range);
  __calls TEXT[];
  __taken TEXT;
BEGIN
  IF to_regclass('pg_temp.test_stage_chunk') IS NULL THEN
    RETURN;
  END IF;

  -- A covered range: counted from the stage, its blocks around the range left out.
  PERFORM pg_temp.expect_counts(__from, __to, 'over a stage covering the range');
  SELECT array_agg(format('%s:%s..%s', context, first_block, last_block)) INTO __calls FROM pg_temp.test_stage_calls;
  IF __calls IS DISTINCT FROM ARRAY[format('hafbe_app:%s..%s', __from, __to)] THEN
    RAISE EXCEPTION 'count_ops_in_range(%, %) attached the stage as %', __from, __to, __calls;
  END IF;
  DELETE FROM pg_temp.test_stage_chunk WHERE id = (SELECT max(id) FROM pg_temp.test_stage_chunk WHERE block_num BETWEEN __from AND __to)
  RETURNING format('%s:%s', block_num, op_type_id) INTO __taken;
  IF pg_temp.actual_counts(__from, __to) = pg_temp.expected_counts(__from, __to) THEN
    RAISE EXCEPTION 'count_ops_in_range(%, %) did not read the stage: taking out an operation (%) did not change its counts', __from, __to, __taken;
  END IF;
  RAISE NOTICE 'PASS: a range the stage covers is counted from it, with the counts of operations_view';

  -- Everything below must not read the (now incomplete) stage.
  TRUNCATE pg_temp.test_stage_calls;
  PERFORM pg_temp.expect_counts(__to, __to, 'a single block');
  IF EXISTS (SELECT FROM pg_temp.test_stage_calls) THEN
    RAISE EXCEPTION 'count_ops_in_range(%, %) attached the stage for a single block', __to, __to;
  END IF;

  UPDATE pg_temp.test_stage_cover SET last_block = __to - 1;
  PERFORM pg_temp.expect_counts(__from, __to, 'a range the stage does not cover');
  UPDATE pg_temp.test_stage_cover SET last_block = __to + 1;

  TRUNCATE pg_temp.test_stage_calls;
  UPDATE pg_temp.test_stage_types SET types = types[2:];
  PERFORM pg_temp.expect_counts(__from, __to, 'a stage lacking an operation type');
  IF EXISTS (SELECT FROM pg_temp.test_stage_calls) THEN
    RAISE EXCEPTION 'count_ops_in_range(%, %) attached a stage lacking an operation type', __from, __to;
  END IF;
  RAISE NOTICE 'PASS: a single block, an uncovered range and a stage lacking a type are counted from operations_view';
END
$$;

ROLLBACK;
