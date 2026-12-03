#!/usr/bin/env node
/**
 * DeepSeek 题库网关 (OCS Desktop 专用)
 * ------------------------------------------------------------
 * 作用：把「OCS 网课助手」的自定义题库接口，伪装成一个标准题库，
 *      内部转调 DeepSeek Chat Completions，把自然语言答案翻译成
 *      OCS 脚本能吃的「选项文本 / 字母 / 填空」格式。
 *
 * 协议（OCS -> 本服务，POST /tiku，JSON）：
 *   { "title": "题干", "options": "A. xx\nB. yy\nC. zz", "type": "single" }
 * 响应（本服务 -> OCS）：
 *   { "code": 1, "question": "题干", "answer": "B. yy", "answers": ["B. yy"],
 *     "source": "deepseek", "cached": false, "elapsed": 1234 }
 *
 * 运行： node server.mjs            （真实调用 DeepSeek）
 *        node server.mjs --mock     （离线自测，返回占位答案）
 */
import http from 'node:http';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ARGV = process.argv.slice(2);
const FORCE_MOCK = ARGV.includes('--mock');

/* ======================== 运行时自检 ======================== */
// 唯一硬依赖：Node.js 18+（内置 fetch / AbortController）。不需要 npm install。
if (typeof fetch !== 'function' || typeof AbortController !== 'function') {
  console.error('==========================================================');
  console.error(' 当前 Node 版本过低：' + process.version);
  console.error(' 本网关要求 Node.js 18 及以上（需要内置 fetch）。');
  console.error(' 升级：winget install OpenJS.NodeJS.LTS');
  console.error(' 便携：把 node 免安装包解压到本目录的 node\\ 文件夹即可。');
  console.error('==========================================================');
  process.exit(1);
}

/* ============================ 配置 ============================ */
const DEFAULTS = {
  host: '127.0.0.1',
  port: 18080,
  apiKey: '',                       // 可用环境变量 DEEPSEEK_API_KEY 覆盖
  baseUrl: 'https://api.deepseek.com',
  model: 'deepseek-chat',
  temperature: 0,
  maxTokens: 512,
  timeoutMs: 45000,                 // OCS 侧硬超时 60s，这里留余量
  concurrency: 3,
  retry: 1,
  cache: true,
  doubleCheck: false,               // true = 选择题双采样交叉验证（更准，2 倍 token）
  mock: false,
  log: true,
  cacheMax: 8000
};

function loadConfig() {
  const cfgPath = path.join(__dirname, 'config.json');
  let cfg = { ...DEFAULTS };
  if (fs.existsSync(cfgPath)) {
    try {
      cfg = { ...cfg, ...JSON.parse(fs.readFileSync(cfgPath, 'utf8')) };
    } catch (e) {
      console.error('[warn] config.json 解析失败，使用默认配置:', e.message);
    }
  }
  if (process.env.DEEPSEEK_API_KEY) cfg.apiKey = process.env.DEEPSEEK_API_KEY;
  if (process.env.DEEPSEEK_BASE_URL) cfg.baseUrl = process.env.DEEPSEEK_BASE_URL;
  if (process.env.DEEPSEEK_MODEL) cfg.model = process.env.DEEPSEEK_MODEL;
  if (FORCE_MOCK) cfg.mock = true;
  return cfg;
}

const CFG = loadConfig();
const LOG_DIR = path.join(__dirname, 'logs');
const DB_PATH = path.join(__dirname, 'db.json');
if (CFG.log) fs.mkdirSync(LOG_DIR, { recursive: true });

/* ============================ 日志 ============================ */
function log(level, ...args) {
  const ts = new Date().toLocaleString('zh-CN', { hour12: false });
  const line = `[${ts}] [${level}] ` + args.map(a => (typeof a === 'string' ? a : JSON.stringify(a))).join(' ');
  console.log(line);
  if (!CFG.log) return;
  try {
    const f = path.join(LOG_DIR, `tiku-${new Date().toISOString().slice(0, 10)}.log`);
    fs.appendFileSync(f, line + '\n');
  } catch { /* 忽略 */ }
}

/* ============================ 题库缓存 ============================ */
const memCache = new Map();   // key -> { answer, answers, source, time }
const inflight = new Map();   // key -> Promise

function loadDiskCache() {
  if (!CFG.cache || !fs.existsSync(DB_PATH)) return;
  try {
    const arr = JSON.parse(fs.readFileSync(DB_PATH, 'utf8'));
    for (const item of arr) memCache.set(item.k, item);
    log('info', `已加载本地题库缓存 ${memCache.size} 条`);
  } catch (e) {
    log('warn', '缓存加载失败:', e.message);
  }
}

let saveTimer = null;
function saveDiskCache() {
  if (!CFG.cache) return;
  if (saveTimer) return;
  saveTimer = setTimeout(() => {
    saveTimer = null;
    try {
      const arr = [...memCache.values()].slice(-CFG.cacheMax);
      fs.writeFileSync(DB_PATH, JSON.stringify(arr), 'utf8');
    } catch (e) {
      log('warn', '缓存落盘失败:', e.message);
    }
  }, 1500);
}

/* ============================ 文本工具 ============================ */
const PREFIX_RE = /^\s*[（(【\[]?\s*[A-Za-z]\s*[\.、\)）\]】:：,，]\s*|^\s*[（(【\[]?\s*\d{1,2}\s*[\.、\)）\]】:：,，]\s*|^\s*[①-⑳]\s*/;
const CORRECT_WORDS = ['是', '对', '正确', '确定', '对的', '是的', '正确的', 'true', 'T', 'yes', '1', '√', '✓', 'A'];
const INCORRECT_WORDS = ['非', '否', '错', '错误', 'X', '×', '错的', '不对', '不正确的', '不正确', '不是', '不是的', 'false', 'F', 'no', '0', 'B'];

function stripPrefix(s) {
  return String(s || '').replace(PREFIX_RE, '').trim();
}
function normKey(s) {
  return String(s || '')
    .replace(/\u00a0/g, ' ')
    .replace(/\s+/g, '')
    .replace(/[（(]\s*[)）]/g, '')
    .trim();
}
function splitOptions(optionsStr) {
  if (!optionsStr) return [];
  return String(optionsStr)
    .split(/\r?\n/)
    .map(s => s.trim())
    .filter(Boolean);
}
function isJudgementOptions(opts) {
  if (opts.length !== 2) return false;
  const t = opts.map(stripPrefix);
  const hit = (list) => t.some(x => list.includes(x) || list.includes(x.replace(/[。\s]/g, '')));
  return (hit(CORRECT_WORDS) || hit(['√', '✓', 'T', 'true', '是', '对'])) &&
         (hit(['×', 'X', 'F', 'false', '否', '错', '错误']));
}
function normalizeKind(type, opts) {
  const t = String(type || '').toLowerCase();
  if (t.includes('judge') || t.includes('judgment') || t.includes('true_false')) return 'judgement';
  if (t.includes('multi')) return 'multiple';
  if (t.includes('completion') || t.includes('blank') || t.includes('fill') || t.includes('essay')) return 'completion';
  if (t.includes('single') || t.includes('radio') || t.includes('choice')) return 'single';
  // unknown：靠选项数量推断
  if (opts.length === 0) return 'completion';
  if (isJudgementOptions(opts)) return 'judgement';
  return 'single';
}

/* ============================ DeepSeek 调用 ============================ */
class Semaphore {
  constructor(n) { this.n = n; this.q = []; }
  async acquire() {
    if (this.n > 0) { this.n--; return; }
    await new Promise(r => this.q.push(r));
  }
  release() {
    this.n++;
    const r = this.q.shift();
    if (r) { this.n--; r(); }
  }
}
const sem = new Semaphore(CFG.concurrency);

const SYSTEM_PROMPT = [
  '你是中国高校网课与在线考试的资深答题助手，长期处理超星/学习通、智慧树、职教云、中国大学MOOC、雨课堂等平台的题目。',
  '要求：',
  '1. 只输出一个 JSON 对象，不要输出任何解释性文字、不要 markdown 代码块。',
  '2. 选项序号从 0 开始，按给出的顺序对应 A、B、C、D……',
  '3. 单选题给 1 个序号；多选题给多个序号；判断题给 1 个序号；填空题/简答题给文本。',
  '4. 不确定时也要给出你认为最可能正确的答案，不要留空。',
  '5. 若题干里出现「[图片N]」占位符，说明题目含图片，请根据文字上下文尽力作答。'
].join('\n');

function buildUserPrompt(kind, title, opts) {
  const kindName = { single: '单选题', multiple: '多选题', judgement: '判断题', completion: '填空题/简答题' }[kind] || '单选题';
  const lettered = opts.map((o, i) => `${String.fromCharCode(65 + i)}. ${stripPrefix(o)}`).join('\n');
  const parts = [`【题型】${kindName}`, `【题干】${title || '(空)'}`];
  if (opts.length) parts.push(`【选项】\n${lettered}`);
  if (kind === 'completion') {
    parts.push('【输出格式】{"text":["第1空答案","第2空答案"],"confidence":0.0~1.0}');
  } else {
    parts.push('【输出格式】{"index":[序号],"confidence":0.0~1.0}');
  }
  return parts.join('\n\n');
}

function extractJson(text) {
  if (!text) throw new Error('模型返回为空');
  const raw = String(text).trim();
  try { return JSON.parse(raw); } catch { /* fallthrough */ }
  const fenced = raw.match(/```(?:json)?\s*([\s\S]*?)```/i);
  if (fenced) { try { return JSON.parse(fenced[1].trim()); } catch { /* */ } }
  const braced = raw.match(/\{[\s\S]*\}/);
  if (braced) { try { return JSON.parse(braced[0]); } catch { /* */ } }
  throw new Error('模型输出无法解析为 JSON: ' + raw.slice(0, 200));
}

async function callDeepSeek(messages, model, temperature) {
  const url = CFG.baseUrl.replace(/\/+$/, '') + '/chat/completions';
  const useModel = model || CFG.model;
  const key = String(CFG.apiKey || '').trim();
  if (!key) throw new Error('未配置 DeepSeek API Key：请填 config.json 的 apiKey，或设环境变量 DEEPSEEK_API_KEY');
  if (!/^[\x21-\x7e]+$/.test(key)) {
    throw new Error('API Key 含非 ASCII 字符（多半是占位符没替换干净），当前值：' + key.slice(0, 12) + '...');
  }
  const body = {
    model: useModel,
    messages,
    temperature: temperature ?? CFG.temperature,
    max_tokens: CFG.maxTokens,
    stream: false
  };
  // deepseek-reasoner 不支持 response_format，加了会 400
  if (!/reasoner/i.test(useModel)) body.response_format = { type: 'json_object' };
  const ac = new AbortController();
  const timer = setTimeout(() => ac.abort(), CFG.timeoutMs);
  try {
    const resp = await fetch(url, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${CFG.apiKey}`
      },
      body: JSON.stringify(body),
      signal: ac.signal
    });
    if (!resp.ok) {
      const txt = await resp.text().catch(() => '');
      throw new Error(`DeepSeek HTTP ${resp.status}: ${txt.slice(0, 300)}`);
    }
    const data = await resp.json();
    const content = data?.choices?.[0]?.message?.content;
    return { content, usage: data?.usage };
  } finally {
    clearTimeout(timer);
  }
}

async function askModel(kind, title, opts, temperature) {
  const messages = [
    { role: 'system', content: SYSTEM_PROMPT },
    { role: 'user', content: buildUserPrompt(kind, title, opts) }
  ];
  let lastErr;
  for (let attempt = 0; attempt <= CFG.retry; attempt++) {
    try {
      const { content, usage } = await callDeepSeek(messages, null, temperature);
      return { parsed: extractJson(content), usage, raw: content };
    } catch (e) {
      lastErr = e;
      log('warn', `第 ${attempt + 1} 次调用失败: ${e.message}`);
      if (attempt < CFG.retry) await new Promise(r => setTimeout(r, 800));
    }
  }
  throw lastErr;
}

/* ============================ 答案组装 ============================ */
function pickIndexes(parsed, optCount) {
  const nums = [];
  const addVal = (v) => {
    if (v === null || v === undefined) return;
    if (typeof v === 'string' && !/^\s*\d+(\.\d+)?\s*$/.test(v)) {
      // "A" / "AB" / "A,C" 这类字母答案
      const letters = v.toUpperCase().match(/[A-Z]/g) || [];
      for (const ch of letters) nums.push(ch.charCodeAt(0) - 65);
      return;
    }
    const n = Number(v);
    if (Number.isFinite(n)) nums.push(Math.trunc(n));
  };

  const src = Array.isArray(parsed?.index) ? parsed.index
    : parsed?.index !== undefined ? [parsed.index]
      : Array.isArray(parsed?.answers) ? parsed.answers
        : parsed?.answer !== undefined ? [parsed.answer] : [];
  src.forEach(addVal);

  if (!nums.length) return [];

  // 0-based 是规范；只有「出现 0」或「全部落在 1..optCount 且存在越界值」时才认 1-based
  const hasZero = nums.some(n => n === 0);
  const hasOverflow = nums.some(n => n >= optCount);
  const fixed = (!hasZero && hasOverflow) ? nums.map(n => n - 1) : nums;

  return [...new Set(fixed.filter(n => n >= 0 && n < optCount))].sort((a, b) => a - b);
}

function toJudgementWord(optionLine) {
  const t = stripPrefix(optionLine).replace(/[。\s]/g, '');
  if (CORRECT_WORDS.includes(t) || ['√', '✓', 'T', 'true', '是', '对', '正确'].includes(t)) return '正确';
  if (INCORRECT_WORDS.includes(t) || ['×', 'X', 'F', 'false', '否', '错', '错误'].includes(t)) return '错误';
  return t || '正确';
}

function composeAnswer(kind, opts, parsed) {
  if (kind === 'completion') {
    let texts = parsed?.text ?? parsed?.answer ?? parsed?.answers;
    if (typeof texts === 'string') texts = [texts];
    if (!Array.isArray(texts)) texts = [];
    const clean = texts.map(t => String(t ?? '').replace(/^["'\s]+|["'\s]+$/g, '')).filter(Boolean);
    if (!clean.length) return { answer: '', answers: [] };
    return { answer: clean.join('#'), answers: clean };
  }

  const idx = pickIndexes(parsed, opts.length);
  if (!idx.length) {
    // 兜底：模型直接给了文本
    const t = parsed?.text ?? parsed?.answer;
    if (typeof t === 'string' && t.trim()) {
      const hit = opts.find(o => stripPrefix(o) === stripPrefix(t)) || opts.find(o => stripPrefix(o).includes(stripPrefix(t)));
      if (hit) return { answer: hit, answers: [hit] };
      return { answer: t.trim(), answers: [t.trim()] };
    }
    return { answer: '', answers: [] };
  }

  if (kind === 'judgement') {
    const line = opts[idx[0]] ?? opts[0] ?? '';
    const word = toJudgementWord(line);
    return { answer: word, answers: [word] };
  }

  const picked = idx.map(i => opts[i]).filter(Boolean);
  return { answer: picked.join('#'), answers: picked };
}

/* ============================ 主流程 ============================ */
async function answerQuestion(payload) {
  const title = String(payload.title ?? payload.question ?? payload.q ?? '').trim();
  const optionsStr = payload.options ?? payload.choice ?? '';
  const type = payload.type ?? payload.questionType ?? 'unknown';
  const opts = splitOptions(optionsStr);
  const kind = normalizeKind(type, opts);

  const cacheKey = crypto.createHash('sha1')
    .update(`${kind}|${normKey(title)}|${opts.map(stripPrefix).map(normKey).join('|')}`)
    .digest('hex');

  if (CFG.cache && memCache.has(cacheKey)) {
    const hit = memCache.get(cacheKey);
    return { ...hit.v, question: title, cached: true, source: hit.source || 'cache' };
  }
  if (inflight.has(cacheKey)) {
    const r = await inflight.get(cacheKey);
    return { ...r, question: title, cached: true };
  }

  const task = (async () => {
    const started = Date.now();
    let parsed, usage;
    if (CFG.mock) {
      parsed = kind === 'completion'
        ? { text: ['模拟答案'], confidence: 1 }
        : { index: kind === 'multiple' ? [0, Math.min(2, Math.max(0, opts.length - 1))] : [0], confidence: 1 };
      usage = { mocked: true };
    } else {
      if (!CFG.apiKey) throw new Error('未配置 DeepSeek API Key（config.json 的 apiKey 或环境变量 DEEPSEEK_API_KEY）');
      await sem.acquire();
      try {
        ({ parsed, usage } = await askModel(kind, title, opts));
      } finally {
        sem.release();
      }
    }

    let { answer, answers } = composeAnswer(kind, opts, parsed);

    // 第二次交叉验证：选择题双采样，答案不一致时以主采样为准但记警告
    if (!CFG.mock && CFG.doubleCheck && kind !== 'completion' && answer) {
      try {
        await sem.acquire();
        let parsed2;
        try {
          ({ parsed: parsed2 } = await askModel(kind, title, opts, 0.5));
        } finally {
          sem.release();
        }
        const second = composeAnswer(kind, opts, parsed2);
        if (second.answer && second.answer !== answer) {
          log('warn', `双采样不一致: 主=${answer} 次=${second.answer} | ${title.slice(0, 40)}`);
          parsed.confidence = Math.min(Number(parsed.confidence ?? 0.5), 0.6);
        } else {
          parsed.confidence = Math.max(Number(parsed.confidence ?? 0.8), 0.95);
        }
      } catch (e) {
        log('warn', '交叉验证失败（忽略）:', e.message);
      }
    }
    const result = {
      code: answer ? 1 : 0,
      question: title,
      answer,
      answers,
      kind,
      confidence: parsed?.confidence ?? null,
      source: CFG.mock ? 'mock' : CFG.model,
      elapsed: Date.now() - started,
      usage
    };
    if (answer && CFG.cache) {
      memCache.set(cacheKey, { k: cacheKey, v: { code: 1, answer, answers, kind, confidence: result.confidence }, source: result.source, time: Date.now() });
      saveDiskCache();
    }
    log(answer ? 'info' : 'warn',
      `${kind} ${answer ? 'OK' : 'MISS'} ${result.elapsed}ms | ${title.slice(0, 40)} => ${answer || '(空)'}`);
    return result;
  })();

  inflight.set(cacheKey, task);
  try {
    return await task;
  } finally {
    inflight.delete(cacheKey);
  }
}

/* ============================ HTTP 服务 ============================ */
function readBody(req, limit = 4 * 1024 * 1024) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    req.on('data', c => {
      size += c.length;
      if (size > limit) { reject(new Error('body too large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

function send(res, status, obj) {
  const body = typeof obj === 'string' ? obj : JSON.stringify(obj);
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Headers': '*',
    'Access-Control-Allow-Methods': 'GET,POST,OPTIONS',
    'Content-Length': Buffer.byteLength(body)
  });
  res.end(body);
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || '127.0.0.1'}`);
  if (req.method === 'OPTIONS') return send(res, 204, '');

  // OCS 题库面板的连通性自检是 HEAD <url>?t=时间戳，判定 200~399。
  // HEAD 必须回空 body，否则底层 fetch 会当成异常响应。
  if (req.method === 'HEAD') {
    res.writeHead(200, {
      'Content-Type': 'application/json; charset=utf-8',
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Headers': '*',
      'Access-Control-Allow-Methods': 'GET,POST,HEAD,OPTIONS',
      'Content-Length': '0'
    });
    return res.end();
  }

  try {
    if (url.pathname === '/' || url.pathname === '/health') {
      return send(res, 200, {
        ok: true,
        service: 'deepseek-tiku-gateway',
        version: '1.0.0',
        model: CFG.mock ? 'mock' : CFG.model,
        mock: CFG.mock,
        cacheSize: memCache.size,
        endpoints: ['POST /tiku', 'GET /tiku?title=&options=&type=', 'GET /stats', 'POST /clear-cache', 'GET|POST /shutdown']
      });
    }

    if (url.pathname === '/stats') {
      return send(res, 200, {
        cacheSize: memCache.size,
        concurrency: CFG.concurrency,
        model: CFG.model,
        mock: CFG.mock,
        doubleCheck: CFG.doubleCheck,
        recent: [...memCache.values()].slice(-10).map(x => ({ time: x.time, source: x.source, answer: x.v.answer }))
      });
    }

    if (url.pathname === '/clear-cache' && req.method === 'POST') {
      memCache.clear();
      try { fs.existsSync(DB_PATH) && fs.unlinkSync(DB_PATH); } catch { /* */ }
      return send(res, 200, { ok: true, cacheSize: 0 });
    }

    if (url.pathname === '/shutdown' && (req.method === 'POST' || req.method === 'GET')) {
      send(res, 200, { ok: true, msg: 'shutting down' });
      log('info', '收到关闭指令，准备退出');
      setTimeout(() => {
        try {
          if (CFG.cache) fs.writeFileSync(DB_PATH, JSON.stringify([...memCache.values()].slice(-CFG.cacheMax)), 'utf8');
        } catch { /* */ }
        process.exit(0);
      }, 120);
      return;
    }

    if (url.pathname === '/tiku' || url.pathname === '/search' || url.pathname === '/api/tiku') {
      let payload = {};
      if (req.method === 'GET') {
        payload = {
          title: url.searchParams.get('title') || url.searchParams.get('q') || '',
          options: url.searchParams.get('options') || url.searchParams.get('option') || '',
          type: url.searchParams.get('type') || 'unknown'
        };
      } else {
        const raw = await readBody(req);
        const ct = String(req.headers['content-type'] || '');
        if (ct.includes('application/x-www-form-urlencoded')) {
          const sp = new URLSearchParams(raw);
          payload = Object.fromEntries(sp.entries());
        } else {
          try { payload = raw ? JSON.parse(raw) : {}; } catch { payload = { title: raw }; }
        }
      }
      if (!payload.title && !payload.question) {
        return send(res, 200, { code: 0, question: '', answer: '', msg: '缺少 title' });
      }
      const result = await answerQuestion(payload);
      return send(res, 200, result);
    }

    return send(res, 404, { code: 0, msg: 'not found' });
  } catch (e) {
    log('error', e.stack || e.message);
    return send(res, 200, { code: 0, question: '', answer: '', msg: String(e.message || e) });
  }
});

loadDiskCache();
server.listen(CFG.port, CFG.host, () => {
  log('info', '==============================================');
  log('info', ` DeepSeek 题库网关已启动  http://${CFG.host}:${CFG.port}/tiku`);
  log('info', ` 模型: ${CFG.mock ? 'MOCK 离线模式' : CFG.model}  |  并发: ${CFG.concurrency}  |  缓存: ${CFG.cache ? '开' : '关'}`);
  if (!CFG.mock && !CFG.apiKey) log('warn', ' 还没配置 API Key！请编辑 config.json 的 apiKey 字段');
  log('info', ` 自测: curl "http://${CFG.host}:${CFG.port}/tiku?title=1%2B1%3D%3F&options=A.1%0AB.2&type=single"`);
  log('info', '==============================================');
});

process.on('SIGINT', () => {
  log('info', '正在退出，保存缓存...');
  try {
    if (CFG.cache) fs.writeFileSync(DB_PATH, JSON.stringify([...memCache.values()].slice(-CFG.cacheMax)), 'utf8');
  } catch { /* */ }
  process.exit(0);
});