#!/usr/bin/env node
// Drive the traffic UI the way its scene buttons do, and tally what happened.
//
//   node scripts/scene-run.cjs https://pulse.<apps domain> --scene 1      one of the talk's five scenes
//   node scripts/scene-run.cjs https://pulse.<apps domain> 60 '{"tiers":["max"],"models":"qwen","shape":"short","rate":5}'
//
// It speaks to the UI's WebSocket like the browser does: starts traffic, counts per user (done,
// rate limited, errors, which replica served it, how much of the prompt came from cache), then
// stops the traffic. Needs Node 22 or later (built-in WebSocket); nothing to install.
//
// Scenes (the same settings as app/client/src/components/scenes.ts; keep them in step):
//   1  tiers and limits    all users, internal models, short prompts, 2/s, 40 s
//   2  vLLM batching       Max, Qwen3, short, 5/s, 60 s
//   3  autoscaling         Max, Qwen3, unique 2,000-token prefixes, 1/s, until the autoscaler scales (max 240 s)
//   4  llm-d cache routing Max, Qwen3, one shared 2,000-token document, 1/s, 90 s (wants 2 Qwen3 replicas)
//   5  cloud APIs          Pro + Max, Gemini, GPT and Qwen3, short, 1/s, 30 s (calls the paid models)
//
// Options: --timeline     print Qwen3's per-replica requests/s every 5 s
//          --until-scale  stop 3 s after the first autoscaler decision (scene 3 does this by itself)
//          --insecure     accept a self-signed certificate
// Exit status 1 when a request failed, or nothing completed (an --until-scale run: it never scaled).
'use strict';

const SCENES = {
  1: { secs: 40, cfg: { tiers: ['all'], models: 'internal', shape: 'short', rate: 2 } },
  2: { secs: 60, cfg: { tiers: ['max'], models: 'qwen', shape: 'short', rate: 5 } },
  3: { secs: 240, untilScale: true, cfg: { tiers: ['max'], models: 'qwen', shape: 'unique-prefix', tokens: 2000, rate: 1 } },
  4: { secs: 90, cfg: { tiers: ['max'], models: 'qwen', shape: 'shared-prefix', tokens: 2000, rate: 1 } },
  5: { secs: 30, cfg: { tiers: ['pro', 'max'], models: 'cloud', shape: 'short', rate: 1 } },
};

const args = process.argv.slice(2);
const flag = f => { const i = args.indexOf(f); if (i >= 0) { args.splice(i, 1); return true; } return false; };
const timeline = flag('--timeline');
let untilScale = flag('--until-scale');
if (flag('--insecure')) process.env.NODE_TLS_REJECT_UNAUTHORIZED = '0';
let secs, cfg;
const si = args.indexOf('--scene');
if (si >= 0) {
  const s = SCENES[args[si + 1]];
  if (!s) { console.error('--scene takes 1 to 5'); process.exit(2); }
  ({ secs, cfg } = s); untilScale = untilScale || !!s.untilScale; args.splice(si, 2);
} else if (args.length >= 3) {
  secs = Number(args[1]); cfg = JSON.parse(args[2]);
}
if (!args[0] || !cfg || typeof WebSocket === 'undefined') {
  console.error('usage: node scripts/scene-run.cjs <UI URL> --scene <1-5> | <seconds> <json> [--timeline] [--until-scale] [--insecure]  (Node 22+)');
  process.exit(2);
}
const url = args[0].replace(/^http/, 'ws').replace(/\/+$/, '').replace(/(\/ws)?$/, '/ws');

const per = {}, errs = {}, status = {};
let started = false, scale = null, finished = false;
const t0 = Date.now();
const u = n => (per[n] ??= { done: 0, limited: 0, err: 0, by: {}, cached: 0, prompt: 0 });
const isQwen = name => /qwen/i.test(name);
const pickModel = m =>
  cfg.models === 'internal' ? m.type === 'internal'
    : cfg.models === 'cloud' ? m.type !== 'internal' || isQwen(m.name)
      : new RegExp(cfg.models, 'i').test(m.name);

const ws = new WebSocket(url);
const send = o => ws.send(JSON.stringify(o));

function stop(why, code) {
  if (finished) return;
  finished = true;
  send({ type: 'stop_traffic' });
  console.log(`stopped (${why}) after ${((Date.now() - t0) / 1000).toFixed(0)} s${scale ? ' | scale_event: ' + scale : ''}`);
  let done = 0, failed = 0;
  for (const [n, d] of Object.entries(per).sort()) {
    done += d.done; failed += d.err;
    const cached = d.prompt ? ` | cached ${Math.round((100 * d.cached) / d.prompt)}%` : '';
    console.log(`  ${n.padEnd(6)} done ${String(d.done).padStart(4)} limited ${d.limited} err ${d.err} | ${JSON.stringify(d.by)}${cached}`);
  }
  if (Object.keys(errs).length) console.log('  errors by status:', JSON.stringify(errs));
  for (const [m, s] of Object.entries(status)) {
    if (!isQwen(m) || !s.replicas?.length) continue;
    console.log('  qwen3 replicas: ' + s.replicas.map(r =>
      `[running ${r.runningRequests} queued ${r.queuedRequests} kv ${r.kvCachePercent}% hit ${r.cacheHitPercent ?? 'idle'} req/s ${r.requestsPerSecond}]`).join(' '));
  }
  // An --until-scale run can scale before its first long prompt completes: there, scaling is the result.
  const bad = failed > 0 || (untilScale ? !scale : done === 0);
  console.log(bad ? 'RESULT: FAIL' : 'RESULT: ok');
  setTimeout(() => process.exit(code ?? (bad ? 1 : 0)), 800);
}

ws.addEventListener('message', ev => {
  const m = JSON.parse(String(ev.data));
  if (m.type === 'config' && !started) {
    started = true;
    const users = m.users.filter(x => cfg.tiers.includes('all') || cfg.tiers.includes((x.tier || 'admin').toLowerCase())).map(x => x.name);
    const models = m.models.filter(pickModel).map(x => x.name);
    console.log('users', users.join(','), '| models', models.map(x => x.split('/').pop()).join(','));
    send({ type: 'start_traffic', pattern: 'concurrent', usersEnabled: users, modelsEnabled: models,
      ratePerSecond: cfg.rate, promptShape: cfg.shape, promptTokens: cfg.tokens || 1500 });
    setTimeout(() => stop('time'), secs * 1000);
    if (timeline) setInterval(() => {
      const s = Object.entries(status).find(([k]) => isQwen(k));
      if (s) console.log(`  t=${Math.round((Date.now() - t0) / 1000)}s req/s per replica ${JSON.stringify(s[1].replicas.map(r => r.requestsPerSecond))}`);
    }, 5000);
  }
  if (m.type === 'request_complete') {
    const d = u(m.user); d.done++;
    const r = (m.upstream || '?').replace(/:\d+$/, '');
    d.by[r] = (d.by[r] || 0) + 1;
    d.cached += m.cachedTokens || 0; d.prompt += m.promptTokens || 0;
  }
  if (m.type === 'rate_limited') u(m.user).limited++;
  if (m.type === 'request_error') { u(m.user).err++; errs[m.status] = (errs[m.status] || 0) + 1; }
  if (m.type === 'model_status') status[m.model] = m;
  if (m.type === 'scale_event' && !scale && m.direction === 'up') {
    scale = `${m.direction} ${m.from}->${m.to}: ${m.summary}`;
    if (untilScale) setTimeout(() => stop('scale'), 3000);
  }
});
// Ctrl-C must not leave traffic running (scene 5 calls the paid models): stop it first.
for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => (started ? stop('interrupted', 130) : process.exit(130)));
ws.addEventListener('error', ev => { console.error('websocket error:', ev.message || ev.error?.message || 'connection failed'); process.exit(1); });
ws.addEventListener('close', () => { if (!finished) { console.error('websocket closed early'); process.exit(1); } });
