// AnswerProvider 抽象层。
//
// 两种实现：
//   mock   —— 本地联调用，不联网，返回可预测的结果
//   openai —— OpenAI Chat Completions 兼容接口，可指向：
//             * SCOW 作业内 vLLM（server/scow-ai-daemon.py 会把地址写进 data/ai-backend.json）
//             * 任意第三方 API（AI_BASE_URL + AI_API_KEY）
//
// 只依赖 Node 内置模块，便于在无 npm 依赖的机器上直接运行。

import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import path from 'node:path';

function readJsonFile(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
}

function parseSseChunk(raw, onDelta) {
  let text = '';
  let usage = null;
  for (const line of raw.split('\n')) {
    if (!line.startsWith('data:')) continue;
    const payload = line.slice(5).trim();
    if (!payload || payload === '[DONE]') continue;
    let obj;
    try {
      obj = JSON.parse(payload);
    } catch {
      continue;
    }
    const choice = obj.choices?.[0];
    const delta = choice?.delta?.content ?? choice?.text ?? '';
    if (delta) {
      text += delta;
      if (onDelta) onDelta(delta);
    }
    if (obj.usage) usage = obj.usage;
  }
  return {text, usage};
}

function postChat({url, headers, payload, timeoutMs, insecure, signal, onDelta}) {
  return new Promise((resolve, reject) => {
    const target = new URL(url);
    const lib = target.protocol === 'http:' ? http : https;
    const body = Buffer.from(JSON.stringify(payload));
    const req = lib.request({
      protocol: target.protocol,
      hostname: target.hostname,
      port: target.port || (target.protocol === 'http:' ? 80 : 443),
      path: `${target.pathname}${target.search}`,
      method: 'POST',
      headers: {
        ...headers,
        'Content-Type': 'application/json',
        'Content-Length': body.length,
        Accept: 'text/event-stream, application/json',
      },
      rejectUnauthorized: !insecure,
    });

    let settled = false;
    const fail = (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    };
    const done = (value) => {
      if (settled) return;
      settled = true;
      resolve(value);
    };

    req.setTimeout(timeoutMs, () => req.destroy(new Error(`上游 ${timeoutMs}ms 未响应`)));
    const onAbort = () => req.destroy(new Error('客户端已断开'));
    if (signal) {
      if (signal.aborted) {
        req.destroy();
        return fail(new Error('客户端已断开'));
      }
      signal.addEventListener('abort', onAbort, {once: true});
    }
    req.on('error', (e) => fail(e));

    req.on('response', (res) => {
      const status = res.statusCode || 0;
      const type = String(res.headers['content-type'] || '');
      const chunks = [];
      let text = '';
      let usage = null;
      let buf = '';

      if (status < 200 || status >= 300) {
        res.setEncoding('utf8');
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const raw = chunks.join('').slice(0, 400);
          const err = new Error(`上游 HTTP ${status}：${raw}`);
          err.upstreamStatus = status;
          fail(err);
        });
        return;
      }

      if (type.includes('application/json')) {
        res.setEncoding('utf8');
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          try {
            const obj = JSON.parse(chunks.join(''));
            const content = obj.choices?.[0]?.message?.content || '';
            if (content && onDelta) onDelta(content);
            done({text: content, usage: obj.usage || null, model: obj.model || ''});
          } catch (e) {
            fail(new Error(`上游返回无法解析：${e.message}`));
          }
        });
        return;
      }

      res.setEncoding('utf8');
      res.on('data', (chunk) => {
        buf += chunk;
        let idx;
        while ((idx = buf.indexOf('\n\n')) >= 0) {
          const raw = buf.slice(0, idx);
          buf = buf.slice(idx + 2);
          const part = parseSseChunk(raw, onDelta);
          text += part.text;
          if (part.usage) usage = part.usage;
        }
      });
      res.on('end', () => {
        if (buf.trim()) {
          const part = parseSseChunk(buf, onDelta);
          text += part.text;
          if (part.usage) usage = part.usage;
        }
        done({text, usage, model: ''});
      });
      res.on('error', (e) => fail(e));
    });

    req.write(body);
    req.end();
  });
}

function mockChat({messages, json, onDelta}) {
  const lastUser = [...messages].reverse().find((m) => m.role === 'user')?.content || '';
  const options = [...lastUser.matchAll(/(?:^|\n)\s*([A-H])[.、:：)]/g)].map((m) => m[1]);
  const choice = options[0] || 'A';
  if (json) {
    const payload = {
      choice,
      alternatives: options.slice(1, 3),
      confidence: 0.55,
      reason: 'mock 模式：仅用于链路联调，不代表真实判断',
      explain: `这是本地 mock 回答。题干长度 ${lastUser.length} 字符，识别到 ${options.length} 个选项。接入真实模型后这里会返回基于课程内容的解释。`,
    };
    const text = JSON.stringify(payload);
    if (onDelta) onDelta(text);
    return {text, usage: {prompt_tokens: 0, completion_tokens: 0}, model: 'mock'};
  }
  const text = `mock 回答：${lastUser.slice(0, 40)}${lastUser.length > 40 ? '…' : ''}。`,
    pieces = text.match(/.{1,8}/gs) || [text];
  let all = '';
  for (const piece of pieces) {
    all += piece;
    if (onDelta) onDelta(piece);
  }
  return {text: all, usage: {prompt_tokens: 0, completion_tokens: 0}, model: 'mock'};
}

// 大学搜题酱：从 Edge 扩展 1.18.2 逆向出的解题接口。
//   POST https://www.daxuesoutijiang.com/dxai/submit/exercise/solve
//   multipart/form-data
//   appId=collegepcpi vcname=1.18.2 os=windows sourceAppId= vc=1182
//   questionText/questionTextHtml/options(形如 "A. xxx")/questionType(单选题|多选题|判断题|填空题)
//   Cookie 用 www.daxuesoutijiang.com 的登录态。
function createSoutijiang({dataDir, log, timeoutMs}) {
  const base = (process.env.DXTJ_BASE || 'https://www.daxuesoutijiang.com').replace(/\/+$/, '');
  const cookieFile = process.env.DXTJ_COOKIE_FILE || path.join(dataDir, 'dxtj-cookie.txt');
  const vcname = process.env.DXTJ_VERSION || '1.18.2';
  const vc = Number(vcname.split('.').join('')) || 1182;
  const osName = process.env.DXTJ_OS || 'windows';
  const ua = process.env.DXTJ_UA ||
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0';

  function cookie() {
    if (process.env.DXTJ_COOKIE) return process.env.DXTJ_COOKIE.trim();
    try {
      return fs.readFileSync(cookieFile, 'utf8').trim();
    } catch {
      return '';
    }
  }

  function fail(code, msg, status = 502) {
    const err = new Error(msg);
    err.code = code;
    err.status = status;
    return err;
  }

  async function solve({question, options = [], questionType = '', blankNum = 0, image = '', signal}) {
    const cookieText = cookie();
    if (!cookieText) {
      throw fail('DXTJ_NO_COOKIE', '未配置大学搜题酱 Cookie（server/data/dxtj-cookie.txt 或 DXTJ_COOKIE）', 503);
    }
    const text = String(question || '').slice(0, 4000).trim();
    if (!text) throw fail('DXTJ_EMPTY', '题目为空', 400);
    const opts = options.map((o, i) => `${String.fromCharCode(65 + i)}. ${o}`);
    const type = questionType || (opts.length ? '单选题' : '填空题');

    const form = new FormData();
    const fields = {
      appId: 'collegepcpi',
      vcname,
      os: osName,
      sourceAppId: '',
      vc: String(vc),
      base64: image || '',
      historyResult: '',
      llmType: image ? 'img' : '',
      questionText: text,
      questionTextHtml: text,
      options: opts.join('\n'),
      questionType: type,
      questionFrom: 'yuketang',
      index: '0',
      frameIndex: '0',
      exciseUrl: '',
    };
    if (type === '填空题') fields.blankNum = String(blankNum || 1);
    for (const [key, value] of Object.entries(fields)) form.append(key, value);

    const timeout = AbortSignal.timeout(timeoutMs);
    const merged = signal ? AbortSignal.any([signal, timeout]) : timeout;
    log(`[ai] -> dxtj solve type=${type} options=${opts.length}`);
    let res;
    try {
      res = await fetch(`${base}/dxai/submit/exercise/solve`, {
        method: 'POST',
        headers: {Cookie: cookieText, 'User-Agent': ua, Accept: 'application/json'},
        body: form,
        signal: merged,
      });
    } catch (e) {
      throw fail('DXTJ_NETWORK', `搜题酱请求失败：${e.message}`);
    }
    const rawText = await res.text();
    let body;
    try {
      body = JSON.parse(rawText);
    } catch {
      throw fail('DXTJ_BAD_RESPONSE', `搜题酱返回非 JSON（HTTP ${res.status}）：${rawText.slice(0, 160)}`);
    }
    if (body.errNo === 3 || body.errNo === 303) {
      throw fail('DXTJ_LOGIN', '大学搜题酱登录已失效，请重新取 Cookie', 401);
    }
    if (body.errNo === 4002) {
      throw fail('DXTJ_QUOTA', '今日答题额度已用完（搜题酱 VIP 限制）', 429);
    }
    if (body.errNo !== 0) {
      throw fail('DXTJ_ERROR', `搜题酱返回 errNo=${body.errNo} ${body.errStr || body.errMsg || body.errstr || ''}`);
    }
    return {result: body.data || body.result || {}, body};
  }

  function format(result) {
    const option = result.option ?? result.answer ?? result.answerText ?? '';
    const explain = result.analysis || result.explain || result.explainText || result.content || '';
    const parts = [];
    if (option) parts.push(`答案：${typeof option === 'string' ? option : JSON.stringify(option)}`);
    if (explain) parts.push(String(explain));
    return parts.join('\n\n') || JSON.stringify(result).slice(0, 500);
  }

  return {solve, format, hasCookie: () => Boolean(cookie()), base, cookieFile};
}

export function createProvider({dataDir, log = console.log}) {
  const kind = String(process.env.AI_PROVIDER || 'mock').toLowerCase();
  const backendFile = path.join(dataDir, 'ai-backend.json');
  const timeoutMs = Math.max(5000, Number(process.env.AI_TIMEOUT_MS || 90000));
  const insecure = process.env.AI_INSECURE === '1';
  const hostHeader = process.env.AI_HOST_HEADER || '';
  let cache = {at: 0, value: null};

  if (kind === 'soutijiang' || kind === 'dxtj') {
    const dxtj = createSoutijiang({dataDir, log, timeoutMs});
    const describe = () => ({
      provider: 'soutijiang',
      model: 'daxuesoutijiang',
      source: 'edge-ext-1.18.2',
      cookie: dxtj.hasCookie(),
    });
    return {
      kind: 'soutijiang',
      describe,
      solve: dxtj.solve,
      format: dxtj.format,
      async chat({messages, signal, onDelta}) {
        const lastUser = [...messages].reverse().find((m) => m.role === 'user')?.content || '';
        const {result} = await dxtj.solve({question: lastUser, signal});
        const text = dxtj.format(result);
        if (onDelta) onDelta(text);
        return {text, usage: null, model: 'daxuesoutijiang'};
      },
      async health() {
        const info = describe();
        return {...info, ok: info.cookie, msg: info.cookie ? '' : `缺少 Cookie：${dxtj.cookieFile}`};
      },
    };
  }

  function resolveBackend() {
    if (process.env.AI_BASE_URL) {
      return {
        baseUrl: process.env.AI_BASE_URL.replace(/\/+$/, ''),
        model: process.env.AI_MODEL || '',
        source: 'env',
      };
    }
    if (Date.now() - cache.at < 5000) return cache.value;
    const file = readJsonFile(backendFile);
    const value = file?.baseUrl
        ? {
          baseUrl: String(file.baseUrl).replace(/\/+$/, ''),
          model: String(file.model || process.env.AI_MODEL || ''),
          source: 'scow',
          node: file.node || '',
          updatedAt: file.updatedAt || null,
        }
        : null;
    cache = {at: Date.now(), value};
    return value;
  }

  function describe() {
    if (kind === 'mock') return {provider: 'mock', model: 'mock', source: 'mock'};
    const backend = resolveBackend();
    return {
      provider: kind,
      model: process.env.AI_MODEL || backend?.model || '',
      source: backend?.source || 'missing',
      node: backend?.node || '',
      configured: Boolean(backend?.baseUrl),
    };
  }

  async function chat({messages, maxTokens = 800, temperature = 0.2, json = false, signal, onDelta}) {
    if (kind === 'mock') return mockChat({messages, json, onDelta});

    const backend = resolveBackend();
    if (!backend?.baseUrl) {
      const err = new Error('AI 后端未就绪：请设置 AI_BASE_URL，或等 scow-ai-daemon 写入 data/ai-backend.json');
      err.code = 'NO_BACKEND';
      throw err;
    }
    const headers = {};
    if (process.env.AI_API_KEY) headers.Authorization = `Bearer ${process.env.AI_API_KEY}`;
    if (hostHeader) headers.Host = hostHeader;
    const payload = {
      model: backend.model || process.env.AI_MODEL || 'default',
      messages,
      max_tokens: maxTokens,
      temperature,
      stream: true,
    };
    // 老版本 vLLM（CoreX 0.3.3）不认 stream_options，需要用量统计时再打开
    if (process.env.AI_STREAM_USAGE === '1') payload.stream_options = {include_usage: true};
    if (json && process.env.AI_JSON_MODE === '1') payload.response_format = {type: 'json_object'};

    const url = `${backend.baseUrl}/chat/completions`;
    log(`[ai] -> ${backend.source} ${new URL(url).host} model=${payload.model} json=${json}`);
    return postChat({url, headers, payload, timeoutMs, insecure, signal, onDelta});
  }

  async function health() {
    const info = describe();
    if (kind === 'mock') return {ok: true, ...info};
    const backend = resolveBackend();
    if (!backend?.baseUrl) return {ok: false, ...info, msg: '未配置后端'};
    const headers = {};
    if (process.env.AI_API_KEY) headers.Authorization = `Bearer ${process.env.AI_API_KEY}`;
    if (hostHeader) headers.Host = hostHeader;
    try {
      const res = await fetch(`${backend.baseUrl}/models`, {
        headers,
        signal: AbortSignal.timeout(Math.min(timeoutMs, 8000)),
      });
      const text = await res.text();
      return {ok: res.ok, ...info, status: res.status, body: text.slice(0, 300)};
    } catch (e) {
      return {ok: false, ...info, msg: String(e.message || e)};
    }
  }

  return {kind, chat, health, describe};
}
