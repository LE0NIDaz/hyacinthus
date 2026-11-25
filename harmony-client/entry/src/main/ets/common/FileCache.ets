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
    let hash = 0x811c9dc5;
    for (let i = 0; i < text.length; i++) {
      hash = (hash ^ text.charCodeAt(i)) >>> 0;
      hash = Math.imul(hash, 16777619) >>> 0;
    }
    return hash.toString(16);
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
    CacheStore.writeIndex(context, index);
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
    for (const row of index) {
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
        hilog.info(0x0000, 'Hyacinthus', 'prefetch failed %{public}s', (error as Error).message);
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
      return fileUri.getUriFromPath(path);
    }
    return slide.cover;
  }
}
