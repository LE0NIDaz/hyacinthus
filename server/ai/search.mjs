// 自建 SearXNG 检索客户端（只走 JSON API）。
//
// 配置：
//   SEARXNG_URL          例如 http://127.0.0.1:8888
//   SEARXNG_LIMIT        默认 4
//   SEARXNG_LANGUAGE     默认 zh-CN
//   SEARXNG_TIMEOUT_MS   默认 8000
//
// SearXNG 需在 settings.yml 里打开 json 格式（见 server/searxng/settings.yml）。

const MAX_SNIPPET = 400;

export function createSearch({log = console.log} = {}) {
  const base = String(process.env.SEARXNG_URL || '').replace(/\/+$/, '');
  const limit = Math.max(1, Number(process.env.SEARXNG_LIMIT || 4));
  const language = process.env.SEARXNG_LANGUAGE || 'zh-CN';
  const timeoutMs = Math.max(1000, Number(process.env.SEARXNG_TIMEOUT_MS || 8000));

  async function query(q, {signal, limit: customLimit} = {}) {
    const question = String(q || '').trim();
    if (!base || !question) return {enabled: Boolean(base), results: []};

    const url = new URL(`${base}/search`);
    url.searchParams.set('q', question);
    url.searchParams.set('format', 'json');
    url.searchParams.set('language', language);
    url.searchParams.set('safesearch', '0');
    url.searchParams.set('categories', 'general');

    const timeout = AbortSignal.timeout(timeoutMs);
    const merged = signal ? AbortSignal.any([signal, timeout]) : timeout;
    const res = await fetch(url, {
      headers: {Accept: 'application/json', 'User-Agent': 'ykt-ai-gateway/1.0'},
      signal: merged,
    });
    if (!res.ok) throw new Error(`SearXNG HTTP ${res.status}`);
    const body = await res.json();
    const results = (Array.isArray(body.results) ? body.results : [])
        .slice(0, customLimit || limit)
        .map((item) => ({
          title: String(item.title || '').trim(),
          url: String(item.url || '').trim(),
          snippet: String(item.content || '').trim().slice(0, MAX_SNIPPET),
          engine: String(item.engine || ''),
        }))
        .filter((item) => item.url);
    log(`[ai] search "${question.slice(0, 30)}" -> ${results.length} 条`);
    return {enabled: true, results};
  }

  return {enabled: Boolean(base), query};
}
