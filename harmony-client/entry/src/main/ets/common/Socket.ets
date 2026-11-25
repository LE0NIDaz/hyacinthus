import { webSocket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 雨课堂课堂 WebSocket：hello / 30 秒心跳 / 断线重连。
 */
export class LessonSocket {
  private ws: webSocket.WebSocket | null = null;
  private heartbeat: number = -1;
  private closed: boolean = false;
  private retry: number = -1;
  private lessonId: string;
  private lessonToken: string;
  private userId: string;
  private cookie: string;

  onEvent: (event: Object) => void = () => {};
  onOpen: () => void = () => {};
  onClosed: (reason: string) => void = () => {};

  constructor(lessonId: string, lessonToken: string, userId: string, cookie: string) {
    this.lessonId = lessonId;
    this.lessonToken = lessonToken;
    this.userId = userId;
    this.cookie = cookie;
  }

  connect(): void {
    this.closed = false;
    const ws = webSocket.createWebSocket();
    this.ws = ws;
    ws.on('open', () => {
      hilog.info(0x0000, 'Hyacinthus', 'ws open lesson=%{public}s', this.lessonId);
      this.sendHello();
      this.startHeartbeat();
      this.onOpen();
    });
    ws.on('message', (err: BusinessError, data: string | ArrayBuffer) => {
      if (typeof data !== 'string') {
        return;
      }
      hilog.info(0x0000, 'Hyacinthus', 'ws message %{public}s',
        data.length > 1200 ? data.substring(0, 1200) : data);
      try {
        this.onEvent(JSON.parse(data) as Object);
      } catch (error) {
        // 忽略非 JSON 帧
      }
    });
    ws.on('close', () => {
      hilog.info(0x0000, 'Hyacinthus', 'ws close');
      this.stopHeartbeat();
      this.onClosed('连接已关闭');
      this.scheduleReconnect();
    });
    ws.on('error', () => {
      hilog.info(0x0000, 'Hyacinthus', 'ws error');
      this.stopHeartbeat();
      this.onClosed('连接异常');
      this.scheduleReconnect();
    });
    const header: Record<string, string> = {
      'Origin': 'https://www.yuketang.cn',
      'Referer': 'https://www.yuketang.cn/lesson/fullscreen/v3/',
      'User-Agent': 'Android'
    };
    if (this.cookie.length > 0) {
      header['Cookie'] = this.cookie;
    }
    ws.connect('wss://www.yuketang.cn/wsapp/', { header: header }, (err: BusinessError) => {
      if (err) {
        this.onClosed('WebSocket 连接失败');
        this.scheduleReconnect();
      }
    });
  }

  private sendHello(): void {
    const hello: Record<string, Object> = {
      'op': 'hello',
      'userid': this.userId,
      'avatar': '',
      'role': 'student',
      'auth': this.lessonToken,
      'lessonid': this.lessonId,
      'ver': 1
    };
    this.send(JSON.stringify(hello));
  }

  private startHeartbeat(): void {
    this.stopHeartbeat();
    this.heartbeat = setInterval(() => {
      this.send(JSON.stringify({ op: 'xintiao', lessonid: this.lessonId }));
    }, 30000);
  }

  private stopHeartbeat(): void {
    if (this.heartbeat !== -1) {
      clearInterval(this.heartbeat);
      this.heartbeat = -1;
    }
  }

  private send(text: string): void {
    if (this.ws === null) {
      return;
    }
    this.ws.send(text, (err: BusinessError) => {
      if (err) {
        this.onClosed('发送失败');
      }
    });
  }

  private scheduleReconnect(): void {
    if (this.closed) {
      return;
    }
    if (this.retry !== -1) {
      return;
    }
    this.retry = setTimeout(() => {
      this.retry = -1;
      if (!this.closed) {
        this.connect();
      }
    }, 3000);
  }

  close(): void {
    this.closed = true;
    this.stopHeartbeat();
    if (this.retry !== -1) {
      clearTimeout(this.retry);
      this.retry = -1;
    }
    if (this.ws !== null) {
      this.ws.close(() => {});
      this.ws = null;
    }
  }
}
