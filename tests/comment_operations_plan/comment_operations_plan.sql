-- hafbe_backend.get_comment_operations and get_comment_operations_count read hafd.operations
-- through hive_operations_comment_search_permlink_author, also in a generic plan.
--
-- Each function's query is taken from its installed body, its plpgsql variables made
-- parameters, and EXPLAINed (no ANALYZE) with plan_cache_mode = force_generic_plan, the plan
-- plpgsql switches to after its fifth call. The CI data is too small to make the planner prefer
-- a backward pk_hive_operations scan for the page query; what it catches is a query whose
-- partial-index predicate the planner cannot prove without the parameter values.
-- Needs the hive_operations_comment_search_* indexes. Everything is rolled back.

\set ON_ERROR_STOP on

BEGIN;

SELECT set_config('plan_cache_mode', 'force_generic_plan', true);

CREATE FUNCTION pg_temp.function_query(_function REGPROCEDURE, _pattern TEXT)
RETURNS TEXT LANGUAGE plpgsql STABLE
AS $f$
DECLARE
  __query TEXT := substring((SELECT p.prosrc FROM pg_proc p WHERE p.oid = _function) FROM _pattern);
BEGIN
  IF __query IS NULL THEN
    RAISE EXCEPTION '% has no query matching %', _function, _pattern;
  END IF;
  RETURN __query;
END
$f$;

CREATE FUNCTION pg_temp.parameterize(_query TEXT, _variables TEXT[])
RETURNS TEXT LANGUAGE plpgsql IMMUTABLE
AS $f$
BEGIN
  FOR __i IN 1 .. cardinality(_variables) LOOP
    _query := regexp_replace(_query, '\m' || _variables[__i] || '\M', '$' || __i, 'g');
  END LOOP;
  RETURN _query;
END
$f$;

CREATE FUNCTION pg_temp.expect_comment_search_index(_what TEXT, _explain TEXT)
RETURNS VOID LANGUAGE plpgsql
AS $f$
DECLARE
  __plan TEXT := '';
  __line TEXT;
BEGIN
  FOR __line IN EXECUTE _explain LOOP
    __plan := __plan || __line || E'\n';
  END LOOP;
  IF __plan !~ '\mhive_operations_comment_search_permlink_author\M' THEN
    RAISE EXCEPTION E'% does not use hive_operations_comment_search_permlink_author in its generic plan:\n%', _what, __plan;
  END IF;
  RAISE NOTICE 'PASS: % uses hive_operations_comment_search_permlink_author in its generic plan', _what;
END
$f$;

DO $$
BEGIN
  IF NOT hafbe_app.isCommentSearchIndexesCreated() THEN
    RAISE EXCEPTION 'hive_operations_comment_search_permlink_author is not built';
  END IF;

  EXECUTE format(
    'PREPARE comment_operations_page(TEXT, TEXT, INT[], INT, hafbe_backend.sort_direction, INT, INT) AS %s',
    pg_temp.parameterize(
      pg_temp.function_query(
        'hafbe_backend.get_comment_operations(TEXT, TEXT, INT[], INT, INT, hafbe_backend.sort_direction, INT)',
        'RETURN QUERY\s+(.*);\s*END\s*$'),
      ARRAY['_author', '_permlink', '_operation_types', '_page_size', '_order_is', '_body_limit', '__offset']));

  EXECUTE format(
    'PREPARE comment_operations_count(TEXT, TEXT, INT[]) AS %s',
    pg_temp.parameterize(
      pg_temp.function_query(
        'hafbe_backend.get_comment_operations_count(TEXT, TEXT, INT[])',
        'RETURN \((.*)\);\s*END\s*$'),
      ARRAY['_author', '_permlink', '_operation_types']));
END
$$;

SELECT
    pg_temp.expect_comment_search_index(
        format('get_comment_operations (%s)', d.direction),
        format(
            $q$EXPLAIN EXECUTE comment_operations_page('gtg', 'hope-you-never-need-it-but-if-you-do-you-know-how', '{0,1,72}', 2, %L, 200000, 0)$q$,
            d.direction
        )
    )
FROM unnest(ARRAY['desc', 'asc']) AS d (direction);

SELECT
    pg_temp.expect_comment_search_index(
        'get_comment_operations_count',
        $q$EXPLAIN EXECUTE comment_operations_count('gtg', 'hope-you-never-need-it-but-if-you-do-you-know-how', '{0,1,72}')$q$
    );

ROLLBACK;
