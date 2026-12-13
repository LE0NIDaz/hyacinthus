import { webSocket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

/**
 * 课堂 WebSocket：hello / 30 秒心跳 / 断线重连。
 */
export class LessonSocket {
  private ws: webSocket.WebSocket | null = null;
  private heartbeat: number = -1;
  private closed: boolean = false;
  private retry: number = -1;
  private attempts: number = 0;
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
      this.attempts = 0;
      hilog.info(0x0000, 'Hyacinthus', 'ws open lesson=%{private}s', this.lessonId);
      this.sendHello();
      this.startHeartbeat();
      this.onOpen();
    });
    ws.on('message', (err: BusinessError, data: string | ArrayBuffer) => {
      if (typeof data !== 'string') {
        return;
      }
      // 课堂帧可能包含题目、身份等信息，只在调试构建里按需打印，绝不写入系统公共日志。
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
    // 指数退避 + 抖动：全班同时断网时不会在同一秒集体重连。
    this.attempts = this.attempts + 1;
    const base = Math.min(30000, 3000 * Math.pow(2, Math.min(4, this.attempts - 1)));
    const delay = base + Math.floor(Math.random() * 1000);
    this.retry = setTimeout(() => {
      this.retry = -1;
      if (!this.closed) {
        this.connect();
      }
    }, delay);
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
