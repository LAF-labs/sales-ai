// 모델이 쓴 분석 SQL에 허용하는 것. 목록에 없으면 거부한다(허용목록 방식).
// 분석 뷰(analytics 스키마)를 읽고 집계하는 데 필요한 것만 둔다. 늘릴 때는 docs/adr/0007의 관문 절을 함께 고친다.

// 파서 결과에서 형 이름이 붙은 노드(예: {"FuncCall": {...}}) 가운데 허용하는 것.
export const NODE_TYPES: ReadonlySet<string> = new Set([
  'SelectStmt', 'ResTarget', 'ColumnRef', 'A_Star', 'A_Const', 'A_Expr', 'BoolExpr', 'NullTest', 'BooleanTest',
  'FuncCall', 'TypeCast', 'CaseExpr', 'CaseWhen', 'CoalesceExpr', 'MinMaxExpr', 'RowExpr', 'A_ArrayExpr',
  'SubLink', 'RangeVar', 'RangeSubselect', 'RangeFunction', 'JoinExpr', 'SortBy', 'WindowDef', 'GroupingSet',
  'CommonTableExpr', 'GroupingFunc', 'SQLValueFunction', 'List', 'String', 'Integer', 'Float', 'Boolean',
]);

// 함수: 집계, 창, 수학, 날짜, 글자. pg_catalog로 한정해 써도 된다.
export const FUNCTIONS: ReadonlySet<string> = new Set([
  // 집계
  'count', 'sum', 'avg', 'min', 'max', 'stddev', 'stddev_samp', 'stddev_pop', 'variance', 'var_samp', 'var_pop',
  'percentile_cont', 'percentile_disc', 'mode', 'bool_and', 'bool_or', 'every', 'string_agg', 'array_agg',
  'corr', 'covar_samp', 'covar_pop', 'regr_slope', 'regr_intercept', 'regr_r2',
  // 창
  'row_number', 'rank', 'dense_rank', 'percent_rank', 'cume_dist', 'ntile', 'lag', 'lead',
  'first_value', 'last_value', 'nth_value',
  // 수학
  'abs', 'round', 'trunc', 'ceil', 'ceiling', 'floor', 'power', 'sqrt', 'ln', 'log', 'exp', 'sign', 'mod', 'div',
  'width_bucket',
  // 날짜
  'now', 'date_trunc', 'date_part', 'extract', 'to_char', 'age', 'make_date', 'make_interval', 'make_timestamptz',
  'justify_days', 'justify_hours', 'justify_interval', 'date_bin', 'to_date', 'to_timestamp', 'timezone', 'isfinite',
  // 글자
  'lower', 'upper', 'length', 'char_length', 'substring', 'substr', 'position', 'left', 'right', 'btrim', 'ltrim',
  'rtrim', 'concat', 'concat_ws', 'replace', 'split_part', 'strpos', 'starts_with', 'initcap',
]);

// FROM 자리에 쓸 수 있는 함수(행을 만드는 함수).
export const FROM_FUNCTIONS: ReadonlySet<string> = new Set(['generate_series', 'unnest']);

// 형 변환. regclass, oid 같은 카탈로그 형은 넣지 않는다.
export const TYPES: ReadonlySet<string> = new Set([
  'bool', 'boolean', 'int2', 'int4', 'int8', 'smallint', 'integer', 'int', 'bigint', 'numeric', 'decimal',
  'float4', 'float8', 'real', 'text', 'varchar', 'bpchar', 'char', 'date', 'time', 'timestamp', 'timestamptz',
  'interval',
]);

export const OPERATORS: ReadonlySet<string> = new Set([
  '=', '<>', '!=', '<', '>', '<=', '>=', '+', '-', '*', '/', '%', '^', '||',
  '~~', '!~~', '~~*', '!~~*',
  'BETWEEN', 'NOT BETWEEN', 'BETWEEN SYMMETRIC', 'NOT BETWEEN SYMMETRIC',
]);

export const EXPR_KINDS: ReadonlySet<string> = new Set([
  'AEXPR_OP', 'AEXPR_OP_ANY', 'AEXPR_OP_ALL', 'AEXPR_DISTINCT', 'AEXPR_NOT_DISTINCT', 'AEXPR_NULLIF', 'AEXPR_IN',
  'AEXPR_LIKE', 'AEXPR_ILIKE', 'AEXPR_BETWEEN', 'AEXPR_NOT_BETWEEN', 'AEXPR_BETWEEN_SYM', 'AEXPR_NOT_BETWEEN_SYM',
]);

export const SUBLINK_TYPES: ReadonlySet<string> = new Set(['EXISTS_SUBLINK', 'ANY_SUBLINK', 'ALL_SUBLINK', 'EXPR_SUBLINK']);

// current_user 같은 세션 정보는 뺀다.
export const SQL_VALUE_FUNCTIONS: ReadonlySet<string> = new Set([
  'SVFOP_CURRENT_DATE', 'SVFOP_CURRENT_TIME', 'SVFOP_CURRENT_TIME_N', 'SVFOP_CURRENT_TIMESTAMP',
  'SVFOP_CURRENT_TIMESTAMP_N', 'SVFOP_LOCALTIME', 'SVFOP_LOCALTIME_N', 'SVFOP_LOCALTIMESTAMP', 'SVFOP_LOCALTIMESTAMP_N',
]);

export const ANALYTICS_SCHEMA = 'analytics';
