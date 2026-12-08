// 모델이 쓴 분석 SQL의 관문. PostgreSQL의 실제 파서(libpg_query)로 읽고 허용목록으로 검사한 뒤,
// 행 상한을 거는 바깥 질의로 감싸고 다시 읽어 구조가 그대로인지 확인한다. 역파서를 쓰지 않는다.
// 고객사 경계는 DB가 지킨다(서명된 컨텍스트와 RLS). 관문은 그 안에서의 오용(시스템 카탈로그, 부작용, 과부하)을 막는다.
// 근거: docs/adr/0007-signed-context-and-query-gate.md

import { parse } from 'libpg-query';
import {
  ANALYTICS_SCHEMA,
  EXPR_KINDS,
  FROM_FUNCTIONS,
  FUNCTIONS,
  NODE_TYPES,
  OPERATORS,
  SQL_VALUE_FUNCTIONS,
  SUBLINK_TYPES,
  TYPES,
} from './allowlist.ts';

export type RejectCode =
  | 'too_long'
  | 'syntax_error'
  | 'not_single_select'
  | 'node_not_allowed'
  | 'select_into'
  | 'locking_clause'
  | 'recursive_cte'
  | 'relation_not_allowed'
  | 'function_not_allowed'
  | 'type_not_allowed'
  | 'operator_not_allowed'
  | 'parameter_not_allowed'
  | 'wrap_changed_structure';

export interface Rejection {
  readonly code: RejectCode;
  readonly detail: string;
}

export type GateResult =
  | { readonly ok: true; readonly sql: string; readonly wrapped: string }
  | { readonly ok: false; readonly reasons: readonly Rejection[] };

export interface GateOptions {
  // 읽을 수 있는 분석 뷰 이름. 주지 않으면 analytics 스키마의 이름이면 받는다(권한은 DB가 다시 막는다).
  readonly relations?: ReadonlySet<string>;
  readonly maxLength?: number;
}

type Json = null | boolean | number | string | Json[] | { [k: string]: Json };
type Obj = { [k: string]: Json };

const isObj = (v: Json | undefined): v is Obj => typeof v === 'object' && v !== null && !Array.isArray(v);

// 노드 래퍼({"FuncCall": {...}})를 풀어 형 이름과 내용을 돌려준다. 래퍼가 아니면 null.
function unwrap(v: Json | undefined): [string, Obj] | null {
  if (!isObj(v)) return null;
  const keys = Object.keys(v);
  if (keys.length !== 1) return null;
  const k = keys[0]!;
  const inner = v[k];
  if (!/^[A-Z]/.test(k) || !isObj(inner)) return null;
  return [k, inner];
}

function names(list: Json | undefined): string[] {
  if (!Array.isArray(list)) return [];
  return list.map((n) => {
    const u = unwrap(n);
    return u && u[0] === 'String' ? String(u[1]['sval'] ?? '') : '?';
  });
}

class Checker {
  readonly reasons: Rejection[] = [];
  readonly #relations: ReadonlySet<string> | undefined;

  constructor(relations: ReadonlySet<string> | undefined) {
    this.#relations = relations;
  }

  reject(code: RejectCode, detail: string): void {
    if (!this.reasons.some((r) => r.code === code && r.detail === detail)) this.reasons.push({ code, detail });
  }

  // scope: 보이는 CTE 이름(바깥 범위 포함)
  visit(v: Json | undefined, scope: ReadonlySet<string>): void {
    if (Array.isArray(v)) {
      for (const x of v) this.visit(x, scope);
      return;
    }
    if (!isObj(v)) return;
    const node = unwrap(v);
    if (node === null) {
      // 형 이름 없는 구조(alias, over, typeName 등)는 칸마다 내려간다.
      for (const x of Object.values(v)) this.visit(x, scope);
      return;
    }
    const [type, body] = node;
    if (!NODE_TYPES.has(type)) {
      this.reject(type === 'ParamRef' ? 'parameter_not_allowed' : 'node_not_allowed', type);
      return;
    }
    switch (type) {
      case 'SelectStmt':
        this.#select(body, scope);
        return;
      case 'RangeVar':
        this.#rangeVar(body, scope);
        return;
      case 'FuncCall':
        this.#func(body, FUNCTIONS);
        break;
      case 'RangeFunction':
        this.#rangeFunction(body, scope);
        return;
      case 'TypeCast':
        this.#typeName(body['typeName']);
        break;
      case 'A_Expr':
        if (!EXPR_KINDS.has(String(body['kind']))) this.reject('operator_not_allowed', String(body['kind']));
        this.#operator(body['name']);
        break;
      case 'SubLink':
        if (!SUBLINK_TYPES.has(String(body['subLinkType']))) this.reject('node_not_allowed', String(body['subLinkType']));
        if (body['operName'] !== undefined) this.#operator(body['operName']);
        break;
      case 'SQLValueFunction':
        if (!SQL_VALUE_FUNCTIONS.has(String(body['op']))) this.reject('function_not_allowed', String(body['op']));
        break;
      case 'SortBy':
        if (body['useOp'] !== undefined) this.reject('operator_not_allowed', 'ORDER BY ... USING');
        break;
      default:
        break;
    }
    for (const [k, x] of Object.entries(body)) {
      if (type === 'FuncCall' && k === 'funcname') continue;
      if (type === 'TypeCast' && k === 'typeName') continue;
      if ((type === 'A_Expr' || type === 'SubLink') && (k === 'name' || k === 'operName')) continue;
      this.visit(x, scope);
    }
  }

  #select(s: Obj, outer: ReadonlySet<string>): void {
    if (s['intoClause'] !== undefined) this.reject('select_into', 'SELECT INTO');
    if (s['lockingClause'] !== undefined) this.reject('locking_clause', 'FOR UPDATE/SHARE');
    let scope = outer;
    const w = s['withClause'];
    if (isObj(w)) {
      if (w['recursive'] === true) this.reject('recursive_cte', 'WITH RECURSIVE');
      // 재귀가 아닌 WITH에서 i번째 CTE는 앞의 CTE만 본다. 본문은 전부 본다.
      const visible = new Set(outer);
      for (const c of Array.isArray(w['ctes']) ? w['ctes'] : []) {
        const u = unwrap(c);
        if (!u || u[0] !== 'CommonTableExpr') {
          this.reject('node_not_allowed', u ? u[0] : 'cte');
          continue;
        }
        const cte = u[1];
        const q = unwrap(cte['ctequery']);
        if (!q || q[0] !== 'SelectStmt') {
          this.reject('not_single_select', `CTE ${String(cte['ctename'])}`);
        } else {
          this.#select(q[1], new Set(visible));
        }
        for (const [k, x] of Object.entries(cte)) {
          if (k !== 'ctequery' && k !== 'ctename') this.visit(x, visible);
        }
        visible.add(String(cte['ctename']));
      }
      scope = visible;
    }
    // UNION/INTERSECT/EXCEPT의 두 가지는 형 이름 없이 SelectStmt 내용이 바로 온다. 같은 규칙으로 따로 본다.
    for (const side of ['larg', 'rarg'] as const) {
      const branch = s[side];
      if (isObj(branch)) this.#select(branch, scope);
    }
    for (const [k, x] of Object.entries(s)) {
      if (k === 'withClause' || k === 'intoClause' || k === 'lockingClause' || k === 'larg' || k === 'rarg') continue;
      this.visit(x, scope);
    }
  }

  #rangeVar(r: Obj, scope: ReadonlySet<string>): void {
    const schema = r['schemaname'];
    const rel = String(r['relname']);
    if (r['catalogname'] !== undefined) {
      this.reject('relation_not_allowed', `${String(r['catalogname'])}.${String(schema)}.${rel}`);
    } else if (schema === undefined) {
      // 한정하지 않은 이름은 범위 안의 CTE여야 한다(검색 경로로 다른 테이블에 닿지 않게).
      if (!scope.has(rel)) this.reject('relation_not_allowed', rel);
    } else if (schema !== ANALYTICS_SCHEMA || (this.#relations !== undefined && !this.#relations.has(rel))) {
      this.reject('relation_not_allowed', `${String(schema)}.${rel}`);
    }
    if (isObj(r['alias'])) this.visit(r['alias'], scope);
  }

  #func(f: Obj, allowed: ReadonlySet<string>): void {
    const n = names(f['funcname']);
    const name = n[n.length - 1] ?? '?';
    const qualifiedOk = n.length === 1 || (n.length === 2 && n[0] === 'pg_catalog');
    if (!qualifiedOk || !allowed.has(name)) this.reject('function_not_allowed', n.join('.'));
    if (f['func_variadic'] === true) this.reject('function_not_allowed', `VARIADIC ${n.join('.')}`);
  }

  #rangeFunction(r: Obj, scope: ReadonlySet<string>): void {
    if (r['is_rowsfrom'] === true) this.reject('node_not_allowed', 'ROWS FROM');
    for (const item of Array.isArray(r['functions']) ? r['functions'] : []) {
      const list = unwrap(item);
      const items = list && list[0] === 'List' && Array.isArray(list[1]['items']) ? list[1]['items'] : [];
      for (const x of items) {
        const fn = unwrap(x);
        if (fn && fn[0] === 'FuncCall') {
          this.#func(fn[1], FROM_FUNCTIONS);
          for (const [k, y] of Object.entries(fn[1])) if (k !== 'funcname') this.visit(y, scope);
        } else if (!isEmpty(x)) {
          // 두 번째 자리는 열 정의 목록(AS (a int, ...))이다. 쓰지 않는다.
          this.reject('node_not_allowed', fn ? fn[0] : 'from function');
        }
      }
    }
    for (const [k, x] of Object.entries(r)) if (k !== 'functions') this.visit(x, scope);
  }

  #typeName(t: Json | undefined): void {
    if (!isObj(t)) return;
    const n = names(t['names']);
    const name = n[n.length - 1] ?? '?';
    const qualifiedOk = n.length === 1 || (n.length === 2 && n[0] === 'pg_catalog');
    if (!qualifiedOk || !TYPES.has(name) || t['arrayBounds'] !== undefined || t['setof'] === true) {
      this.reject('type_not_allowed', n.join('.') + (t['arrayBounds'] !== undefined ? '[]' : ''));
    }
    if (t['typmods'] !== undefined) this.visit(t['typmods'], new Set());
  }

  #operator(list: Json | undefined): void {
    const n = names(list);
    if (n.length !== 1 || !OPERATORS.has(n[0]!)) this.reject('operator_not_allowed', n.join('.'));
  }
}

// 위치 정보는 감싸면 달라지므로 비교에서 뺀다. 모르는 위치 필드가 생기면 비교가 어긋나 거부된다(안전한 쪽).
const LOCATION_KEYS = new Set(['location', 'stmt_location', 'stmt_len', 'rexpr_list_start', 'rexpr_list_end', 'list_start', 'list_end']);

function isEmpty(v: Json | undefined): boolean {
  return v === null || v === undefined || (isObj(v) && Object.keys(v).length === 0);
}

function stripLocations(v: Json): Json {
  if (Array.isArray(v)) return v.map(stripLocations);
  if (!isObj(v)) return v;
  const out: Obj = {};
  for (const [k, x] of Object.entries(v)) {
    if (LOCATION_KEYS.has(k)) continue;
    out[k] = stripLocations(x);
  }
  return out;
}

async function parseJson(sql: string): Promise<Obj | null> {
  try {
    return (await parse(sql)) as unknown as Obj;
  } catch {
    return null;
  }
}

export async function checkQuery(sql: string, opts: GateOptions = {}): Promise<GateResult> {
  const maxLength = opts.maxLength ?? 20_000;
  if (sql.length > maxLength) return { ok: false, reasons: [{ code: 'too_long', detail: `${sql.length}자` }] };
  if (sql.includes('\u0000')) return { ok: false, reasons: [{ code: 'syntax_error', detail: 'NUL 문자' }] };
  const tree = await parseJson(sql);
  if (tree === null) return { ok: false, reasons: [{ code: 'syntax_error', detail: '구문 오류' }] };
  const stmts = Array.isArray(tree['stmts']) ? tree['stmts'] : [];
  const first = stmts[0];
  const top = isObj(first) ? unwrap(first['stmt']) : null;
  if (stmts.length !== 1 || !top || top[0] !== 'SelectStmt' || !isObj(first)) {
    return { ok: false, reasons: [{ code: 'not_single_select', detail: `문장 ${stmts.length}개` }] };
  }

  const checker = new Checker(opts.relations);
  checker.visit(first['stmt'], new Set());
  if (checker.reasons.length > 0) return { ok: false, reasons: checker.reasons };

  // 파서가 알려 준 문장의 범위만 잘라 감싼다(끝의 세미콜론과 공백은 빠진다).
  const loc = typeof first['stmt_location'] === 'number' ? first['stmt_location'] : 0;
  const len = typeof first['stmt_len'] === 'number' && first['stmt_len'] > 0 ? first['stmt_len'] : sql.length - loc;
  const body = sql.slice(loc, loc + len);
  const wrapped = `select * from (\n${body}\n) as q limit $1`;

  // 다시 읽어 바깥 구조가 정확히 "select * from (원문) as q limit $1"이고 안쪽이 원문과 같은지 본다.
  const again = await parseJson(wrapped);
  const s2 = again && Array.isArray(again['stmts']) && again['stmts'].length === 1 && isObj(again['stmts'][0])
    ? unwrap(again['stmts'][0]['stmt'])
    : null;
  const outer = s2 && s2[0] === 'SelectStmt' ? s2[1] : null;
  const from = outer && Array.isArray(outer['fromClause']) && outer['fromClause'].length === 1
    ? unwrap(outer['fromClause'][0])
    : null;
  const limit = outer ? unwrap(outer['limitCount']) : null;
  const target = outer && Array.isArray(outer['targetList']) && outer['targetList'].length === 1
    ? unwrap(outer['targetList'][0])
    : null;
  const targetVal = target && target[0] === 'ResTarget' ? unwrap(target[1]['val']) : null;
  const sameShape =
    outer !== null &&
    Object.keys(outer).sort().join(',') === 'fromClause,limitCount,limitOption,op,targetList' &&
    from !== null && from[0] === 'RangeSubselect' &&
    isObj(from[1]['alias']) && from[1]['alias']['aliasname'] === 'q' &&
    limit !== null && limit[0] === 'ParamRef' && limit[1]['number'] === 1 &&
    targetVal !== null && targetVal[0] === 'ColumnRef' &&
    JSON.stringify(targetVal[1]['fields']) === JSON.stringify([{ A_Star: {} }]) &&
    JSON.stringify(stripLocations(from[1]['subquery'] ?? null)) === JSON.stringify(stripLocations(first['stmt'] ?? null));
  if (!sameShape) return { ok: false, reasons: [{ code: 'wrap_changed_structure', detail: '감싼 뒤 구조가 달라짐' }] };

  return { ok: true, sql: body, wrapped };
}
