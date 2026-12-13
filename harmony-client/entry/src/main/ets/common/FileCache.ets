import { fileIo, fileUri } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { Presentation, Slide } from './Models';

export interface CachedInfo {
  lessonId: string;
  title: string;
  count: number;
  savedAt: number;
}

interface CacheIndexRow {
  lessonId: string;
  title: string;
  count: number;
  savedAt: number;
}

/** 与 Android 对齐：课件缓存保留 12 小时，最多 5 份，图片最多 300 张 / 200 MB。 */
const CACHE_TTL_MS: number = 12 * 60 * 60 * 1000;
const MAX_PRESENTATIONS: number = 5;
const MAX_SLIDES: number = 300;
const MAX_SLIDE_BYTES: number = 200 * 1024 * 1024;

/** 纯 TS 的 SHA-256，用作缓存文件名，避免 32 位哈希碰撞导致悄悄覆盖成别的页。 */
class Sha256 {
  private static readonly K: number[] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
  ];

  static hex(input: string): string {
    const bytes: number[] = Sha256.utf8(input);
    const bitLength = bytes.length * 8;
    bytes.push(0x80);
    while (bytes.length % 64 !== 56) {
      bytes.push(0);
    }
    const high = Math.floor(bitLength / 0x100000000);
    const low = bitLength >>> 0;
    bytes.push((high >>> 24) & 0xff, (high >>> 16) & 0xff, (high >>> 8) & 0xff, high & 0xff);
    bytes.push((low >>> 24) & 0xff, (low >>> 16) & 0xff, (low >>> 8) & 0xff, low & 0xff);

    const h: number[] = [
      0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
      0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
    ];
    const w: number[] = new Array<number>(64).fill(0);
    for (let offset = 0; offset < bytes.length; offset += 64) {
      for (let i = 0; i < 16; i++) {
        const base = offset + i * 4;
        w[i] = ((bytes[base] << 24) | (bytes[base + 1] << 16) |
          (bytes[base + 2] << 8) | bytes[base + 3]) >>> 0;
      }
      for (let i = 16; i < 64; i++) {
        const s0 = Sha256.rotr(w[i - 15], 7) ^ Sha256.rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
        const s1 = Sha256.rotr(w[i - 2], 17) ^ Sha256.rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
      }
      let a = h[0];
      let b = h[1];
      let c = h[2];
      let d = h[3];
      let e = h[4];
      let f = h[5];
      let g = h[6];
      let k = h[7];
      for (let i = 0; i < 64; i++) {
        const s1 = Sha256.rotr(e, 6) ^ Sha256.rotr(e, 11) ^ Sha256.rotr(e, 25);
        const ch = (e & f) ^ ((~e) & g);
        const temp1 = (k + s1 + ch + Sha256.K[i] + w[i]) >>> 0;
        const s0 = Sha256.rotr(a, 2) ^ Sha256.rotr(a, 13) ^ Sha256.rotr(a, 22);
        const maj = (a & b) ^ (a & c) ^ (b & c);
        const temp2 = (s0 + maj) >>> 0;
        k = g;
        g = f;
        f = e;
        e = (d + temp1) >>> 0;
        d = c;
        c = b;
        b = a;
        a = (temp1 + temp2) >>> 0;
      }
      h[0] = (h[0] + a) >>> 0;
      h[1] = (h[1] + b) >>> 0;
      h[2] = (h[2] + c) >>> 0;
      h[3] = (h[3] + d) >>> 0;
      h[4] = (h[4] + e) >>> 0;
      h[5] = (h[5] + f) >>> 0;
      h[6] = (h[6] + g) >>> 0;
      h[7] = (h[7] + k) >>> 0;
    }
    let hex = '';
    for (const value of h) {
      hex += value.toString(16).padStart(8, '0');
    }
    return hex;
  }

  private static rotr(value: number, bits: number): number {
    return ((value >>> bits) | (value << (32 - bits))) >>> 0;
  }

  private static utf8(input: string): number[] {
    const bytes: number[] = [];
    for (let i = 0; i < input.length; i++) {
      const code = input.charCodeAt(i);
      if (code < 0x80) {
        bytes.push(code);
      } else if (code < 0x800) {
        bytes.push(0xc0 | (code >> 6), 0x80 | (code & 0x3f));
      } else if (code < 0xd800 || code >= 0xe000) {
        bytes.push(0xe0 | (code >> 12), 0x80 | ((code >> 6) & 0x3f), 0x80 | (code & 0x3f));
      } else {
        const next = input.charCodeAt(++i);
        const cp = 0x10000 + ((code - 0xd800) << 10) + (next - 0xdc00);
        bytes.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3f),
          0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
      }
    }
    return bytes;
  }
}

/**
 * 课件磁盘缓存：JSON 保存在 filesDir/presentations，幻灯片图片保存在 filesDir/slides。
 */
export class CacheStore {
  private static baseDir(context: common.Context): string {
    return context.filesDir;
  }

  private static presentationDir(context: common.Context): string {
    const dir = CacheStore.baseDir(context) + '/presentations';
    if (!fileIo.accessSync(dir)) {
      fileIo.mkdirSync(dir, true);
    }
    return dir;
  }

  private static slideDir(context: common.Context): string {
    const dir = CacheStore.baseDir(context) + '/slides';
    if (!fileIo.accessSync(dir)) {
      fileIo.mkdirSync(dir, true);
    }
    return dir;
  }

  private static key(text: string): string {
    return Sha256.hex(text).substring(0, 32);
  }

  static imagePath(context: common.Context, url: string): string {
    return CacheStore.slideDir(context) + '/' + CacheStore.key(url) + '.img';
  }

  static async savePresentation(context: common.Context, lessonId: string,
    presentation: Presentation): Promise<void> {
    const dir = CacheStore.presentationDir(context);
    const file = fileIo.openSync(dir + '/' + lessonId + '.json',
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    fileIo.writeSync(file.fd, JSON.stringify(presentation));
    fileIo.closeSync(file);
    const index = CacheStore.readIndex(context);
    let found = false;
    for (const row of index) {
      if (row.lessonId === lessonId) {
        row.title = presentation.title;
        row.count = presentation.slides.length;
        row.savedAt = Date.now();
        found = true;
        break;
      }
    }
    if (!found) {
      index.push({
        lessonId: lessonId, title: presentation.title,
        count: presentation.slides.length, savedAt: Date.now()
      });
    }
    index.sort((left: CacheIndexRow, right: CacheIndexRow) => right.savedAt - left.savedAt);
    const kept: CacheIndexRow[] = [];
    for (let i = 0; i < index.length; i++) {
      const row = index[i];
      if (i < MAX_PRESENTATIONS) {
        kept.push(row);
        continue;
      }
      const path = CacheStore.presentationDir(context) + '/' + row.lessonId + '.json';
      if (fileIo.accessSync(path) && row.lessonId !== lessonId) {
        fileIo.unlinkSync(path);
      }
    }
    CacheStore.writeIndex(context, kept);
  }

  static loadPresentation(context: common.Context, lessonId: string): Presentation | null {
    const path = CacheStore.presentationDir(context) + '/' + lessonId + '.json';
    if (!fileIo.accessSync(path)) {
      return null;
    }
    try {
      const text = fileIo.readTextSync(path);
      return JSON.parse(text) as Presentation;
    } catch (error) {
      return null;
    }
  }

  static list(context: common.Context): CachedInfo[] {
    const index = CacheStore.readIndex(context);
    const rows: CachedInfo[] = [];
    const cutoff = Date.now() - CACHE_TTL_MS;
    for (const row of index) {
      if (row.savedAt < cutoff) {
        continue;
      }
      const path = CacheStore.presentationDir(context) + '/' + row.lessonId + '.json';
      if (!fileIo.accessSync(path)) {
        continue;
      }
      rows.push({
        lessonId: row.lessonId, title: row.title, count: row.count, savedAt: row.savedAt
      });
    }
    rows.sort((left: CachedInfo, right: CachedInfo) => right.savedAt - left.savedAt);
    return rows;
  }

  static remove(context: common.Context, lessonId: string): void {
    const path = CacheStore.presentationDir(context) + '/' + lessonId + '.json';
    if (fileIo.accessSync(path)) {
      fileIo.unlinkSync(path);
    }
    const index: CacheIndexRow[] = [];
    for (const row of CacheStore.readIndex(context)) {
      if (row.lessonId !== lessonId) {
        index.push(row);
      }
    }
    CacheStore.writeIndex(context, index);
  }

  static clear(context: common.Context): void {
    const fileDir = CacheStore.presentationDir(context);
    for (const name of fileIo.listFileSync(fileDir)) {
      fileIo.unlinkSync(fileDir + '/' + name);
    }
    const slideDir = CacheStore.slideDir(context);
    for (const name of fileIo.listFileSync(slideDir)) {
      fileIo.unlinkSync(slideDir + '/' + name);
    }
    CacheStore.writeIndex(context, []);
  }

  private static readIndex(context: common.Context): CacheIndexRow[] {
    const path = CacheStore.presentationDir(context) + '/index.json';
    if (!fileIo.accessSync(path)) {
      return [];
    }
    try {
      return JSON.parse(fileIo.readTextSync(path)) as CacheIndexRow[];
    } catch (error) {
      return [];
    }
  }

  private static writeIndex(context: common.Context, rows: CacheIndexRow[]): void {
    const path = CacheStore.presentationDir(context) + '/index.json';
    const file = fileIo.openSync(path,
      fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    fileIo.writeSync(file.fd, JSON.stringify(rows));
    fileIo.closeSync(file);
  }

  /** 预先下载整套课件图片，供离线查看与 PDF 导出复用。 */
  static async prefetch(context: common.Context, presentation: Presentation): Promise<void> {
    for (const slide of presentation.slides) {
      if (slide.cover.length === 0) {
        continue;
      }
      const path = CacheStore.imagePath(context, slide.cover);
      if (fileIo.accessSync(path)) {
        continue;
      }
      try {
        const bytes = await CacheStore.download(slide.cover);
        const file = fileIo.openSync(path,
          fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
        fileIo.writeSync(file.fd, bytes);
        fileIo.closeSync(file);
      } catch (error) {
        // 单张失败不影响其余页面
        hilog.info(0x0000, 'Hyacinthus', 'prefetch failed %{private}s', (error as Error).message);
      }
    }
    CacheStore.pruneSlides(context);
  }

  /** 按 12 小时 TTL、300 张与 200 MB 上限清理幻灯片图片。 */
  private static pruneSlides(context: common.Context): void {
    const dir = CacheStore.slideDir(context);
    const names = fileIo.listFileSync(dir);
    interface Row {
      path: string;
      mtime: number;
      size: number;
    }
    const rows: Row[] = [];
    let total = 0;
    for (const name of names) {
      const full = dir + '/' + name;
      try {
        const stat = fileIo.statSync(full);
        rows.push({ path: full, mtime: stat.mtime, size: stat.size });
        total += stat.size;
      } catch (error) {
        continue;
      }
    }
    const nowSeconds = Math.floor(Date.now() / 1000);
    const ttlSeconds = Math.floor(CACHE_TTL_MS / 1000);
    rows.sort((left: Row, right: Row) => left.mtime - right.mtime);
    let remaining = rows.length;
    for (const row of rows) {
      const expired = nowSeconds - row.mtime > ttlSeconds;
      const overCap = remaining > MAX_SLIDES || total > MAX_SLIDE_BYTES;
      if (!expired && !overCap) {
        break;
      }
      try {
        fileIo.unlinkSync(row.path);
        remaining--;
        total -= row.size;
      } catch (error) {
        continue;
      }
    }
  }

  static async download(url: string): Promise<ArrayBuffer> {
    const client = http.createHttp();
    try {
      const response = await client.request(url, {
        method: http.RequestMethod.GET,
        header: {
          'Referer': 'https://www.yuketang.cn/',
          'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
            '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'
        },
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 15000,
        readTimeout: 30000
      });
      if (response.responseCode !== 200) {
        throw new Error('图片下载失败 HTTP ' + response.responseCode);
      }
      return response.result as ArrayBuffer;
    } finally {
      client.destroy();
    }
  }

  static localSlide(context: common.Context, slide: Slide): string {
    const path = CacheStore.imagePath(context, slide.cover);
    if (fileIo.accessSync(path)) {
      try {
        const stat = fileIo.statSync(path);
        const age = Math.floor(Date.now() / 1000) - stat.mtime;
        if (age <= Math.floor(CACHE_TTL_MS / 1000)) {
          return fileUri.getUriFromPath(path);
        }
      } catch (error) {
        return slide.cover;
      }
    }
    return slide.cover;
  }
}
