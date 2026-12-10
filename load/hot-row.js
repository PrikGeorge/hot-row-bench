// Hot-row bench load: open model (constant-arrival-rate), k6 2.4.
//
// Scenarios:
//   hot_ops  - POST /wallets/1/ops at HOT_RATE, debit with probability DEBIT_SHARE
//   cold_ops - POST /wallets/{zipf}/ops at COLD_RATE (default max(0, 4000 - HOT_RATE)), debit 50%
//   reads    - GET /wallets/{id}/balance at READ_RATE: half hot, half cold (Zipf)
//
// Oracle counters (tag kind): oracle_applied_credit / oracle_applied_debit and
// oracle_unknown_credit / oracle_unknown_debit (sum of |amount|).
//   200 -> applied; 409, 503 -> not applied (contract guarantee);
//   500, 0 (client timeout / network error) and any other code -> unknown.
//
// SLO: per kind x op, p99 of successful (status 200) answers <= 200 ms
// and errors < 0.1 % of the OFFERED load of each scenario:
//   (not 200/409 + dropped_iterations) / (rate x duration).
// dropped_iterations > 0 marks the point GENERATOR_LIMITED=1 (open model turned closed).
//
// handleSummary writes SUMMARY_FILE (raw JSON), ORACLE_FILE (KEY=VALUE lines for
// bash, default: oracle.env next to SUMMARY_FILE) and a text report to stdout.
// WARMUP=1: JIT warm-up mode, no thresholds, no files, one-line stdout.

import http from 'k6/http';
import exec from 'k6/execution';
import { SharedArray } from 'k6/data';
import { Counter } from 'k6/metrics';

// ---------------------------------------------------------------------------
// Parameters
// ---------------------------------------------------------------------------
function envNum(name, def) {
  const v = __ENV[name];
  if (v === undefined || v === '') return def;
  const n = Number(v);
  if (!Number.isFinite(n)) throw new Error(`${name}=${v} is not a number`);
  return n;
}

const BASE_URLS = (__ENV.BASE_URLS || 'http://app1:8080,http://app2:8080,http://app3:8080,http://app4:8080')
  .split(',').map((s) => s.trim().replace(/\/+$/, '')).filter((s) => s.length > 0);
const HOT_ID = envNum('HOT_ID', 1);
const COLD_FIRST_ID = envNum('COLD_FIRST_ID', 2);
const COLD_COUNT = envNum('COLD_COUNT', 100000);
// s = 0.7 on 100 000 ranks gives rank 1 about 1 % of the cold flow;
// s = 1.1 gave it 13.5 %, a "cold" row hotter than the hot one.
const ZIPF_S = envNum('ZIPF_S', 0.7);
// Zipf rank -> wallet id goes through a fixed permutation (k * ZIPF_STRIDE mod N),
// so the most popular cold wallets are not the neighbours of the hot row on its
// heap page (ids 2..~70 share page 0 with id 1 at fillfactor 50). 0 = identity.
const ZIPF_STRIDE = envNum('ZIPF_STRIDE', 7919);
const HOT_RATE = envNum('HOT_RATE', 1000);
const COLD_RATE = envNum('COLD_RATE', Math.max(0, 4000 - HOT_RATE));
const READ_RATE = envNum('READ_RATE', 1000);
const DEBIT_SHARE = envNum('DEBIT_SHARE', 0.05);
const COLD_DEBIT_SHARE = envNum('COLD_DEBIT_SHARE', 0.5);
const AMOUNT = envNum('AMOUNT', 100);
const DURATION = __ENV.DURATION || '10m';
// Pre-allocated up front (preAllocatedVUs = maxVUs). Measured on k6 2.4:
// 5000 idle VUs = 1.24 GiB and ~10 s of init; the pilot had 3500 busy VUs in
// 1.9 GiB (~0.55 MB each), so 2000 + 2000 + 1000 busy VUs fit in ~3 GB of the
// 8 GB k6 limit. By Little's law 2000 VUs carry 400 ops/s stuck for 5 s (the
// server timeouts); past maxVUs k6 drops iterations and the point is flagged
// GENERATOR_LIMITED (the errors of the offered load include them).
const MAX_VUS = envNum('MAX_VUS', 2000);            // hot_ops and cold_ops, each
const READ_MAX_VUS = envNum('READ_MAX_VUS', 1000);  // reads
const WINDOW_S = parseDuration(DURATION);
const TIMEOUT = __ENV.HTTP_TIMEOUT || '30s';
const WARMUP = __ENV.WARMUP === '1' || __ENV.WARMUP === 'true';
const RUN_TAG = __ENV.RUN_TAG || '';
const SUMMARY_FILE = __ENV.SUMMARY_FILE || '';
const ORACLE_FILE = __ENV.ORACLE_FILE
  || (SUMMARY_FILE ? SUMMARY_FILE.replace(/[^/]*$/, '') + 'oracle.env' : '');

if (BASE_URLS.length === 0) throw new Error('BASE_URLS is empty');
if (!(DEBIT_SHARE >= 0 && DEBIT_SHARE <= 1)) throw new Error(`DEBIT_SHARE=${DEBIT_SHARE} not in [0,1]`);
if (!(AMOUNT > 0) || !Number.isInteger(AMOUNT)) throw new Error(`AMOUNT=${AMOUNT} must be a positive integer`);
if (ZIPF_STRIDE !== 0 && gcd(ZIPF_STRIDE, COLD_COUNT) !== 1) {
  throw new Error(`ZIPF_STRIDE=${ZIPF_STRIDE} must be coprime with COLD_COUNT=${COLD_COUNT}`);
}

// "90", "30s", "10m", "1h", "1m30s" -> seconds
function parseDuration(s) {
  if (/^\d+(\.\d+)?$/.test(s)) return Number(s);
  const re = /(\d+(?:\.\d+)?)(ms|h|m|s)/g;
  let total = 0;
  let m;
  let consumed = '';
  while ((m = re.exec(s)) !== null) {
    const v = Number(m[1]);
    total += m[2] === 'h' ? v * 3600 : m[2] === 'm' ? v * 60 : m[2] === 'ms' ? v / 1000 : v;
    consumed += m[0];
  }
  if (consumed !== s) throw new Error(`cannot parse DURATION=${s}`);
  return total;
}

function gcd(a, b) { while (b) { [a, b] = [b, a % b]; } return Math.abs(a); }

// ---------------------------------------------------------------------------
// Zipf(s) over COLD_COUNT ranks: CDF built once and shared between VUs.
// ---------------------------------------------------------------------------
const ZIPF_CDF = new SharedArray('zipf-cdf', function () {
  const cdf = new Array(COLD_COUNT);
  let acc = 0;
  for (let k = 1; k <= COLD_COUNT; k++) {
    acc += 1 / Math.pow(k, ZIPF_S);
    cdf[k - 1] = acc;
  }
  for (let i = 0; i < COLD_COUNT; i++) cdf[i] /= acc;
  cdf[COLD_COUNT - 1] = 1;
  return cdf;
});

// Returns rank 1..COLD_COUNT.
function zipfRank() {
  const u = Math.random();
  let lo = 0;
  let hi = COLD_COUNT - 1;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (ZIPF_CDF[mid] < u) lo = mid + 1; else hi = mid;
  }
  return lo + 1;
}

function rankToId(k) {
  const idx = ZIPF_STRIDE === 0 ? k - 1 : (k * ZIPF_STRIDE) % COLD_COUNT;
  return COLD_FIRST_ID + idx;
}

function coldId() {
  return rankToId(zipfRank());
}

// The most popular cold wallet (rank 1): its share of the cold flow and its
// offered rate (cold changes + the cold half of the reads). Same CDF as the load.
const COLD_TOP_P1 = ZIPF_CDF[0];
const COLD_TOP_KEY_ID = rankToId(1);
const COLD_TOP_KEY_CHANGE_RPS = COLD_RATE * COLD_TOP_P1;
const COLD_TOP_KEY_RPS = COLD_TOP_KEY_CHANGE_RPS + READ_RATE * 0.5 * COLD_TOP_P1;

// ---------------------------------------------------------------------------
// Metrics
// ---------------------------------------------------------------------------
const oracleAppliedCredit = new Counter('oracle_applied_credit');
const oracleAppliedDebit = new Counter('oracle_applied_debit');
const oracleUnknownCredit = new Counter('oracle_unknown_credit');
const oracleUnknownDebit = new Counter('oracle_unknown_debit');

// 409 is a business answer, not a failure: http_req_failed counts 503/500/0/other.
http.setResponseCallback(http.expectedStatuses(200, 409));

const KINDS = ['hot', 'cold'];
const OPS = ['change', 'balance'];
const STATUSES = ['200', '409', '503', '500', '0'];
const SCENARIOS = ['hot_ops', 'cold_ops', 'reads'];

function scenario(rate, maxVUs, exec) {
  return {
    executor: 'constant-arrival-rate',
    exec,
    rate,
    timeUnit: '1s',
    duration: DURATION,
    // Main run: every VU is allocated before the start, so k6 never
    // pauses to grow the pool mid-run; when all maxVUs are busy it drops
    // iterations, which count as errors of the offered load and flag the point
    // GENERATOR_LIMITED. Warm-up: ~100 ms of work pre-allocated, rest on demand.
    preAllocatedVUs: WARMUP ? Math.min(maxVUs, Math.max(10, Math.ceil(rate * 0.1))) : maxVUs,
    maxVUs,
    // > HTTP timeout: every started request either completes or times out and is
    // counted (applied / unknown) before k6 stops; nothing is silently cut off.
    gracefulStop: '40s',
  };
}

const scenarios = {};
if (HOT_RATE > 0) scenarios.hot_ops = scenario(HOT_RATE, MAX_VUS, 'hotOps');
if (COLD_RATE > 0) scenarios.cold_ops = scenario(COLD_RATE, MAX_VUS, 'coldOps');
if (READ_RATE > 0) scenarios.reads = scenario(READ_RATE, READ_MAX_VUS, 'reads');
if (Object.keys(scenarios).length === 0) throw new Error('all rates are 0');

// Thresholds double as "please keep these sub-metrics in the summary" markers:
// handleSummary only sees tag sub-metrics that have a threshold.
// SLO thresholds (exit 99) only where the segment has traffic: hot change needs
// HOT_RATE, cold change COLD_RATE, both balances READ_RATE.
const hasTraffic = (kind, op) => (op === 'balance' ? READ_RATE > 0 : kind === 'hot' ? HOT_RATE > 0 : COLD_RATE > 0);
const thresholds = {};
if (!WARMUP) {
  for (const kind of KINDS) {
    for (const op of OPS) {
      const slo = hasTraffic(kind, op);
      // SLO: errors < 0.1 % of the answered requests of the segment (the share of
      // the OFFERED load, with dropped iterations, is computed in handleSummary).
      thresholds[`http_req_failed{kind:${kind},op:${op}}`] = [slo ? 'rate<0.001' : 'rate>=0'];
      // SLO: p99 of successful answers <= 200 ms
      thresholds[`http_req_duration{kind:${kind},op:${op},status:200}`] = [slo ? 'p(99)<200' : 'max>=0'];
      // all statuses together (409, fast and slow 503): reported, not judged
      thresholds[`http_req_duration{kind:${kind},op:${op}}`] = ['max>=0'];
      thresholds[`http_reqs{kind:${kind},op:${op}}`] = ['count>=0'];
      for (const st of STATUSES) thresholds[`http_reqs{kind:${kind},op:${op},status:${st}}`] = ['count>=0'];
    }
    for (const m of ['oracle_applied_credit', 'oracle_applied_debit', 'oracle_unknown_credit', 'oracle_unknown_debit']) {
      thresholds[`${m}{kind:${kind}}`] = ['count>=0'];
    }
  }
  for (const sc of SCENARIOS) {
    thresholds[`dropped_iterations{scenario:${sc}}`] = ['count>=0'];
    thresholds[`iterations{scenario:${sc}}`] = ['count>=0'];
  }
}

export const options = {
  scenarios,
  thresholds,
  discardResponseBodies: true,
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(99)', 'p(99.9)', 'max', 'count'],
  // No per-URL tags: every wallet id would become its own time series.
  systemTags: ['status', 'method', 'name', 'scenario', 'expected_response', 'error_code'],
  tags: RUN_TAG ? { run: RUN_TAG } : {},
  noConnectionReuse: false,
  userAgent: 'hot-row-bench-k6',
  setupTimeout: '60s',
  teardownTimeout: '60s',
};

// ---------------------------------------------------------------------------
// Request helpers
// ---------------------------------------------------------------------------
const JSON_HEADERS = { 'Content-Type': 'application/json' };

function baseUrl() {
  // Global round-robin across instances: iterationInTest is unique per scenario.
  return BASE_URLS[exec.scenario.iterationInTest % BASE_URLS.length];
}

function change(kind, id, debit) {
  const amount = debit ? -AMOUNT : AMOUNT;
  const opId = `${exec.scenario.name}-${exec.scenario.iterationInTest}`;
  const res = http.post(`${baseUrl()}/wallets/${id}/ops`, `{"amount":${amount}}`, {
    headers: Object.assign({ 'X-Op-Id': opId }, JSON_HEADERS),
    timeout: TIMEOUT,
    tags: { kind, op: 'change', name: 'POST /wallets/{id}/ops' },
  });
  const tags = { kind };
  switch (res.status) {
    case 200:
      (debit ? oracleAppliedDebit : oracleAppliedCredit).add(AMOUNT, tags);
      break;
    case 409: // insufficient funds: business refusal, not applied
    case 503: // pool/lock/tx timeout, retries exhausted, bulkhead: rolled back
      break;
    default:  // 500, 0 (timeout / reset) and anything unexpected: outcome unknown
      (debit ? oracleUnknownDebit : oracleUnknownCredit).add(AMOUNT, tags);
  }
}

function balance(kind, id) {
  http.get(`${baseUrl()}/wallets/${id}/balance`, {
    timeout: TIMEOUT,
    tags: { kind, op: 'balance', name: 'GET /wallets/{id}/balance' },
  });
}

export function hotOps() {
  change('hot', HOT_ID, Math.random() < DEBIT_SHARE);
}

export function coldOps() {
  change('cold', coldId(), Math.random() < COLD_DEBIT_SHARE);
}

export function reads() {
  if (Math.random() < 0.5) balance('hot', HOT_ID); else balance('cold', coldId());
}

// ---------------------------------------------------------------------------
// Summary
// ---------------------------------------------------------------------------
function mval(data, name, field) {
  const m = data.metrics[name];
  if (!m || !m.values) return 0;
  const v = m.values[field];
  return v === undefined || v === null || Number.isNaN(v) ? 0 : v;
}

const int = (x) => Math.round(x);
const ms = (x) => (Math.round(x * 100) / 100).toFixed(2);

export function handleSummary(data) {
  // Rates are per arrival window (DURATION): testRunDurationMs of k6 2.4 does not
  // cover the whole window (27.5 s for a 30 s scenario in a smoke run).
  const durS = WINDOW_S;
  const runS = (data.state && data.state.testRunDurationMs ? data.state.testRunDurationMs : 0) / 1000;

  if (WARMUP) {
    return {
      stdout: `warm-up done: ${int(mval(data, 'http_reqs', 'count'))} requests in ${durS.toFixed(1)} s, `
        + `failed ${(mval(data, 'http_req_failed', 'rate') * 100).toFixed(3)} %, `
        + `p99 ${ms(mval(data, 'http_req_duration', 'p(99)'))} ms, `
        + `dropped ${int(mval(data, 'dropped_iterations', 'count'))}\n`,
    };
  }

  const env = [];
  const put = (k, v) => env.push(`${k}=${v}`);
  put('K6_RUN_TAG', RUN_TAG.replace(/[^A-Za-z0-9_.:-]/g, '_'));
  put('K6_DURATION_S', durS);
  put('K6_TEST_RUN_DURATION_S', runS.toFixed(3));
  put('K6_HOT_RATE', HOT_RATE);
  put('K6_COLD_RATE', COLD_RATE);
  put('K6_READ_RATE', READ_RATE);
  put('K6_DEBIT_SHARE', DEBIT_SHARE);
  put('K6_AMOUNT', AMOUNT);
  put('K6_HTTP_REQS', int(mval(data, 'http_reqs', 'count')));
  put('K6_HTTP_REQ_FAILED_RATE', mval(data, 'http_req_failed', 'rate').toFixed(6));
  put('K6_ITERATIONS', int(mval(data, 'iterations', 'count')));
  put('K6_DROPPED_ITERATIONS', int(mval(data, 'dropped_iterations', 'count')));
  put('K6_VUS_MAX', int(mval(data, 'vus_max', 'max')));
  for (const sc of SCENARIOS) {
    const S = sc.toUpperCase();
    put(`K6_ITERATIONS_${S}`, int(mval(data, `iterations{scenario:${sc}}`, 'count')));
    put(`K6_DROPPED_${S}`, int(mval(data, `dropped_iterations{scenario:${sc}}`, 'count')));
  }
  for (const kind of KINDS) {
    const K = kind.toUpperCase();
    put(`K6_${K}_APPLIED_CREDIT`, int(mval(data, `oracle_applied_credit{kind:${kind}}`, 'count')));
    put(`K6_${K}_APPLIED_DEBIT`, int(mval(data, `oracle_applied_debit{kind:${kind}}`, 'count')));
    put(`K6_${K}_UNKNOWN_CREDIT`, int(mval(data, `oracle_unknown_credit{kind:${kind}}`, 'count')));
    put(`K6_${K}_UNKNOWN_DEBIT`, int(mval(data, `oracle_unknown_debit{kind:${kind}}`, 'count')));
    for (const op of OPS) {
      const P = `K6_${K}_${op.toUpperCase()}`;
      const total = int(mval(data, `http_reqs{kind:${kind},op:${op}}`, 'count'));
      let known = 0;
      put(`${P}_TOTAL`, total);
      for (const st of STATUSES) {
        const c = int(mval(data, `http_reqs{kind:${kind},op:${op},status:${st}}`, 'count'));
        known += c;
        put(`${P}_${st}`, c);
      }
      put(`${P}_OTHER`, total - known);
      const d = `http_req_duration{kind:${kind},op:${op}}`;
      put(`${P}_P50_MS`, ms(mval(data, d, 'med')));
      put(`${P}_P90_MS`, ms(mval(data, d, 'p(90)')));
      put(`${P}_P99_MS`, ms(mval(data, d, 'p(99)')));
      put(`${P}_P999_MS`, ms(mval(data, d, 'p(99.9)')));
      put(`${P}_MAX_MS`, ms(mval(data, d, 'max')));
      // successful answers only (status 200): the SLO latency
      const dok = `http_req_duration{kind:${kind},op:${op},status:200}`;
      put(`${P}_OK_P50_MS`, ms(mval(data, dok, 'med')));
      put(`${P}_OK_P90_MS`, ms(mval(data, dok, 'p(90)')));
      put(`${P}_OK_P99_MS`, ms(mval(data, dok, 'p(99)')));
      put(`${P}_OK_P999_MS`, ms(mval(data, dok, 'p(99.9)')));
      put(`${P}_OK_MAX_MS`, ms(mval(data, dok, 'max')));
      put(`${P}_FAILED_RATE`, mval(data, `http_req_failed{kind:${kind},op:${op}}`, 'rate').toFixed(6));
    }
  }

  // Errors as a share of the OFFERED load, per scenario:
  //   (answers other than 200/409 + dropped iterations) / (rate x duration)
  const num = (k) => Number(env.find((l) => l.startsWith(`${k}=`)).split('=')[1]);
  const notOk = (P) => num(`${P}_503`) + num(`${P}_500`) + num(`${P}_0`) + num(`${P}_OTHER`);
  const scen = {
    HOT_OPS: { rate: HOT_RATE, errors: notOk('K6_HOT_CHANGE') },
    COLD_OPS: { rate: COLD_RATE, errors: notOk('K6_COLD_CHANGE') },
    // GET has no business refusal: anything but 200 is an error
    READS: {
      rate: READ_RATE,
      errors: num('K6_HOT_BALANCE_TOTAL') - num('K6_HOT_BALANCE_200')
        + num('K6_COLD_BALANCE_TOTAL') - num('K6_COLD_BALANCE_200'),
    },
  };
  let errShareMax = 0;
  let sloErr = 1;
  for (const [S, s] of Object.entries(scen)) {
    // k6 also starts an iteration at t = 0: started + dropped can exceed rate x duration by one
    const offered = Math.max(Math.round(s.rate * durS), num(`K6_ITERATIONS_${S}`) + num(`K6_DROPPED_${S}`));
    const errors = s.errors + num(`K6_DROPPED_${S}`);
    const share = offered > 0 ? errors / offered : 0;
    put(`K6_OFFERED_${S}`, offered);
    put(`K6_ERRORS_${S}`, errors);
    put(`K6_ERR_SHARE_${S}`, share.toFixed(6));
    if (share > errShareMax) errShareMax = share;
    if (offered > 0 && share >= 0.001) sloErr = 0;
  }
  put('K6_ERR_SHARE_MAX', errShareMax.toFixed(6));
  put('GENERATOR_LIMITED', num('K6_DROPPED_ITERATIONS') > 0 ? 1 : 0);
  // p99 of successful answers per kind x op with traffic
  let sloP99 = 1;
  const p99Fail = [];
  for (const kind of KINDS) {
    for (const op of OPS) {
      if (!hasTraffic(kind, op)) continue;
      const P = `K6_${kind.toUpperCase()}_${op.toUpperCase()}`;
      if (num(`${P}_200`) === 0 || num(`${P}_OK_P99_MS`) > 200) { sloP99 = 0; p99Fail.push(`${kind}_${op}`); }
    }
  }
  put('K6_SLO_ERR_OK', sloErr);
  put('K6_SLO_P99_OK', sloP99);
  put('K6_SLO_P99_FAILED', p99Fail.join(',') || '-');
  // load shape
  put('K6_ZIPF_S', ZIPF_S);
  put('K6_COLD_TOP_KEY_ID', COLD_TOP_KEY_ID);
  put('K6_COLD_TOP_KEY_P1', COLD_TOP_P1.toFixed(6));
  put('K6_COLD_TOP_KEY_CHANGE_RPS', COLD_TOP_KEY_CHANGE_RPS.toFixed(2));
  put('K6_COLD_TOP_KEY_RPS', COLD_TOP_KEY_RPS.toFixed(2));
  put('K6_MAX_VUS', MAX_VUS);
  put('K6_READ_MAX_VUS', READ_MAX_VUS);

  const envText = env.join('\n') + '\n';
  const kv = Object.fromEntries(env.map((l) => l.split('=')));

  // Text report
  const lines = [];
  lines.push(`hot-row-bench k6 summary ${RUN_TAG ? `[${RUN_TAG}] ` : ''}- ${durS.toFixed(1)} s`);
  lines.push(`target rates: hot ${HOT_RATE}/s (debit ${DEBIT_SHARE}), cold ${COLD_RATE}/s, reads ${READ_RATE}/s; instances ${BASE_URLS.length}`);
  lines.push(`http_reqs ${kv.K6_HTTP_REQS}, failed (not 200/409) ${(Number(kv.K6_HTTP_REQ_FAILED_RATE) * 100).toFixed(3)} %, `
    + `dropped iterations ${kv.K6_DROPPED_ITERATIONS} (hot ${kv.K6_DROPPED_HOT_OPS}, cold ${kv.K6_DROPPED_COLD_OPS}, reads ${kv.K6_DROPPED_READS}), max VUs ${kv.K6_VUS_MAX}`
    + (kv.GENERATOR_LIMITED === '1' ? '  GENERATOR_LIMITED' : ''));
  lines.push(`errors / offered load: hot_ops ${(Number(kv.K6_ERR_SHARE_HOT_OPS) * 100).toFixed(3)} %, `
    + `cold_ops ${(Number(kv.K6_ERR_SHARE_COLD_OPS) * 100).toFixed(3)} %, reads ${(Number(kv.K6_ERR_SHARE_READS) * 100).toFixed(3)} %`);
  lines.push(`cold top key: id ${COLD_TOP_KEY_ID}, ${(COLD_TOP_P1 * 100).toFixed(2)} % of the cold flow (Zipf s=${ZIPF_S}), `
    + `${COLD_TOP_KEY_RPS.toFixed(1)} ops/s incl. reads`);
  lines.push('');
  lines.push('kind  op       total     200/s     200     409     503     500   0/tmo   other   p50 ms   p99 ms p99.9 ms   max ms  okp99 ms');
  for (const kind of KINDS) {
    for (const op of OPS) {
      const P = `K6_${kind.toUpperCase()}_${op.toUpperCase()}`;
      const okRate = durS > 0 ? (Number(kv[`${P}_200`]) / durS).toFixed(1) : '0';
      lines.push([
        kind.padEnd(5), op.padEnd(7), kv[`${P}_TOTAL`].padStart(8), okRate.padStart(9),
        kv[`${P}_200`].padStart(7), kv[`${P}_409`].padStart(7), kv[`${P}_503`].padStart(7),
        kv[`${P}_500`].padStart(7), kv[`${P}_0`].padStart(7), String(kv[`${P}_OTHER`]).padStart(7),
        kv[`${P}_P50_MS`].padStart(8), kv[`${P}_P99_MS`].padStart(8), kv[`${P}_P999_MS`].padStart(8), kv[`${P}_MAX_MS`].padStart(8),
        kv[`${P}_OK_P99_MS`].padStart(9),
      ].join(' '));
    }
  }
  lines.push('');
  for (const kind of KINDS) {
    const K = kind.toUpperCase();
    lines.push(`oracle ${kind}: applied +${kv[`K6_${K}_APPLIED_CREDIT`]} -${kv[`K6_${K}_APPLIED_DEBIT`]}, `
      + `unknown +${kv[`K6_${K}_UNKNOWN_CREDIT`]} -${kv[`K6_${K}_UNKNOWN_DEBIT`]}`);
  }
  lines.push('');
  lines.push('thresholds (SLO):');
  for (const [name, m] of Object.entries(data.metrics)) {
    if (!m.thresholds) continue;
    for (const [expr, t] of Object.entries(m.thresholds)) {
      if (/^(count|max|rate)>=0$/.test(expr)) continue; // summary markers, always pass
      lines.push(`  ${t.ok ? 'ok  ' : 'FAIL'} ${name} ${expr}`);
    }
  }

  const out = { stdout: lines.join('\n') + '\n' };
  if (SUMMARY_FILE) out[SUMMARY_FILE] = JSON.stringify(data, null, 1);
  if (ORACLE_FILE) out[ORACLE_FILE] = envText;
  return out;
}
