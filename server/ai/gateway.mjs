// AI Gateway：授权（grant）、并发队列、SSE、结构化推荐、SearXNG 检索注入。
//
// 设计要点：
//   - 每次扫码都会触发全班代签，因此每个成功扫码入课的同学都可获得 grant；
//     grant 与 lessonId 绑定，有效期内可反复使用。
//   - 没有 grant 的用户走本地自配 API Key（客户端直连），不经过本服务。
//   - 单卡天垓100（32 GiB）默认只放 2 路并发，其余排队；每用户最小调用间隔防刷。
//   - answer 模式返回严格 JSON（推荐选项 + 理由 + 讲解），chat 模式流式输出。
//   - 检索由网关自己做（SearXNG JSON API），结果作为参考资料注入 prompt，
//     不依赖模型的 tool calling（CoreX 上的老 vLLM 不可靠）。

import crypto from 'node:crypto';
import {createProvider} from './provider.mjs';
import {createSearch} from './search.mjs';

const DEFAULT_TTL_MS = 3 * 60 * 60 * 1000;
const MAX_QUESTION = 4000;
const MAX_MESSAGES = 24;
const MAX_CONTENT = 8000;

function httpError(status, code, msg, extra = {}) {
  const err = new Error(msg);
  err.status = status;
  err.code = code;
  Object.assign(err, extra);
  return err;
}

function clamp(value, min, max, fallback) {
  const num = Number(value);
  if (!Number.isFinite(num)) return fallback;
  return Math.min(max, Math.max(min, num));
}

function stripFence(text) {
  return String(text || '').replace(/^```(?:json)?\s*/i, '').replace(/```\s*$/i, '').trim();
}

function letterAt(index) {
  return String.fromCharCode(65 + index);
}

function parseAnswer(raw, optionCount) {
  const text = stripFence(raw);
  let data = null;
  const start = text.indexOf('{');
  const end = text.lastIndexOf('}');
  if (start >= 0 && end > start) {
    try {
      data = JSON.parse(text.slice(start, end + 1));
    } catch {
      data = null;
    }
  }
  const valid = (letter) => {
    const value = String(letter || '').trim().toUpperCase();
    if (!/^[A-H]$/.test(value)) return '';
    if (optionCount > 0 && value.charCodeAt(0) - 65 >= optionCount) return '';
    return value;
  };
  if (data) {
    const choice = valid(data.choice);
    const alternatives = (Array.isArray(data.alternatives) ? data.alternatives : [])
        .map(valid).filter((v) => v && v !== choice).slice(0, 2);
    return {
      choice,
      alternatives,
      confidence: clamp(data.confidence, 0, 1, 0),
      reason: String(data.reason || '').slice(0, 200),
      explain: String(data.explain || '').slice(0, 1200),
      raw: text.slice(0, 2000),
    };
  }
  const match = text.match(/答案\s*[:：]?\s*([A-H])/i) || text.match(/选\s*([A-H])\b/);
  return {
    choice: valid(match?.[1]),
    alternatives: [],
    confidence: 0,
    reason: '模型未按 JSON 输出，已从文本中提取',
    explain: text.slice(0, 1200),
    raw: text.slice(0, 2000),
  };
}

function citationBlock(citations) {
  if (!citations.length) return '';
  const lines = citations.map((c, i) => `${i + 1}. ${c.title}（${c.url}）${c.snippet ? ` — ${c.snippet}` : ''}`);
  return `\n参考资料（来自自建检索，如采用请在回答中自然提及来源标题）：\n${lines.join('\n')}`;
}

export function createGateway({dataDir, store, saveStore, log = console.log}) {
  const provider = createProvider({dataDir, log});
  const search = createSearch({log});
  const ttlMs = Math.max(60_000, Number(process.env.AI_GRANT_TTL_MS || DEFAULT_TTL_MS));
  const concurrency = Math.max(1, Number(process.env.AI_CONCURRENCY || 2));
  const queueMax = Math.max(1, Number(process.env.AI_QUEUE_MAX || 24));
  const minInterval = Math.max(0, Number(process.env.AI_MIN_INTERVAL_MS || 1500));
  const open = process.env.AI_OPEN === '1';
  // 常驻 AI 权限白名单：默认留空，所有人需扫码入课获得本节课权限；
  // 需要常驻权限就把 userId 写进环境变量 AI_PERSISTENT_USERS，逗号分隔
  const persistentUsers = new Set(
    String(process.env.AI_PERSISTENT_USERS || '')
      .split(',').map((id) => id.trim()).filter(Boolean));

  store.grants = store.grants || {};
  store.lessonGrants = store.lessonGrants || {};

  let active = 0;
  const waiting = [];
  const lastCallAt = new Map();
  const stats = {requests: 0, errors: 0, rejected: 0};

  function pump() {
    while (active < concurrency && waiting.length) {
      const entry = waiting.shift();
      if (entry.done) continue;
      entry.done = true;
      active += 1;
      entry.resolve(() => {
        active -= 1;
        pump();
      });
    }
  }

  function acquire(signal) {
    if (active < concurrency) {
      active += 1;
      return Promise.resolve(() => {
        active -= 1;
        pump();
      });
    }
    if (waiting.length >= queueMax) {
      return Promise.reject(httpError(429, 'QUEUE_FULL', 'AI 队列已满，请稍后再试'));
    }
    return new Promise((resolve, reject) => {
      const entry = {done: false, resolve, reject};
      entry.onAbort = () => {
        if (entry.done) return;
        entry.done = true;
        const idx = waiting.indexOf(entry);
        if (idx >= 0) waiting.splice(idx, 1);
        reject(httpError(499, 'ABORTED', '客户端已断开'));
      };
      if (signal) signal.addEventListener('abort', entry.onAbort, {once: true});
      waiting.push(entry);
    });
  }

  function grantOf(userId) {
    const grant = store.grants[String(userId)];
    if (!grant) return null;
    if (grant.until <= Date.now()) {
      delete store.grants[String(userId)];
      if (grant.lessonId && store.lessonGrants[grant.lessonId] === String(userId)) {
        delete store.lessonGrants[grant.lessonId];
      }
      saveStore();
      return null;
    }
    return grant;
  }

  function issueGrant(userId, {classroomId = '', lessonId = '', source = '', ttl} = {}) {
    const id = String(userId);
    const lesson = String(lessonId || '');
    const until = Date.now() + Math.max(60_000, Number(ttl || ttlMs));
    const grant = {userId: id, classroomId: String(classroomId || ''), lessonId: lesson, source, until, issuedAt: Date.now()};
    store.grants[id] = grant;
    if (lesson) store.lessonGrants[lesson] = id;
    saveStore();
    log(`[ai] grant user=${id} lesson=${lesson || '-'} ttl=${Math.round((until - Date.now()) / 60000)}min source=${source || '-'}`);
    return {granted: true, grant};
  }

  function revokeGrant(userId) {
    const id = String(userId);
    const grant = store.grants[id];
    delete store.grants[id];
    if (grant?.lessonId && store.lessonGrants[grant.lessonId] === id) {
      delete store.lessonGrants[grant.lessonId];
    }
    saveStore();
    return Boolean(grant);
  }

  /** 下课：收回该课堂所有扫码用户的 grant。 */
  function revokeLessonGrants(lessonId) {
    const target = String(lessonId);
    let revoked = 0;
    for (const [uid, grant] of Object.entries(store.grants)) {
      if (String(grant.lessonId || '') === target) {
        delete store.grants[uid];
        revoked += 1;
      }
    }
    if (store.lessonGrants[target]) delete store.lessonGrants[target];
    if (revoked) {
      saveStore();
      log(`[ai] revoke lesson=${target} users=${revoked}`);
    }
    return revoked;
  }

  function queueView() {
    const grants = Object.values(store.grants).filter((g) => g.until > Date.now());
    return {concurrency, active, waiting: waiting.filter((w) => !w.done).length, queueMax, grants: grants.length};
  }

  function guardRate(userId) {
    const id = String(userId);
    const now = Date.now();
    const last = lastCallAt.get(id) || 0;
    if (now - last < minInterval) {
      throw httpError(429, 'TOO_FAST', `调用过于频繁，请 ${Math.ceil((minInterval - (now - last)) / 1000)} 秒后再试`, {
        retryAfterMs: minInterval - (now - last),
      });
    }
    lastCallAt.set(id, now);
  }

  /** 当前账号是否拥有 AI 权限（常驻白名单、开放模式或本节课扫码 grant）。 */
  function hasGrant(userId) {
    const id = String(userId);
    if (open) return {userId: id, until: Infinity, source: 'open'};
    if (persistentUsers.has(id)) {
      return {userId: id, until: Infinity, source: 'persistent', lessonId: ''};
    }
    return grantOf(id);
  }

  function requireGrant(userId, lessonId) {
    const grant = hasGrant(userId);
    if (!grant) {
      throw httpError(403, 'NO_GRANT', '需要先在当前课堂扫码签到，或在客户端配置自己的 API Key');
    }
    if (grant.source !== 'open' && grant.source !== 'persistent' && grant.lessonId) {
      if (!lessonId) {
        throw httpError(400, 'LESSON_REQUIRED', '缺少 lessonId，无法校验本节课 AI 权限');
      }
      if (String(grant.lessonId) !== String(lessonId)) {
        throw httpError(403, 'LESSON_MISMATCH', 'AI 权限仅限扫码签到的课堂使用');
      }
    }
    return grant;
  }

  async function collectCitations(body, signal) {
    const useSearch = body.search === true || body.search === 'true';
    const question = String(body.question || body.messages?.findLast?.((m) => m.role === 'user')?.content || '').slice(0, 400);
    if (!useSearch || !search.enabled || !question) return [];
    try {
      const {results} = await search.query(question, {signal});
      return results;
    } catch (e) {
      log(`[ai] search 失败：${e.message}`);
      return [];
    }
  }

  function buildAnswerMessages(body, citations) {
    const question = String(body.question || '').slice(0, MAX_QUESTION).trim();
    if (!question) throw httpError(400, 'BAD_REQUEST', '缺少 question');
    const options = (Array.isArray(body.options) ? body.options : [])
        .map((o) => String(o).slice(0, 300))
        .slice(0, 8);
    const course = String(body.course || '').slice(0, 100);
    const optionLines = options.map((o, i) => `${letterAt(i)}. ${o}`).join('\n') || '（无选项，请直接给出结论）';
    const system = [
      '你是雨课堂课堂助手，帮助一名学生在课堂上理解并作答。',
      '只输出一个 JSON 对象，不要 markdown 代码块，不要任何额外文字。',
      '字段：choice（单个大写选项字母；无法判断时为空字符串）、alternatives（次选字母数组，可为空）、',
      'confidence（0-1 小数）、reason（不超过 60 字）、explain（不超过 200 字，讲清关键推理）。',
      '不要编造题干中不存在的条件；不确定就把 confidence 压低。',
    ].join('');
    const user = [
      course ? `课程：${course}` : '',
      `题目：\n${question}`,
      `选项：\n${optionLines}`,
      citationBlock(citations),
    ].filter(Boolean).join('\n\n');
    return [{role: 'system', content: system}, {role: 'user', content: user}];
  }

  function buildChatMessages(body, citations) {
    const incoming = Array.isArray(body.messages) ? body.messages : [];
    if (!incoming.length && body.question) incoming.push({role: 'user', content: String(body.question)});
    if (!incoming.length) throw httpError(400, 'BAD_REQUEST', '缺少 messages 或 question');
    const trimmed = incoming.slice(-MAX_MESSAGES).map((m) => ({
      role: ['system', 'assistant', 'user'].includes(m?.role) ? m.role : 'user',
      content: String(m?.content || '').slice(0, MAX_CONTENT),
    })).filter((m) => m.content);
    const system = [
      '你是雨课堂课堂助手，用中文简洁作答，先给结论再给关键推理。',
      '不确定时明确说明不确定，不要编造事实。',
      citationBlock(citations),
    ].join('\n');
    return [{role: 'system', content: system}, ...trimmed.filter((m) => m.role !== 'system')];
  }

  async function run(userId, body, {signal, emit}) {
    const grant = requireGrant(userId, body.lessonId);
    guardRate(userId);
    stats.requests += 1;

    const mode = body.mode === 'chat' ? 'chat' : 'answer';
    const requestId = crypto.randomUUID();
    const citations = provider.kind === 'soutijiang' ? [] : await collectCitations(body, signal);
    const release = await acquire(signal);
    const started = Date.now();
    try {
      emit?.('meta', {
        requestId,
        mode,
        provider: provider.describe(),
        grantUntil: Number.isFinite(grant.until) ? grant.until : null,
        citations,
      });
      if (mode === 'chat') {
        const messages = buildChatMessages(body, citations);
        const result = await provider.chat({
          messages,
          maxTokens: clamp(body.maxTokens, 64, 2000, 800),
          temperature: clamp(body.temperature, 0, 1.5, 0.3),
          signal,
          onDelta: (text) => emit?.('delta', {text}),
        });
        const payload = {requestId, mode, text: result.text, citations, usage: result.usage || null, durationMs: Date.now() - started};
        emit?.('result', payload);
        return payload;
      }

      if (provider.solve) {
        const options = (Array.isArray(body.options) ? body.options : [])
            .map((o) => String(o).slice(0, 300)).slice(0, 8);
        const questionType = String(body.questionType || (options.length ? '单选题' : '填空题'));
        const solved = await provider.solve({
          question: body.question,
          options,
          questionType,
          blankNum: body.blankNum,
          image: body.image,
          signal,
        });
        const result = solved.result || {};
        const rawAnswer = String(result.option ?? result.answer ?? '');
        const letters = [...new Set((rawAnswer.toUpperCase().match(/[A-H]/g) || []))].slice(0, 4);
        let choice = letters[0] || '';
        if (!choice && options.length) {
          const yes = options.findIndex((o) => /正确|对|是|true/i.test(o));
          const no = options.findIndex((o) => /错误|错|否|false/i.test(o));
          if (yes >= 0 && /正确|对|是|true/i.test(rawAnswer)) choice = letterAt(yes);
          else if (no >= 0 && /错误|错|否|false/i.test(rawAnswer)) choice = letterAt(no);
        }
        const answer = {
          choice,
          alternatives: letters.slice(1, 3).filter((v) => v !== choice),
          confidence: choice ? 0.88 : 0,
          reason: '大学搜题酱 AI 推荐',
          explain: (provider.format ? provider.format(result) : '').slice(0, 1200),
          text: options.length ? '' : rawAnswer.slice(0, 300),
          raw: JSON.stringify(result).slice(0, 2000),
        };
        const payload = {requestId, mode, answer, citations, usage: null, durationMs: Date.now() - started};
        emit?.('result', payload);
        return payload;
      }
      const messages = buildAnswerMessages(body, citations);
      const result = await provider.chat({
        messages,
        maxTokens: clamp(body.maxTokens, 64, 1200, 600),
        temperature: clamp(body.temperature, 0, 1, 0.1),
        json: true,
        signal,
      });
      const optionCount = Array.isArray(body.options) ? body.options.length : 0;
      const answer = parseAnswer(result.text, optionCount);
      const payload = {requestId, mode, answer, citations, usage: result.usage || null, durationMs: Date.now() - started};
      emit?.('result', payload);
      return payload;
    } finally {
      release();
    }
  }

  function sse(res) {
    res.writeHead(200, {
      'Content-Type': 'text/event-stream; charset=utf-8',
      'Cache-Control': 'no-cache, no-transform',
      Connection: 'keep-alive',
      'X-Accel-Buffering': 'no',
    });
    if (typeof res.flushHeaders === 'function') res.flushHeaders();
    return (event, data) => {
      if (res.writableEnded) return;
      res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
    };
  }

  function sendJson(res, status, body) {
    const raw = JSON.stringify(body);
    res.writeHead(status, {'Content-Type': 'application/json; charset=utf-8', 'Content-Length': Buffer.byteLength(raw)});
    res.end(raw);
  }

  async function handleChat(req, res, {userId, body}) {
    const wantsStream = String(req.headers.accept || '').includes('text/event-stream') || body.stream === true;
    const controller = new AbortController();
    const onClose = () => controller.abort();
    res.on('close', onClose);
    try {
      if (!wantsStream) {
        const payload = await run(userId, body, {signal: controller.signal});
        return sendJson(res, 200, {code: 0, ...payload});
      }
      const emit = sse(res);
      const payload = await run(userId, body, {signal: controller.signal, emit});
      emit('done', {requestId: payload.requestId, durationMs: payload.durationMs});
      res.end();
    } catch (e) {
      stats.errors += 1;
      const status = e.status || 500;
      const data = {code: e.code || 'AI_ERROR', msg: String(e.message || e)};
      if (res.headersSent) {
        if (!res.writableEnded) {
          res.write(`event: error\ndata: ${JSON.stringify(data)}\n\n`);
          res.end();
        }
      } else {
        sendJson(res, status, data);
      }
    } finally {
      res.off('close', onClose);
    }
  }

  async function handleHttp(req, res, {url, userId, isAdmin, readJson}) {
    const path = url.pathname;

    if (path === '/api/ai/health' && req.method === 'GET') {
      const ai = await provider.health();
      sendJson(res, 200, {code: 0, ai, search: {enabled: search.enabled}, queue: queueView()});
      return true;
    }

    if (path === '/api/ai/grant' && req.method === 'GET') {
      if (!userId) {
        sendJson(res, 401, {code: 401, msg: '需要 X-Client-Token'});
        return true;
      }
      const grant = grantOf(userId);
      sendJson(res, 200, {
        code: 0,
        open,
        grant: grant ? {
          userId: grant.userId,
          classroomId: grant.classroomId,
          lessonId: grant.lessonId,
          until: grant.until,
          remainingMs: grant.until - Date.now(),
        } : null,
      });
      return true;
    }

    if (path === '/api/ai/grant' && req.method === 'POST') {
      if (!isAdmin) {
        sendJson(res, 401, {code: 401, msg: 'invalid admin token'});
        return true;
      }
      const body = await readJson(req);
      const target = String(body.userId || '').trim();
      if (!target) {
        sendJson(res, 400, {code: 400, msg: '缺少 userId'});
        return true;
      }
      const result = issueGrant(target, {
        classroomId: body.classroomId,
        lessonId: body.lessonId,
        source: 'admin',
        ttl: body.ttlMs,
      });
      sendJson(res, result.granted ? 200 : 409, {code: result.granted ? 0 : 409, ...result});
      return true;
    }

    if (path.startsWith('/api/ai/grant/') && req.method === 'DELETE') {
      if (!isAdmin) {
        sendJson(res, 401, {code: 401, msg: 'invalid admin token'});
        return true;
      }
      const target = decodeURIComponent(path.slice('/api/ai/grant/'.length));
      sendJson(res, 200, {code: 0, revoked: revokeGrant(target)});
      return true;
    }

    if (path === '/api/ai/chat' && req.method === 'POST') {
      if (!userId) {
        sendJson(res, 401, {code: 401, msg: '需要 X-Client-Token'});
        return true;
      }
      const body = await readJson(req);
      await handleChat(req, res, {userId, body});
      return true;
    }

    return false;
  }

  return {handleHttp, issueGrant, revokeGrant, revokeLessonGrants, grantOf, hasGrant, queueView, stats, provider, search};
}
