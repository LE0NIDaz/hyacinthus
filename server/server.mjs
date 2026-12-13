#!/usr/bin/env node
// 雨课堂动态码「一人取码、多账号并发签到」服务原型。
//
// 架构：
//   任意客户端捕获到有效 qrContent
//     → POST /api/qr {classroomId, qrContent}
//     → 服务端并发调用 /api/v3/app/qr-code/verify（每个用户用自己的 Cookie）
//     → 8 秒窗口内收集各自的 ticket
//     → 再并发调用 /api/v3/lesson/checkin 携带 ticket
//
// 安全：
//   - 用户 Cookie 使用 AES-256-GCM 加密后落盘；密钥在 data/cookie.key
//   - 所有写接口需要 X-Admin-Token；未设置 ADMIN_TOKEN 时自动生成到 data/admin.token
//   - 默认只监听 127.0.0.1；局域网部署请显式 HOST=0.0.0.0 并设置强 ADMIN_TOKEN
//   - 日志不输出 Cookie、ticket、lessonToken
//
// 仅用于已明确同意并自行注册的账号；不要用于代签或违反校纪校规的场景。

import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {createGateway} from './ai/gateway.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DATA_DIR = path.join(__dirname, 'data');
const STORE_PATH = path.join(DATA_DIR, 'store.json');
const KEY_PATH = path.join(DATA_DIR, 'cookie.key');
const TOKEN_PATH = path.join(DATA_DIR, 'admin.token');

const PORT = Number(process.env.PORT || 8788);
const HOST = process.env.HOST || '127.0.0.1';
const BASE = (process.env.YKT_BASE || 'https://www.yuketang.cn').replace(/\/+$/, '');
const CONCURRENCY = Math.max(1, Number(process.env.CONCURRENCY || 16));
const VERIFY_WINDOW_MS = Math.max(1000, Number(process.env.VERIFY_WINDOW_MS || 7000));
const FETCH_TIMEOUT_MS = Math.max(1000, Number(process.env.FETCH_TIMEOUT_MS || 6000));
const BODY_LIMIT = 1024 * 1024;

fs.mkdirSync(DATA_DIR, {recursive: true});

function readOrCreateKey() {
  if (process.env.COOKIE_KEY) {
    const key = Buffer.from(process.env.COOKIE_KEY, 'hex');
    if (key.length !== 32) throw new Error('COOKIE_KEY 必须是 64 位十六进制（32 字节）');
    return {key, created: false};
  }
  if (fs.existsSync(KEY_PATH)) return {key: fs.readFileSync(KEY_PATH), created: false};
  const key = crypto.randomBytes(32);
  fs.writeFileSync(KEY_PATH, key, {mode: 0o600});
  return {key, created: true};
}

function readOrCreateAdminToken() {
  if (process.env.ADMIN_TOKEN) return process.env.ADMIN_TOKEN;
  if (fs.existsSync(TOKEN_PATH)) return fs.readFileSync(TOKEN_PATH, 'utf8').trim();
  const token = crypto.randomBytes(18).toString('base64url');
  fs.writeFileSync(TOKEN_PATH, token, {mode: 0o600});
  return token;
}

const KEY_INFO = readOrCreateKey();
const KEY = KEY_INFO.key;
const ADMIN_TOKEN = readOrCreateAdminToken();
const TELEMETRY_DIR = path.join(DATA_DIR, 'telemetry');
const OTA_DIR = path.join(DATA_DIR, 'ota');
const TELEMETRY_CAP = 5 * 1024 * 1024 * 1024;
fs.mkdirSync(TELEMETRY_DIR, {recursive: true});
fs.mkdirSync(OTA_DIR, {recursive: true});

function encrypt(text) {
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', KEY, iv);
  const data = Buffer.concat([cipher.update(text, 'utf8'), cipher.final()]);
  return `v1:${iv.toString('base64')}:${cipher.getAuthTag().toString('base64')}:${data.toString('base64')}`;
}

function decrypt(blob) {
  const [version, ivB64, tagB64, dataB64] = String(blob || '').split(':');
  if (version !== 'v1') throw new Error('未知的 Cookie 加密格式');
  const decipher = crypto.createDecipheriv('aes-256-gcm', KEY, Buffer.from(ivB64, 'base64'));
  decipher.setAuthTag(Buffer.from(tagB64, 'base64'));
  return Buffer.concat([decipher.update(Buffer.from(dataB64, 'base64')), decipher.final()]).toString('utf8');
}

/** 解密失败（key 丢失/数据损坏）按「会话未知」处理，让上层走重新登记，而不是把内部错误抛给客户端。 */
function tryDecrypt(blob) {
  try {
    return decrypt(blob);
  } catch {
    return null;
  }
}

function loadStore() {
  if (!fs.existsSync(STORE_PATH)) return {users: {}};
  try {
    const parsed = JSON.parse(fs.readFileSync(STORE_PATH, 'utf8'));
    return {
      users: parsed.users || {},
      grants: parsed.grants || {},
      lessonGrants: parsed.lessonGrants || {},
      // 重置冷却要跨重启保留：否则每次部署都会重新开放互踢窗口。
      resetAt: parsed.resetAt || {},
    };
  } catch (e) {
    throw new Error(`读取 ${STORE_PATH} 失败：${e.message}`);
  }
}

const store = loadStore();

if (KEY_INFO.created && Object.keys(store.users).length > 0) {
  console.error(`[ykt-fanout] 致命错误：${KEY_PATH} 不存在，但 store.json 里已有 ${Object.keys(store.users).length} 个账号。`);
  console.error('[ykt-fanout] 新生成的密钥无法解密已有 cookieEnc，请先恢复原 cookie.key（或设置 COOKIE_KEY）再启动。');
  process.exit(1);
}

// 密钥存在但内容不对（例如 store 从备份恢复、COOKIE_KEY 换了值）时启动仍会「成功」，
// 这里主动试解一次，把问题在启动日志里说清楚，而不是等用户同步时才暴露。
{
  const users = Object.values(store.users);
  if (users.length > 0) {
    const broken = users.filter((user) => tryDecrypt(user.cookieEnc) === null);
    if (broken.length > 0) {
      console.warn(`[ykt-fanout] 警告：${broken.length}/${users.length} 个账号的 cookieEnc 无法解密。`);
      console.warn('[ykt-fanout] 多半是 cookie.key / COOKIE_KEY 与数据不匹配；这些账号会在下次同步时重新登记。');
    }
  }
}

function saveStore() {
  const tmp = `${STORE_PATH}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(store, null, 2), {mode: 0o600});
  fs.renameSync(tmp, STORE_PATH);
}

const gateway = createGateway({dataDir: DATA_DIR, store, saveStore});

function newClientToken() {
  return crypto.randomBytes(24).toString('base64url');
}

function sameToken(a, b) {
  const left = Buffer.from(String(a || ''));
  const right = Buffer.from(String(b || ''));
  return left.length === right.length && left.length > 0 && crypto.timingSafeEqual(left, right);
}

/** 一个账号可有多台设备，每台设备一个独立令牌。 */
function tokensOf(user) {
  const list = [];
  if (user && user.clientToken) list.push(String(user.clientToken));
  if (user && Array.isArray(user.clientTokens)) {
    for (const token of user.clientTokens) {
      if (token) list.push(String(token));
    }
  }
  return [...new Set(list)];
}

function addToken(user, token) {
  // 最多保留 10 台设备，超出后淘汰最早的令牌。
  const list = [...tokensOf(user), token].slice(-10);
  user.clientTokens = list;
  user.clientToken = list[0];
  return token;
}

function clientUser(req) {
  const token = String(req.headers['x-client-token'] || '');
  if (!token) return null;
  return Object.values(store.users)
      .find((u) => tokensOf(u).some((known) => sameToken(known, token))) || null;
}

function userView(user) {
  return {
    userId: user.userId,
    name: user.name || '',
    classroomIds: user.classroomIds || [],
    updatedAt: user.updatedAt,
  };
}

function parseCookie(cookie) {
  const parts = {};
  for (const piece of String(cookie || '').split(';')) {
    const name = piece.split('=', 1)[0].trim();
    if (name) parts[name] = piece.trim().slice(name.length + 1);
  }
  return parts;
}

/** 只比 sessionid：csrftoken 轮换不该被当成换了账号，避免每次同步都打一次上游校验。 */
function sameSession(left, right) {
  const a = parseCookie(left).sessionid;
  const b = parseCookie(right).sessionid;
  return Boolean(a) && a === b;
}

function headersForCookie(userId, cookie) {
  const parts = parseCookie(cookie);
  const headers = {
    'Content-Type': 'application/json',
    Accept: 'application/json',
    Cookie: cookie,
    'X-UID': String(userId),
    'x-client': 'app',
    xtbz: 'ykt',
    'User-Agent': 'Android',
    Referer: `${BASE}/`,
    'X-App-Flow': 'v3',
  };
  if (parts.csrftoken) headers['x-csrftoken'] = parts.csrftoken;
  return headers;
}

function appHeaders(user) {
  return headersForCookie(user.userId, decrypt(user.cookieEnc));
}

/**
 * 核实 Cookie 归属，返回 true / 'invalid'（会话失效）/ 'mismatch'（不是该账号）/ null（上游不可用）。
 */
async function verifyCookieOwner(userId, cookie) {
  try {
    const res = await fetch(BASE + '/api/v3/user/basic-info', {
      headers: headersForCookie(userId, cookie),
      signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
    });
    const body = await res.json();
    if (body.code !== 0) return 'invalid';
    const data = body.data || {};
    const owner = String(data.id ?? data.user_id ?? data.userId ?? '');
    if (owner === '') return 'invalid';
    return owner === String(userId) ? true : 'mismatch';
  } catch {
    return null;
  }
}

/** 把 verifyCookieOwner 的结果映射成对外错误；true 返回 null 表示可以继续。 */
function ownerError(owner) {
  if (owner === 'invalid') return {code: 403, msg: 'Cookie 已失效，请重新登录该账号'};
  if (owner === 'mismatch') return {code: 403, msg: 'Cookie 与 userId 不匹配'};
  if (owner === null) return {code: 502, msg: '无法连接雨课堂校验账号，请稍后重试'};
  return null;
}

async function postJson(user, path, payload) {
  const res = await fetch(BASE + path, {
    method: 'POST',
    headers: appHeaders(user),
    body: JSON.stringify(payload),
    signal: AbortSignal.timeout(FETCH_TIMEOUT_MS),
  });
  const text = await res.text();
  let body;
  try {
    body = JSON.parse(text);
  } catch {
    body = {code: res.status, msg: text.slice(0, 120)};
  }
  return {http: res.status, body};
}

/** 用账号自己的 Cookie 刷新进行中的课堂，返回课堂 ID 集合；失败返回 null。 */
async function refreshClassrooms(user, timeoutMs = FETCH_TIMEOUT_MS) {
  try {
    const res = await fetch(BASE + '/api/v3/classroom/on-lesson', {
      headers: appHeaders(user),
      signal: AbortSignal.timeout(timeoutMs),
    });
    const body = await res.json();
    if (body.code !== 0) return null;
    const data = body.data || {};
    const rows = data.onLessonClassrooms || data.on_lesson_classrooms || [];
    const ids = [];
    for (const row of rows) {
      if (row.lessonId) ids.push(String(row.lessonId));
      if (row.classroomId) ids.push(String(row.classroomId));
    }
    if (ids.length) {
      user.classroomIds = [...new Set([...(user.classroomIds || []), ...ids])].slice(-60);
      user.updatedAt = Date.now();
    }
    return new Set(ids);
  } catch (e) {
    console.warn(`[refresh] user=${user.userId} failed: ${e.message}`);
    return null;
  }
}

let refreshing = false;

async function refreshAllClassrooms() {
  // 60 秒一轮；账号多、网络慢时上一轮可能还没结束，重叠执行只会重复打雨课堂接口。
  if (refreshing) return;
  refreshing = true;
  try {
    let changed = false;
    for (const user of Object.values(store.users)) {
      const active = await refreshClassrooms(user);
      if (!active) continue;
      if (active.size) changed = true;
      // 课堂已从进行中列表消失：收回该用户在本课堂的 AI 权限
      const grant = gateway.grantOf(user.userId);
      if (grant && grant.lessonId && !active.has(String(grant.lessonId))) {
        gateway.revokeGrant(user.userId);
        changed = true;
      }
    }
    if (changed) saveStore();
  } finally {
    refreshing = false;
  }
}

async function verifyUser(user, qrContent) {  const {http, body} = await postJson(user, '/api/v3/app/qr-code/verify', {
    qrContent,
    qrTime: Date.now(),
  });
  const data = body.data || {};
  return {
    http,
    code: body.code,
    msg: body.msg,
    lessonId: data.lessonId,
    ticket: data.ticket,
    role: data.role,
  };
}

async function checkinUser(user, lessonId, ticket) {
  const {http, body} = await postJson(user, '/api/v3/lesson/checkin', {
    source: 21,
    lessonId,
    joinIfNotIn: true,
    ticket,
  });
  return {http, code: body.code, msg: body.msg};
}

async function runPool(items, limit, worker) {
  const queue = items.slice();
  const workers = Array.from({length: Math.min(limit, queue.length)}, async () => {
    while (queue.length) {
      const item = queue.shift();
      await worker(item);
    }
  });
  await Promise.all(workers);
}

const jobs = new Map();
// 每个用户最近一次云端代签结果（供 App 轮询）
const lastCheckins = new Map();

const JOB_TTL_MS = 60 * 60 * 1000;
const LAST_CHECKIN_TTL_MS = 6 * 60 * 60 * 1000;

// 任务与签到结果都只在内存里：不加清理的话，一学期下来会线性涨到 OOM。
setInterval(() => {
  const now = Date.now();
  for (const [id, job] of jobs) {
    const end = Number(job.finishedAt || job.createdAt || 0);
    if (end && now - end > JOB_TTL_MS) jobs.delete(id);
  }
  for (const [uid, last] of lastCheckins) {
    if (now - Number(last.at || 0) > LAST_CHECKIN_TTL_MS) lastCheckins.delete(uid);
  }
  for (const [uid, at] of Object.entries(store.resetAt || {})) {
    if (now - Number(at || 0) > 7 * 24 * 60 * 60 * 1000) delete store.resetAt[uid];
  }
}, 10 * 60 * 1000).unref();

/** 对外只暴露计数与扫码者自己的结果，绝不回传同课堂其他同学的姓名和 ID。 */
function jobView(job, viewerId) {
  const own = viewerId
      ? job.results.find((row) => String(row.userId) === String(viewerId))
      : null;
  return {
    id: job.id,
    classroomId: job.classroomId,
    status: job.status,
    total: job.total,
    verified: job.verified,
    ok: job.ok,
    skipped: job.skipped || 0,
    createdAt: job.createdAt,
    finishedAt: job.finishedAt,
    durationMs: job.durationMs,
    grant: job.grant || null,
    me: own ? {
      userId: own.userId,
      ok: Boolean(own.ok),
      stage: own.stage || '',
      lessonId: own.lessonId || '',
    } : null,
  };
}

function upsertUser(body) {
  const userId = String(body.userId || '').trim();
  const cookie = String(body.cookie || '').trim();
  if (!/^\d{1,24}$/.test(userId)) throw new Error('userId 必须是数字');
  if (!cookie.includes('sessionid=') || !cookie.includes('sid=')) {
    throw new Error('cookie 必须包含 sessionid 和 sid');
  }
  const incoming = (Array.isArray(body.classroomIds) ? body.classroomIds : [body.classroomIds])
      .filter(Boolean).map(String);
  const existing = store.users[userId];
  // 课堂池取并集：客户端可能拿着过期的课堂列表来同步（应用比课堂先打开、切换账号等），
  // 如果直接覆盖，会把服务端刚刷新出来的新课堂冲掉，fan-out 又只剩部分人。
  const merged = [...new Set([...(existing?.classroomIds || []).map(String), ...incoming])].slice(-60);
  // 同一账号允许多台设备各自持有独立令牌：保留已有令牌列表，新设备由调用方追加。
  const tokens = existing ? tokensOf(existing) : [];
  if (tokens.length === 0) tokens.push(newClientToken());
  store.users[userId] = {
    userId,
    name: String(body.name || existing?.name || ''),
    classroomIds: merged,
    clientToken: tokens[0],
    clientTokens: tokens,
    cookieEnc: encrypt(cookie),
    updatedAt: Date.now(),
  };
  saveStore();
  return store.users[userId];
}

function createJob(classroomId, qrContent, contributorId = '') {
  const id = crypto.randomUUID();
  const job = {
    id,
    classroomId,
    contributorId: contributorId ? String(contributorId) : '',
    createdAt: Date.now(),
    qrCapturedAt: Date.now(),
    status: 'running',
    total: 0,
    verified: 0,
    ok: 0,
    skipped: 0,
    results: [],
  };
  jobs.set(id, job);
  runJob(job, qrContent).catch((e) => {
    job.status = 'failed';
    job.error = String(e.message || e);
  });
  return job;
}

async function runJob(job, qrContent) {
  const hasRoom = (u) => (u.classroomIds || []).map(String).includes(String(job.classroomId));
  const deadline = job.qrCapturedAt + VERIFY_WINDOW_MS;
  const resultMap = new Map();
  const tickets = [];
  // 已经在本课堂签到成功的账号不再重复 verify，避免新二维码只服务剩余账号。
  const checkedIn = (u) => {
    const last = lastCheckins.get(String(u.userId));
    return Boolean(last && last.ok && String(last.classroomId) === String(job.classroomId)
        && Date.now() - Number(last.at || 0) < 6 * 60 * 60 * 1000);
  };

  const verifyOne = async (user) => {
    if (resultMap.has(String(user.userId))) return;
    if (checkedIn(user)) {
      job.skipped = Number(job.skipped || 0) + 1;
      return;
    }
    const result = {userId: user.userId, name: user.name || '', ok: false, stage: 'verify'};
    resultMap.set(String(user.userId), result);
    job.total = Number(job.total || 0) + 1;
    let v = null;
    let tries = 0;
    let networkError = '';
    while (tries < 3 && Date.now() < deadline) {
      tries++;
      try {
        v = await verifyUser(user, qrContent);
        if (v.code !== 51202) break;
      } catch (e) {
        v = null;
        networkError = String(e.message || e);
        break;
      }
      if (tries < 3) await new Promise((resolve) => setTimeout(resolve, 200));
    }
    result.verifyAttempts = tries;
    if (!v) {
      result.verifyCode = networkError ? 'NETWORK' : 'DEADLINE';
      result.verifyMsg = networkError || '超过 8 秒窗口，等待下一个二维码';
      result.stage = networkError ? 'verify' : 'expired';
      return;
    }
    result.verifyHttp = v.http;
    result.verifyCode = v.code;
    result.verifyMsg = v.msg;
    result.lessonId = v.lessonId;
    result.role = v.role;
    if (v.code === 0 && v.ticket && v.role !== undefined && v.role !== null && Number(v.role) !== 5) {
      // 教师等非学生角色（role!=5）不需要也不应该走学生签到：
      // 从 total 里剔除并计入 skipped，否则任务会一直停在 ok<total，扫码端被迫无限补扫。
      result.stage = 'skipped_role';
      result.checkinMsg = '非学生角色，跳过签到';
      job.total = Math.max(0, Number(job.total || 0) - 1);
      job.skipped = Number(job.skipped || 0) + 1;
      return;
    }
    if (v.code === 0 && v.ticket) {
      tickets.push({user, lessonId: v.lessonId, ticket: v.ticket});
    } else {
      if (v.code === 51203) result.stage = 'expired';
      else if (v.code === 50000 || v.http === 401) result.stage = 'cookie_expired';
    }
  };

  // 第一轮立刻验证「课堂池里已有本课堂」的账号，绝不等待补刷新：
  // 动态码只有约 8 秒，之前先刷新再 verify 会把窗口耗掉，导致先扫的那张只签到个别人。
  const initial = Object.values(store.users).filter(hasRoom);
  const firstPass = runPool(initial, CONCURRENCY, verifyOne);

  // 同时后台补刷新漏登记的账号（单账号最多 2.5 秒）；刷新完成且窗口还在，再补验一轮。
  const refreshPass = (async () => {
    const stale = Object.values(store.users).filter((u) => !hasRoom(u));
    if (!stale.length) return;
    await runPool(stale, CONCURRENCY, async (user) => {
      await refreshClassrooms(user, 2500);
    });
    saveStore();
    if (Date.now() >= deadline) return;
    const extra = Object.values(store.users)
        .filter((u) => hasRoom(u) && !resultMap.has(String(u.userId)));
    if (extra.length) {
      await runPool(extra, CONCURRENCY, verifyOne);
    }
  })();

  await Promise.all([firstPass, refreshPass]);

  await runPool(tickets, CONCURRENCY, async ({user, lessonId, ticket}) => {
    const result = resultMap.get(String(user.userId));
    if (!result) return;
    try {
      const c = await checkinUser(user, lessonId, ticket);
      result.checkinHttp = c.http;
      result.checkinCode = c.code;
      result.checkinMsg = c.msg;
      result.ok = c.code === 0;
      result.stage = result.ok ? 'done' : 'checkin';
    } catch (e) {
      result.checkinCode = 'NETWORK';
      result.checkinMsg = String(e.message || e);
      result.stage = 'checkin';
    }
  });

  job.results = [...resultMap.values()].sort((a, b) => String(a.userId).localeCompare(String(b.userId)));
  job.verified = job.results.filter((r) => r.verifyCode === 0).length;
  job.ok = job.results.filter((r) => r.ok).length;
  job.status = 'done';
  job.finishedAt = Date.now();
  job.durationMs = job.finishedAt - job.createdAt;
  for (const result of job.results) {
    lastCheckins.set(String(result.userId), {
      classroomId: job.classroomId,
      lessonId: result.lessonId || '',
      ok: Boolean(result.ok),
      stage: result.stage || '',
      at: job.finishedAt,
    });
  }
  console.log(`[job ${job.id}] class=${job.classroomId} total=${job.total} skipped=${job.skipped || 0} verified=${job.verified} ok=${job.ok} ${job.durationMs}ms`);

  if (job.contributorId) {
    const mine = job.results.find((r) => String(r.userId) === job.contributorId);
    if (mine?.ok) {
      const result = gateway.issueGrant(job.contributorId, {
        classroomId: job.classroomId,
        lessonId: mine.lessonId,
        source: 'qr',
      });
      job.grant = result.granted
          ? {granted: true, until: result.grant.until, lessonId: result.grant.lessonId}
          : {granted: false, reason: result.reason || 'unknown'};
    } else {
      // 扫码者本人在更早一轮就已经签到时会被跳过，这里仍按其最近一次成功记录补发权限。
      const last = lastCheckins.get(String(job.contributorId));
      if (last?.ok && String(last.classroomId) === String(job.classroomId)) {
        job.grant = {granted: true, lessonId: last.lessonId || ''};
      } else {
        job.grant = {granted: false, reason: 'contributor_checkin_failed'};
      }
    }
  }
}

let telemetryBytes = 0;
for (const name of fs.readdirSync(TELEMETRY_DIR)) {
  try {
    telemetryBytes += fs.statSync(path.join(TELEMETRY_DIR, name)).size;
  } catch {
    // 忽略统计失败的旧文件
  }
}

function trimText(value, limit) {
  return String(value == null ? '' : value).slice(0, limit);
}

function pruneTelemetry() {
  const files = fs.readdirSync(TELEMETRY_DIR).filter((n) => n.endsWith('.jsonl')).sort();
  while (telemetryBytes > TELEMETRY_CAP * 0.8 && files.length) {
    const name = files.shift();
    const full = path.join(TELEMETRY_DIR, name);
    try {
      telemetryBytes -= fs.statSync(full).size;
      fs.unlinkSync(full);
    } catch {
      // 文件被并发删除时忽略
    }
  }
}

function appendTelemetry(events) {
  const day = new Date().toISOString().slice(0, 10);
  const file = path.join(TELEMETRY_DIR, `${day}.jsonl`);
  const lines = [];
  for (const item of events.slice(0, 50)) {
    const event = item && typeof item === 'object' ? item : {message: String(item)};
    lines.push(JSON.stringify({
      at: Number(event.at) || Date.now(),
      level: trimText(event.level || 'info', 16),
      event: trimText(event.event || '', 64),
      message: trimText(event.message || '', 2000),
      stack: trimText(event.stack || '', 8000),
      device: trimText(event.device || '', 120),
      appVersion: trimText(event.appVersion || '', 32),
      userId: trimText(event.userId || '', 24),
    }));
  }
  if (!lines.length) return 0;
  const chunk = `${lines.join('\n')}\n`;
  fs.appendFileSync(file, chunk);
  telemetryBytes += Buffer.byteLength(chunk);
  if (telemetryBytes > TELEMETRY_CAP * 0.95) pruneTelemetry();
  return lines.length;
}

function telemetrySummary() {
  const files = fs.readdirSync(TELEMETRY_DIR).filter((n) => n.endsWith('.jsonl')).sort();
  let total = 0;
  let errors = 0;
  const recent = [];
  for (const name of files.slice(-3)) {
    const lines = fs.readFileSync(path.join(TELEMETRY_DIR, name), 'utf8').split('\n').filter(Boolean);
    total += lines.length;
    for (const line of lines) {
      try {
        const event = JSON.parse(line);
        if (event.level === 'error') {
          errors += 1;
          if (recent.length < 20) recent.push(event);
        }
      } catch {
        // 跳过损坏行
      }
    }
  }
  return {files: files.length, bytes: telemetryBytes, cap: TELEMETRY_CAP, totalLast3Days: total, errorsRecent: errors, recent};
}

function readOtaManifest() {
  try {
    return JSON.parse(fs.readFileSync(path.join(OTA_DIR, 'manifest.json'), 'utf8'));
  } catch {
    return {versionCode: 0, versionName: '', apk: '', changelog: '', force: false};
  }
}

const telemetryHits = new Map();
function telemetryAllowed(ip) {
  const now = Date.now();
  const bucket = telemetryHits.get(ip) || {at: 0, count: 0};
  if (now - bucket.at > 60_000) {
    bucket.at = now;
    bucket.count = 0;
  }
  bucket.count += 1;
  telemetryHits.set(ip, bucket);
  return bucket.count <= 30;
}

const qrHits = new Map();
/** 扫码触发 fan-out 的限流：每用户/IP 每分钟 20 次，够正常补扫，挡得住脚本刷。 */
function qrAllowed(key) {
  const now = Date.now();
  const bucket = qrHits.get(key) || {at: 0, count: 0};
  if (now - bucket.at > 60_000) {
    bucket.at = now;
    bucket.count = 0;
  }
  bucket.count += 1;
  qrHits.set(key, bucket);
  if (qrHits.size > 5000) {
    for (const [k, v] of qrHits) {
      if (now - v.at > 60_000) qrHits.delete(k);
    }
  }
  return bucket.count <= 20;
}

// 只有显式信任反代时才读 X-Forwarded-For：否则客户端可伪造该头绕过限流。
const TRUST_PROXY = process.env.TRUST_PROXY === '1';

function clientIp(req) {
  if (TRUST_PROXY) {
    const forwarded = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim();
    if (forwarded) return forwarded;
  }
  return String(req.socket.remoteAddress || '');
}

const resetHits = new Map();
function resetAllowed(ip) {
  const now = Date.now();
  const bucket = resetHits.get(ip) || {at: 0, count: 0};
  if (now - bucket.at > 60_000) {
    bucket.at = now;
    bucket.count = 0;
  }
  bucket.count += 1;
  resetHits.set(ip, bucket);
  if (resetHits.size > 5000) {
    for (const [k, v] of resetHits) {
      if (now - v.at > 60_000) resetHits.delete(k);
    }
  }
  return bucket.count <= 5;
}

function json(res, status, body) {
  const raw = JSON.stringify(body);
  res.writeHead(status, {'Content-Type': 'application/json; charset=utf-8', 'Content-Length': Buffer.byteLength(raw)});
  res.end(raw);
}

function authorized(req) {
  // 只接受请求头里的口令：?token= 会进代理/访问日志，且比较必须恒定时间。
  const header = String(req.headers['x-admin-token'] || '');
  return sameToken(header, ADMIN_TOKEN);
}

async function readJson(req) {
  let size = 0;
  const chunks = [];
  for await (const chunk of req) {
    size += chunk.length;
    if (size > BODY_LIMIT) throw new Error('请求体过大');
    chunks.push(chunk);
  }
  if (!chunks.length) return {};
  return JSON.parse(Buffer.concat(chunks).toString('utf8'));
}

function isDynamicQr(value) {
  try {
    const url = new URL(String(value));
    return /(^|\.)yuketang\.cn$/.test(url.hostname) &&
        url.pathname.includes('/api/v3/lesson/check-in/dynamic-qr-code');
  } catch {
    return false;
  }
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  try {
    if (req.method === 'GET' && url.pathname === '/health') {
      return json(res, 200, {
        ok: true,
        users: Object.keys(store.users).length,
        jobs: jobs.size,
        ai: gateway.queueView(),
      });
    }

    if (req.method === 'POST' && url.pathname === '/api/telemetry') {
      if (!telemetryAllowed(req.socket.remoteAddress || '')) {
        return json(res, 429, {code: 429, msg: 'too many requests'});
      }
      const body = await readJson(req);
      const events = Array.isArray(body.events) ? body.events : [body];
      return json(res, 200, {code: 0, accepted: appendTelemetry(events)});
    }

    if (req.method === 'GET' && url.pathname === '/api/ota/latest') {
      return json(res, 200, {code: 0, ota: readOtaManifest()});
    }

    if (req.method === 'GET' && url.pathname.startsWith('/api/ota/file/')) {
      const name = decodeURIComponent(url.pathname.slice('/api/ota/file/'.length));
      if (!/^[\w.-]{1,80}\.apk$/.test(name)) return json(res, 400, {code: 400, msg: 'bad name'});
      const file = path.join(OTA_DIR, name);
      if (!fs.existsSync(file)) return json(res, 404, {code: 404, msg: 'not found'});
      const stat = fs.statSync(file);
      res.writeHead(200, {
        'Content-Type': 'application/vnd.android.package-archive',
        'Content-Length': stat.size,
        'Content-Disposition': `attachment; filename="${name}"`,
      });
      fs.createReadStream(file).pipe(res);
      return;
    }

    if (req.method === 'POST' && url.pathname === '/api/users/self-register') {
      const body = await readJson(req);
      const userId = String(body.userId || '').trim();
      if (!/^\d{1,24}$/.test(userId)) {
        return json(res, 400, {code: 400, msg: 'userId 必须是数字'});
      }
      const existing = store.users[userId];
      const cookie = String(body.cookie || '').trim();
      try {
        const headerToken = String(req.headers['x-client-token'] || '');
        const knownDevice = existing
            ? tokensOf(existing).some((known) => sameToken(known, headerToken))
            : false;
        // 同一账号允许多台设备：新设备只要 Cookie 归属核验通过，就追加一枚独立令牌。
        let needOwnerCheck = !knownDevice;
        if (knownDevice) {
          // 已授权设备换 Cookie 时才额外核验，避免拿到令牌把会话换成别人。
          const storedCookie = tryDecrypt(existing.cookieEnc);
          needOwnerCheck = !storedCookie || !sameSession(storedCookie, cookie);
        }
        if (needOwnerCheck) {
          const owner = await verifyCookieOwner(userId, cookie);
          const error = ownerError(owner);
          if (error) return json(res, error.code, {code: error.code, msg: error.msg});
        }
        const user = upsertUser(body);
        let token = headerToken;
        if (existing && !knownDevice) {
          // 新设备拿到自己的令牌，不影响其他已登录设备。
          token = addToken(user, newClientToken());
          saveStore();
        }
        if (!token) token = user.clientToken;
        return json(res, 200, {
          code: 0,
          msg: 'OK',
          user: userView(user),
          clientToken: token,
        });
      } catch (e) {
        // 内部错误只进日志，对外统一文案，避免把加密实现细节回给客户端。
        console.error('[self-register] failed:', e);
        const message = String(e.message || '');
        const safe = message === 'cookie 必须包含 sessionid 和 sid' ? message : '请求无效';
        return json(res, 400, {code: 400, msg: safe});
      }
    }

    if (req.method === 'POST' && url.pathname === '/api/users/reset') {
      const body = await readJson(req);
      const userId = String(body.userId || '').trim();
      if (!/^\d{1,24}$/.test(userId)) {
        return json(res, 400, {code: 400, msg: 'userId 必须是数字'});
      }
      const existing = store.users[userId];
      if (!existing) return json(res, 404, {code: 404, msg: 'user not found'});
      if (!resetAllowed(clientIp(req))) {
        return json(res, 429, {code: 429, msg: '重置过于频繁，请稍后再试'});
      }
      // 同一账号 10 分钟只能重置一次（检查放在最前面，冷却期内不再打上游）。
      if (Date.now() - (store.resetAt[userId] || 0) < 10 * 60 * 1000) {
        return json(res, 429, {code: 429, msg: '该账号刚重置过，请稍后再试'});
      }
      const cookie = String(body.cookie || '').trim();
      if (!cookie.includes('sessionid=') || !cookie.includes('sid=')) {
        return json(res, 400, {code: 400, msg: 'cookie 必须包含 sessionid 和 sid'});
      }
      const owner = await verifyCookieOwner(userId, cookie);
      const error = ownerError(owner);
      if (error) return json(res, error.code, {code: error.code, msg: error.msg});
      // 设备重装丢失令牌时的恢复路径：追加一枚新令牌，不踢掉其他已登录设备。
      const token = addToken(existing, newClientToken());
      store.resetAt[userId] = Date.now();
      console.log(`[reset] user=${userId} ip=${clientIp(req)} at=${new Date().toISOString()}`);
      existing.cookieEnc = encrypt(cookie);
      existing.updatedAt = Date.now();
      saveStore();
      return json(res, 200, {code: 0, msg: 'OK', clientToken: token});
    }

    const isAdmin = authorized(req);
    const client = isAdmin ? null : clientUser(req);
    // 未注册设备也要能发起 fan-out 并轮询任务号：这两个接口按课堂池派发，不依赖扫码者身份。
    const anonymousAllowed =
        (req.method === 'POST' && url.pathname === '/api/qr') ||
        (req.method === 'GET' && url.pathname.startsWith('/api/jobs/'));
    if (!isAdmin && !client && !anonymousAllowed) {
      return json(res, 401, {code: 401, msg: 'invalid admin token or X-Client-Token'});
    }

    if (req.method === 'POST' && url.pathname === '/api/users/register') {
      if (!isAdmin) return json(res, 403, {code: 403, msg: '需要管理员口令'});
      const body = await readJson(req);
      try {
        const user = upsertUser(body);
        return json(res, 200, {code: 0, msg: 'OK', user: userView(user), clientToken: user.clientToken});
      } catch (e) {
        return json(res, 400, {code: 400, msg: String(e.message || e)});
      }
    }

    if (req.method === 'POST' && url.pathname === '/api/me/prefs') {
      if (!client) return json(res, 403, {code: 403, msg: '需要 X-Client-Token'});
      const body = await readJson(req);
      const user = store.users[client.userId];
      user.prefs = {...(user.prefs || {})};
      if (typeof body.autoAnswer === 'boolean') user.prefs.autoAnswer = body.autoAnswer;
      user.updatedAt = Date.now();
      saveStore();
      return json(res, 200, {code: 0, prefs: user.prefs});
    }

    if (req.method === 'GET' && url.pathname === '/api/me/ai') {
      if (!client) return json(res, 403, {code: 403, msg: '需要 X-Client-Token'});
      const grant = gateway.hasGrant(client.userId);
      return json(res, 200, {
        code: 0,
        granted: Boolean(grant),
        persistent: Boolean(grant && grant.source === 'persistent'),
        until: grant && Number.isFinite(grant.until) ? grant.until : 0,
        issuedAt: grant ? (grant.issuedAt || 0) : 0,
        source: grant ? (grant.source || '') : '',
        lessonId: grant ? (grant.lessonId || '') : '',
      });
    }

    // 课堂结束：收回该课堂所有扫码用户的 AI 权限
    if (req.method === 'POST' && url.pathname === '/api/lessons/end') {
      if (!client) return json(res, 403, {code: 403, msg: '需要 X-Client-Token'});
      const body = await readJson(req);
      const lessonId = String(body.lessonId || '').trim();
      if (!/^\d{1,24}$/.test(lessonId)) return json(res, 400, {code: 400, msg: 'lessonId 无效'});
      const grant = gateway.hasGrant(client.userId);
      const allowed = Boolean(grant) && (grant.source === 'persistent' || grant.source === 'open'
        || (grant.lessonId && String(grant.lessonId) === lessonId));
      if (!allowed) {
        return json(res, 403, {code: 403, msg: '只有本课堂扫码用户可上报下课'});
      }
      const revoked = gateway.revokeLessonGrants(lessonId);
      return json(res, 200, {code: 0, revoked});
    }

    // 撤回共享：删除云端会话、课堂池与 AI 权限
    if (req.method === 'POST' && url.pathname === '/api/me/revoke') {
      if (!client) return json(res, 403, {code: 403, msg: '需要 X-Client-Token'});
      const uid = String(client.userId);
      delete store.users[uid];
      lastCheckins.delete(uid);
      gateway.revokeGrant(uid);
      saveStore();
      return json(res, 200, {code: 0, msg: 'OK'});
    }

    if (req.method === 'GET' && url.pathname === '/api/me/checkin') {
      if (!client) return json(res, 403, {code: 403, msg: '需要 X-Client-Token'});
      return json(res, 200, {
        code: 0,
        checkin: lastCheckins.get(String(client.userId)) || null,
      });
    }

    if (req.method === 'POST' && url.pathname === '/api/me/classrooms') {
      if (!client) return json(res, 403, {code: 403, msg: '需要 X-Client-Token'});
      const body = await readJson(req);
      const incoming = (Array.isArray(body.classroomIds) ? body.classroomIds : [body.classroomIds])
          .filter(Boolean).map(String);
      const user = store.users[client.userId];
      user.classroomIds = [...new Set([...(user.classroomIds || []), ...incoming])].slice(-60);
      user.updatedAt = Date.now();
      saveStore();
      return json(res, 200, {code: 0, classroomIds: user.classroomIds});
    }

    if (req.method === 'GET' && url.pathname === '/api/telemetry/summary') {
      if (!isAdmin) return json(res, 403, {code: 403, msg: '需要管理员口令'});
      return json(res, 200, {code: 0, ...telemetrySummary()});
    }

    if (req.method === 'POST' && url.pathname === '/api/ota/manifest') {
      if (!isAdmin) return json(res, 403, {code: 403, msg: '需要管理员口令'});
      const body = await readJson(req);
      fs.writeFileSync(path.join(OTA_DIR, 'manifest.json'), JSON.stringify(body, null, 2));
      return json(res, 200, {code: 0, ota: readOtaManifest()});
    }

    // 分块 HTTP 上传 APK：offset 必须等于服务器现有大小，便于断线续传。
    if (req.method === 'POST' && url.pathname === '/api/ota/upload') {
      if (!isAdmin) return json(res, 403, {code: 403, msg: '需要管理员口令'});
      const name = String(url.searchParams.get('name') || '');
      if (!/^[\w.-]{1,80}\.apk$/.test(name)) return json(res, 400, {code: 400, msg: 'bad name'});
      const MAX = 80 * 1024 * 1024;
      const total = Number(url.searchParams.get('total') || 0);
      const offset = Number(url.searchParams.get('offset') || 0);
      if (!Number.isFinite(offset) || offset < 0 || offset > MAX) {
        return json(res, 400, {code: 400, msg: 'bad offset'});
      }
      const file = path.join(OTA_DIR, name);
      if (offset === 0) fs.writeFileSync(file, Buffer.alloc(0));
      const current = fs.existsSync(file) ? fs.statSync(file).size : 0;
      if (current !== offset) return json(res, 409, {code: 409, msg: `offset mismatch: ${current}`});
      let received = 0;
      const stream = fs.createWriteStream(file, {flags: 'a'});
      try {
        for await (const chunk of req) {
          received += chunk.length;
          if (current + received > MAX) throw new Error('文件过大');
          if (!stream.write(chunk)) await new Promise((resolve) => stream.once('drain', resolve));
        }
        await new Promise((resolve, reject) => stream.end((err) => (err ? reject(err) : resolve())));
      } catch (e) {
        stream.destroy();
        return json(res, 413, {code: 413, msg: String(e.message || e)});
      }
      const size = fs.statSync(file).size;
      return json(res, 200, {code: 0, size, complete: !total || size === total});
    }

    if (req.method === 'GET' && url.pathname === '/api/users') {
      if (!isAdmin) return json(res, 403, {code: 403, msg: '需要管理员口令'});
      return json(res, 200, {code: 0, users: Object.values(store.users).map(userView)});
    }

    if (req.method === 'DELETE' && url.pathname.startsWith('/api/users/')) {
      if (!isAdmin) return json(res, 403, {code: 403, msg: '需要管理员口令'});
      const userId = decodeURIComponent(url.pathname.slice('/api/users/'.length));
      if (!store.users[userId]) return json(res, 404, {code: 404, msg: 'user not found'});
      delete store.users[userId];
      gateway.revokeGrant(userId);
      saveStore();
      return json(res, 200, {code: 0, msg: 'OK'});
    }

    if (req.method === 'POST' && url.pathname === '/api/qr') {
      const body = await readJson(req);
      const classroomId = String(body.classroomId || '').trim();
      const qrContent = String(body.qrContent || '').trim();
      if (!classroomId) return json(res, 400, {code: 400, msg: '缺少 classroomId'});
      if (!isDynamicQr(qrContent)) {
        return json(res, 400, {code: 400, msg: 'qrContent 必须是雨课堂动态签到 URL'});
      }
      const ip = clientIp(req);
      if (!qrAllowed(`${client ? client.userId : 'anon'}|${ip}`)) {
        return json(res, 429, {code: 429, msg: '扫码请求过于频繁，请稍后再试'});
      }
      // 同一课堂同时只跑一个任务：避免连点/补扫把全班账号重复打到雨课堂。
      for (const running of jobs.values()) {
        if (running.status === 'running' && String(running.classroomId) === classroomId
            && Date.now() - running.createdAt < 3000) {
          return json(res, 429, {code: 429, msg: '本课堂已有进行中的签到任务，请稍后重试'});
        }
      }
      // 未注册设备可以触发 fan-out，但不能冒名指定 contributor（会影响 AI 授权归属）。
      const contributorId = client ? client.userId : '';
      const job = createJob(classroomId, qrContent, contributorId);
      return json(res, 200, {code: 0, jobId: job.id, total: job.total, contributorId: job.contributorId});
    }

    if (req.method === 'GET' && url.pathname.startsWith('/api/jobs/')) {
      const id = decodeURIComponent(url.pathname.slice('/api/jobs/'.length));
      const job = jobs.get(id);
      if (!job) return json(res, 404, {code: 404, msg: 'job not found'});
      if (!isAdmin && client && String(job.contributorId) !== String(client.userId)) {
        return json(res, 403, {code: 403, msg: '只能查看自己发布的任务'});
      }
      return json(res, 200, {code: 0, job: isAdmin ? job : jobView(job, client ? client.userId : '')});
    }

    if (await gateway.handleHttp(req, res, {url, userId: client?.userId, isAdmin, readJson})) return;

    return json(res, 404, {code: 404, msg: 'not found'});
  } catch (e) {
    console.error('[request] failed:', e);
    return json(res, 500, {code: 500, msg: '服务器错误'});
  }
});

server.listen(PORT, HOST, () => {
  console.log(`[ykt-fanout] listening http://${HOST}:${PORT}`);
  console.log(`[ykt-fanout] admin token: ${process.env.ADMIN_TOKEN ? 'from env' : TOKEN_PATH}`);
  console.log(`[ykt-fanout] cookie key: ${process.env.COOKIE_KEY ? 'from env' : KEY_PATH}`);
  console.log(`[ykt-fanout] users=${Object.keys(store.users).length} concurrency=${CONCURRENCY} window=${VERIFY_WINDOW_MS}ms`);
  setTimeout(() => {
    refreshAllClassrooms().catch(() => {});
  }, 8000);
  setInterval(() => {
    refreshAllClassrooms().catch(() => {});
  }, 60 * 1000).unref();
});
