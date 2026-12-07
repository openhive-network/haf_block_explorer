SET ROLE hafbe_owner;

/*
 * process_block_operations: Aggregates operation counts per block/type and rolls them
 * up to per-day and per-month per-op-type stats in the same scan.
 *
 * Three sinks, fed by a single MATERIALIZED CTE:
 *   1. hafbe_app.block_operations              -- one row per (block_num, op_type_id)
 *   2. hafbe_app.operation_type_stats_by_day   -- one row per (day,   op_type_id)
 *   3. hafbe_app.operation_type_stats_by_month -- one row per (month, op_type_id)
 *
 * Combining all three here avoids re-reading freshly-inserted block_operations rows
 * in a follow-up processor (which would seq-scan during MASSIVE sync, before the
 * block_operations indexes exist) and keeps a single pass over the source ops.
 *
 * Daily/monthly stats use additive upsert so counts accumulate across MASSIVE batches.
 */

/*
 * haf_staged_operations: the relation over HAF's shared operation stage (hive/haf#561,
 * hive.app_attach_staged_operations) holding the operations of _from.._to, to be read
 * in the calling transaction only. NULL on a HAF without the stage, when the stage
 * leaves out any operation type (every type is counted), and when it does not cover
 * the range; the caller then scans operations_view.
 *
 * Also NULL, with a NOTICE, when the attach fails with "cache lookup failed for
 * relation": the attach replaces the session's previous staged_operations_hafbe_app
 * view, and HAF releasing the chunk under it (DROP TABLE ... CASCADE in another
 * session) can drop that view after the attach resolved it by name. count_ops_in_range
 * drops the view after each batch, so the attach normally finds none to replace.
 */
CREATE OR REPLACE FUNCTION hafbe_app.haf_staged_operations(_from INT, _to INT)
RETURNS REGCLASS
LANGUAGE plpgsql VOLATILE
AS $$
DECLARE
  __covers_types BOOLEAN;
  __stage REGCLASS;
BEGIN
  IF NOT EXISTS (
    SELECT FROM pg_proc p
    WHERE p.pronamespace = 'hive'::REGNAMESPACE AND p.proname = 'app_attach_staged_operations'
  ) THEN
    RETURN NULL;
  END IF;

  -- Dynamic SQL: these HAF functions may not exist when this function is created.
  EXECUTE 'SELECT (SELECT array_agg(ot.id) FROM hafd.operation_types ot) <@ hive.operation_stage_op_types()'
  INTO __covers_types;
  IF __covers_types IS NOT TRUE THEN
    RETURN NULL;
  END IF;

  BEGIN
    EXECUTE 'SELECT hive.app_attach_staged_operations($1, $2, $3)'
    INTO __stage USING 'hafbe_app', _from, _to;
  EXCEPTION
    WHEN internal_error THEN
      IF SQLERRM NOT LIKE 'cache lookup failed for relation %' THEN
        RAISE;
      END IF;
      RAISE NOTICE 'hafbe: a relation of HAF''s operation stage vanished during the attach (%), blocks %..% are counted from operations_view', SQLERRM, _from, _to;
      RETURN NULL;
  END;
  RETURN __stage;
END $$;

/*
 * count_ops_in_range: (block_num, op_type_id, op_count) for a block range.
 *
 * A multi-block batch (massive sync) that HAF's operation stage covers is counted from
 * the stage, which spares a second scan of the range's operations; any other range is
 * counted from operations_view. Both give the same rows.
 *
 * Drops the view the attach leaves in the session (pg_temp.staged_operations_hafbe_app)
 * once the stage is read: left in place, HAF releasing its chunk would drop it under the
 * next batch's attach. The attach's locks on the chunks stay held until the transaction ends.
 */
CREATE OR REPLACE FUNCTION hafbe_app.count_ops_in_range(_from INT, _to INT)
RETURNS TABLE(block_num INT, op_type_id SMALLINT, op_count BIGINT)
LANGUAGE plpgsql VOLATILE
ROWS 60000
SET jit = OFF
SET enable_bitmapscan = OFF
AS $$
DECLARE
  __stage REGCLASS;
BEGIN
  IF _from < _to THEN
    __stage := hafbe_app.haf_staged_operations(_from, _to);
  END IF;

  IF __stage IS NOT NULL THEN
    -- The stage's chunks may hold blocks outside the range.
    RETURN QUERY EXECUTE format(
      'SELECT so.block_num::INT, so.op_type_id::SMALLINT, COUNT(*) AS op_count
       FROM %s so
       WHERE so.block_num BETWEEN $1 AND $2
       GROUP BY so.block_num, so.op_type_id', __stage)
    USING _from, _to;
  ELSE
    RETURN QUERY
    SELECT ov.block_num, ov.op_type_id, COUNT(*) AS op_count
    FROM hafbe_app.operations_view ov
    WHERE ov.block_num BETWEEN _from AND _to
      AND ov.id >= hafd.operation_id(_from, 0)
      AND ov.id <  hafd.operation_id(_to + 1, 0)
    GROUP BY ov.block_num, ov.op_type_id;
  END IF;

  -- Checked first so the operations_view path logs no "does not exist" NOTICE.
  IF to_regclass('pg_temp.staged_operations_hafbe_app') IS NOT NULL THEN
    DROP VIEW IF EXISTS pg_temp.staged_operations_hafbe_app;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION hafbe_app.process_block_operations(_from INT, _to INT)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
SET from_collapse_limit = 16
SET join_collapse_limit = 16
SET jit = OFF
SET enable_bitmapscan = OFF
AS $$
DECLARE
  __block_op_rows INT;
  __day_rows      INT;
  __month_rows    INT;
BEGIN
  /*
   * ===================================================================================
   * CTE: per_block
   * ===================================================================================
   * WHY MATERIALIZED: feeds all three downstream sinks; we want one scan, not three.
   *
   * count_ops_in_range delivers one pre-aggregated row per (block_num, op_type_id),
   * so blocks_view is joined against the ~60k aggregated rows rather than every
   * operation row.
   */
  WITH per_block AS MATERIALIZED (
    SELECT
      s.block_num,
      s.op_type_id,
      s.op_count,
      date_trunc('day',   bv.created_at)    AS by_day,
      date_trunc('month', bv.created_at)    AS by_month
    FROM hafbe_app.count_ops_in_range(_from, _to) s
    -- The explicit range on bv.num is redundant with the join condition but
    -- necessary: the planner has no range statistics for the function scan's
    -- block_num output, and blocks_view is a reversible-union view - without the
    -- direct qual, blocks_view is hash-joined in full (~22s/block at 109M blocks;
    -- with it, an index range scan, <1ms).
    JOIN hafbe_app.blocks_view bv ON bv.num = s.block_num
                                 AND bv.num BETWEEN _from AND _to
  ),

  /*
   * SINK 1: block_operations -- one row per (block, op_type). Append-only.
   */
  ins_block_ops AS (
    INSERT INTO hafbe_app.block_operations (block_num, op_type_id, op_count)
    SELECT block_num, op_type_id, op_count
    FROM per_block
    ORDER BY block_num, op_type_id
    RETURNING 1
  ),

  /*
   * Daily roll-up of per_block. SUM across blocks within the same day.
   */
  agg_day AS (
    SELECT
      by_day                AS updated_at,
      op_type_id,
      SUM(op_count)::BIGINT AS op_count,
      MAX(block_num)::INT   AS last_block_num
    FROM per_block
    GROUP BY by_day, op_type_id
  ),

  /*
   * SINK 2: operation_type_stats_by_day -- additive upsert across batches.
   */
  ups_day AS (
    INSERT INTO hafbe_app.operation_type_stats_by_day AS a
      (updated_at, op_type_id, op_count, last_block_num)
    SELECT updated_at, op_type_id, op_count, last_block_num FROM agg_day
    ON CONFLICT ON CONSTRAINT pk_operation_type_stats_by_day DO UPDATE SET
      op_count       = a.op_count + EXCLUDED.op_count,
      last_block_num = GREATEST(a.last_block_num, EXCLUDED.last_block_num)
    RETURNING 1
  ),

  /*
   * Monthly roll-up of per_block.
   */
  agg_month AS (
    SELECT
      by_month              AS updated_at,
      op_type_id,
      SUM(op_count)::BIGINT AS op_count,
      MAX(block_num)::INT   AS last_block_num
    FROM per_block
    GROUP BY by_month, op_type_id
  ),

  /*
   * SINK 3: operation_type_stats_by_month -- additive upsert across batches.
   */
  ups_month AS (
    INSERT INTO hafbe_app.operation_type_stats_by_month AS a
      (updated_at, op_type_id, op_count, last_block_num)
    SELECT updated_at, op_type_id, op_count, last_block_num FROM agg_month
    ON CONFLICT ON CONSTRAINT pk_operation_type_stats_by_month DO UPDATE SET
      op_count       = a.op_count + EXCLUDED.op_count,
      last_block_num = GREATEST(a.last_block_num, EXCLUDED.last_block_num)
    RETURNING 1
  )

  SELECT
    (SELECT count(*) FROM ins_block_ops),
    (SELECT count(*) FROM ups_day),
    (SELECT count(*) FROM ups_month)
  INTO __block_op_rows, __day_rows, __month_rows;
END $$;

RESET ROLE;
