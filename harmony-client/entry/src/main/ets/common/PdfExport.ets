import { fileIo, picker } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Presentation } from './Models';
import { CacheStore } from './FileCache';

interface JpegSize {
  width: number;
  height: number;
}

/**
 * 纯图片 PDF 导出：把每张课件 JPEG 直接嵌入 PDF（DCTDecode），无需额外依赖。
 */
export class PdfExporter {
  private static encoder = new util.TextEncoder();

  static async export(context: common.Context, presentation: Presentation,
    onProgress: (done: number, total: number) => void): Promise<string> {
    const total = presentation.slides.length;
    const images: ArrayBuffer[] = [];
    let done = 0;
    for (const slide of presentation.slides) {
      if (slide.cover.length > 0) {
        const bytes = await PdfExporter.loadImage(context, slide.cover);
        if (bytes !== null) {
          images.push(bytes);
        }
      }
      done++;
      onProgress(done, total);
    }
    if (images.length === 0) {
      throw new Error('没有可导出的课件图片');
    }
    hilog.info(0x0000, 'Hyacinthus', 'pdf build pages=%{public}d', images.length);
    const pdf = PdfExporter.build(images);
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [PdfExporter.safeName(presentation.title) + '.pdf'];
    const view = new picker.DocumentViewPicker(context);
    let uris: string[] = [];
    try {
      uris = await view.save(options);
    } catch (error) {
      hilog.info(0x0000, 'Hyacinthus', 'pdf picker failed %{public}s', (error as Error).message);
      throw new Error('无法打开保存窗口：' + (error as Error).message);
    }
    hilog.info(0x0000, 'Hyacinthus', 'pdf picker uris=%{public}d', uris.length);
    if (uris.length === 0) {
      throw new Error('已取消保存');
    }
    try {
      const file = fileIo.openSync(uris[0],
        fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      fileIo.writeSync(file.fd, pdf.buffer);
      fileIo.fsyncSync(file.fd);
      fileIo.closeSync(file);
    } catch (error) {
      hilog.info(0x0000, 'Hyacinthus', 'pdf write failed %{public}s', (error as Error).message);
      throw new Error('写入 PDF 失败：' + (error as Error).message);
    }
    hilog.info(0x0000, 'Hyacinthus', 'pdf saved size=%{public}d', pdf.length);
    return uris[0];
  }

  private static async loadImage(context: common.Context, url: string): Promise<ArrayBuffer | null> {
    const path = CacheStore.imagePath(context, url);
    try {
      if (fileIo.accessSync(path)) {
        const file = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
        const stat = fileIo.statSync(file.fd);
        const buffer = new ArrayBuffer(stat.size);
        fileIo.readSync(file.fd, buffer);
        fileIo.closeSync(file);
        return buffer;
      }
      return await CacheStore.download(url);
    } catch (error) {
      return null;
    }
  }

  private static safeName(title: string): string {
    let result = '';
    const banned = '\\/:*?"<>|';
    for (let i = 0; i < title.length; i++) {
      const ch = title.charAt(i);
      result += banned.indexOf(ch) >= 0 ? '_' : ch;
    }
    return result.length > 0 ? result : '课件';
  }

  private static size(bytes: ArrayBuffer): JpegSize {
    const view = new DataView(bytes);
    let index = 2;
    while (index + 9 < view.byteLength) {
      if (view.getUint8(index) !== 0xFF) {
        index++;
        continue;
      }
      const marker = view.getUint8(index + 1);
      const isSof = marker >= 0xC0 && marker <= 0xCF &&
        marker !== 0xC4 && marker !== 0xC8 && marker !== 0xCC;
      if (isSof) {
        return { height: view.getUint16(index + 5), width: view.getUint16(index + 7) };
      }
      const length = view.getUint16(index + 2);
      if (length < 2) {
        break;
      }
      index += 2 + length;
    }
    return { width: 1024, height: 768 };
  }

  private static pad(value: number): string {
    let text = value.toString();
    while (text.length < 10) {
      text = '0' + text;
    }
    return text;
  }

  private static build(images: ArrayBuffer[]): Uint8Array {
    const chunks: Uint8Array[] = [];
    const objOffsets: number[] = [];
    let offset = 0;

    const write = (data: Uint8Array): void => {
      chunks.push(data);
      offset += data.length;
    };
    const writeText = (text: string): void => {
      write(PdfExporter.encoder.encodeInto(text));
    };
    let nextObject = 1;
    const beginObject = (): number => {
      const number = nextObject;
      nextObject++;
      objOffsets[number] = offset;
      writeText(number + ' 0 obj\n');
      return number;
    };
    const endObject = (): void => writeText('endobj\n');

    writeText('%PDF-1.4\n');

    beginObject();
    writeText('<< /Type /Catalog /Pages 2 0 R >>\n');
    endObject();

    const kids: string[] = [];
    for (let i = 0; i < images.length; i++) {
      kids.push((3 + i * 3) + ' 0 R');
    }
    beginObject();
    writeText('<< /Type /Pages /Count ' + images.length + ' /Kids [' + kids.join(' ') + '] >>\n');
    endObject();

    for (let i = 0; i < images.length; i++) {
      const pageNumber = 3 + i * 3;
      const imageNumber = pageNumber + 1;
      const contentNumber = pageNumber + 2;
      const size = PdfExporter.size(images[i]);
      const pageWidth = 960;
      let pageHeight = 720;
      if (size.width > 0) {
        pageHeight = Math.round(pageWidth * size.height / size.width);
      }

      beginObject();
      writeText('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ' + pageWidth + ' ' + pageHeight +
        '] /Resources << /XObject << /Im0 ' + imageNumber + ' 0 R >> >> /Contents ' +
        contentNumber + ' 0 R >>\n');
      endObject();

      beginObject();
      writeText('<< /Type /XObject /Subtype /Image /Width ' + size.width + ' /Height ' + size.height +
        ' /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length ' +
        images[i].byteLength + ' >>\nstream\n');
      write(new Uint8Array(images[i]));
      writeText('\nendstream\n');
      endObject();

      const content = 'q\n' + pageWidth + ' 0 0 ' + pageHeight + ' 0 0 cm\n/Im0 Do\nQ\n';
      beginObject();
      writeText('<< /Length ' + content.length + ' >>\nstream\n' + content + 'endstream\n');
      endObject();
    }

    const xrefOffset = offset;
    writeText('xref\n0 ' + nextObject + '\n');
    writeText('0000000000 65535 f \n');
    for (let number = 1; number < nextObject; number++) {
      writeText(PdfExporter.pad(objOffsets[number]) + ' 00000 n \n');
    }
    writeText('trailer\n<< /Size ' + nextObject + ' /Root 1 0 R >>\nstartxref\n' +
      xrefOffset + '\n%%EOF\n');

    let total = 0;
    for (const chunk of chunks) {
      total += chunk.length;
    }
    const output = new Uint8Array(total);
    let position = 0;
    for (const chunk of chunks) {
      output.set(chunk, position);
      position += chunk.length;
    }
    return output;
  }
}
