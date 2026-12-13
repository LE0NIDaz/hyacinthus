import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  Account, AnswerResult, CheckinEnvelope, GeoResponse, GeoState, Lesson, LessonEntry, LessonListEnvelope,
  LessonRow, LoginResult, Presentation, PresentationData, PresentationEnvelope, Problem, ProblemNode,
  ProblemOption, ProfileInfo, QrEnvelope, QrInfo, QrVerifyEnvelope, Slide, SlideRow, UserEnvelope
} from './Models';

const SITE: string = 'https://www.yuketang.cn';
const UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ' +
  '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36';

class ApiError extends Error {
  constructor(message: string) {
    super(message);
  }
}

/** 雨课堂要求扫描动态二维码。 */
export class DynamicQrError extends Error {
  constructor(message: string) {
    super(message);
  }
}

export class YktApi {
  private static instance: YktApi | null = null;
  /** 扫码登录时 pre-info 下发的 Cookie，登录成功后合并。 */
  private pendingCookies: string = '';

  static shared(): YktApi {
    if (YktApi.instance === null) {
      YktApi.instance = new YktApi();
    }
    return YktApi.instance;
  }

  private cookieValue(cookie: string, name: string): string {
    const prefix = name + '=';
    for (const pair of cookie.split(';')) {
      const field = pair.trim();
      if (field.startsWith(prefix)) {
        return field.substring(prefix.length);
      }
    }
    return '';
  }

  private cookieKeys(cookie: string): string {
    const names: string[] = [];
    for (const pair of cookie.split(';')) {
      const index = pair.indexOf('=');
      if (index > 0) {
        names.push(pair.substring(0, index).trim());
      }
    }
    return names.join(',');
  }

  private async send(path: string, method: http.RequestMethod, cookie: string, bearer: string,
    body: string, referer: string, uid: string = '', app: boolean = false,
    appFlow: boolean = false): Promise<http.HttpResponse> {
    const client = http.createHttp();
    const header: Record<string, string> = {
      'Accept': 'application/json',
      'User-Agent': app ? 'Android' : UA,
      'Referer': referer.length > 0 ? referer : SITE + '/',
      'xtbz': 'ykt',
      'x-client': app ? 'app' : 'h5'
    };
    if (cookie.length > 0) {
      header['Cookie'] = cookie;
    }
    if (bearer.length > 0) {
      header['Authorization'] = 'Bearer ' + bearer;
    }
    if (uid.length > 0) {
      header['X-UID'] = uid;
    }
    if (app) {
      // 与官方 App 一致的设备标识，网关会校验
      header['brand'] = 'google Pixel 9 Pro';
      header['uuid'] = '';
      header['buildnumber'] = '1610';
      header['systemversion'] = '16';
      header['incremental'] = '14624737';
      header['isphysicaldevice'] = 'true';
      header['xtua'] = 'client=app&tag=1.3.3&platform=Android';
      const sessionId = this.cookieValue(cookie, 'sessionid');
      if (sessionId.length > 0) {
        header['sessionid'] = sessionId;
      }
      const csrf = this.cookieValue(cookie, 'csrftoken');
      if (csrf.length > 0) {
        header['x-csrftoken'] = csrf;
      }
    }
    if (method === http.RequestMethod.POST) {
      header['Content-Type'] = 'application/json';
    }
    if (appFlow) {
      header['X-App-Flow'] = 'v3';
    }
    const options: http.HttpRequestOptions = {
      method: method,
      header: header,
      extraData: body,
      connectTimeout: 15000,
      readTimeout: 25000,
      expectDataType: http.HttpDataType.STRING
    };
    try {
      return await client.request(SITE + path, options);
    } finally {
      client.destroy();
    }
  }

  private text(response: http.HttpResponse): string {
    if (typeof response.result === 'string') {
      return response.result as string;
    }
    return JSON.stringify(response.result);
  }

  /** 鸿蒙返回的响应头大小写不固定，统一按小写匹配。 */
  private headerValues(response: http.HttpResponse, name: string): string[] {
    const headers = response.header as Record<string, Object>;
    const values: string[] = [];
    const keys: string[] = Object.keys(headers);
    const target = name.toLowerCase();
    for (const key of keys) {
      if (key.toLowerCase() !== target) {
        continue;
      }
      const value = headers[key];
      if (value === undefined || value === null) {
        continue;
      }
      if (Array.isArray(value)) {
        const list = value as string[];
        for (const item of list) {
          values.push(item);
        }
      } else {
        values.push(value as string);
      }
    }
    return values;
  }

  private mergeCookies(existing: string, response: http.HttpResponse): string {
    const map: Map<string, string> = new Map();
    if (existing.length > 0) {
      const parts: string[] = existing.split(';');
      for (const part of parts) {
        const index: number = part.indexOf('=');
        if (index > 0) {
          map.set(part.substring(0, index).trim(), part.substring(index + 1).trim());
        }
      }
    }
    const list: string[] = this.headerValues(response, 'set-cookie');
    for (const item of list) {
      const pair: string = item.split(';')[0];
      const index: number = pair.indexOf('=');
      if (index > 0) {
        map.set(pair.substring(0, index).trim(), pair.substring(index + 1).trim());
      }
    }
    const result: string[] = [];
    map.forEach((value: string, key: string) => {
      result.push(key + '=' + value);
    });
    result.sort();
    return result.join('; ');
  }

  private headerValue(response: http.HttpResponse, name: string): string {
    const values: string[] = this.headerValues(response, name);
    return values.length > 0 ? values[0] : '';
  }

  async profile(cookie: string): Promise<ProfileInfo> {
    const response = await this.send('/api/v3/user/basic-info', http.RequestMethod.GET, cookie, '', '', '', '', true);
    const env = JSON.parse(this.text(response)) as UserEnvelope;
    if (env.code !== 0 || env.data === undefined || env.data === null) {
      throw new ApiError('无法确认学生身份，请重新登录');
    }
    const uid = env.data.id.length > 0 ? env.data.id : env.data.user_id;
    if (!/^[0-9]{1,24}$/.test(uid)) {
      throw new ApiError('无法确认学生身份，请重新登录');
    }
    let name = env.data.name;
    if (name.length === 0) {
      name = env.data.nickname;
    }
    let school = '';
    const rawSchool = env.data.school;
    if (typeof rawSchool === 'string') {
      school = rawSchool as string;
    }
    const result: ProfileInfo = { uid: uid, name: name, school: school };
    return result;
  }

  async activeLessons(cookie: string): Promise<Lesson[]> {
    const response = await this.send('/api/v3/classroom/on-lesson', http.RequestMethod.GET, cookie, '', '', '', '', true);
    const text = this.text(response);
    const env = JSON.parse(text) as LessonListEnvelope;
    if (env.code !== 0) {
      throw new ApiError('无法加载课堂，请检查登录状态（' + env.code + '）');
    }
    const rows: LessonRow[] = env.data.onLessonClassrooms !== undefined && env.data.onLessonClassrooms !== null
      ? env.data.onLessonClassrooms : env.data.on_lesson_classrooms;
    const lessons: Lesson[] = [];
    if (rows === undefined || rows === null) {
      return lessons;
    }
    for (const row of rows) {
      const id = row.lessonId !== undefined && row.lessonId.length > 0 ? row.lessonId : row.lesson_id;
      if (id === undefined || !/^[0-9]{1,24}$/.test(id)) {
        continue;
      }
      let title = row.courseName;
      if (title === undefined || title.length === 0) {
        title = row.className;
      }
      if (title === undefined || title.length === 0) {
        title = row.classroomName;
      }
      if (title === undefined || title.length === 0) {
        title = '课堂 ' + id;
      }
      let classroomId = '';
      if (row.classroomId !== undefined && row.classroomId.length > 0) {
        classroomId = row.classroomId;
      } else if (row.classroom_id !== undefined && row.classroom_id.length > 0) {
        classroomId = row.classroom_id;
      }
      const lesson: Lesson = { id: id, title: title, classroomId: classroomId };
      lessons.push(lesson);
    }
    return lessons;
  }

  async checkin(lessonId: string, account: Account): Promise<LessonEntry> {
    const body = JSON.stringify({ lessonId: lessonId, source: 21, joinIfNotIn: true });
    const response = await this.send('/api/v3/lesson/checkin', http.RequestMethod.POST,
      account.cookie, '', body, SITE + '/lesson/fullscreen/v3/', account.uid, true);
    const text = this.text(response);
    // 签到响应里有 lessonToken / set-auth，禁止把原文写进日志。
    const env = JSON.parse(text) as CheckinEnvelope;
    if (env.code !== 0) {
      if (env.code === 50070) {
        throw new DynamicQrError('需要扫描动态二维码');
      }
      throw new ApiError(this.checkinMessage(env.code));
    }
    let token = '';
    if (env.data !== undefined && env.data !== null) {
      token = env.data.lessonToken !== undefined ? env.data.lessonToken : env.data.lesson_token;
    }
    const bearer = this.headerValue(response, 'set-auth');
    hilog.info(0x0000, 'Hyacinthus', 'checkin token=%{public}d bearer=%{public}d',
      token === undefined ? -1 : token.length, bearer.length);
    if (token === undefined || token.length === 0) {
      throw new ApiError('进入课堂成功但未获得课堂令牌，请重试');
    }
    const entry: LessonEntry = {
      lessonId: lessonId, lessonToken: token, bearer: bearer,
      activePresentationId: '', presentation: null
    };
    return entry;
  }

  /** 扫码后本机立即用 ticket 完成签到。 */
  async joinByDynamicQr(qrContent: string, account: Account): Promise<LessonEntry> {
    const verifyBody = JSON.stringify({ qrContent: qrContent, qrTime: Date.now() });
    const verifyResponse = await this.send('/api/v3/app/qr-code/verify', http.RequestMethod.POST,
      account.cookie, '', verifyBody, SITE + '/', account.uid, true, true);
    const verifyEnv = JSON.parse(this.text(verifyResponse)) as QrVerifyEnvelope;
    if (verifyEnv.code !== 0 || verifyEnv.data === undefined) {
      throw new ApiError('动态码校验失败（' + verifyEnv.code + '）');
    }
    let lessonId = '';
    if (verifyEnv.data.lessonId !== undefined && verifyEnv.data.lessonId.length > 0) {
      lessonId = verifyEnv.data.lessonId;
    } else if (verifyEnv.data.lesson_id !== undefined) {
      lessonId = verifyEnv.data.lesson_id;
    }
    let ticket = '';
    if (verifyEnv.data.ticket !== undefined) {
      ticket = verifyEnv.data.ticket;
    }
    if (!/^[0-9]{1,24}$/.test(lessonId) || ticket.length === 0) {
      throw new ApiError('动态码响应不完整');
    }
    const body = JSON.stringify({
      source: 21, lessonId: lessonId, joinIfNotIn: true, ticket: ticket
    });
    const response = await this.send('/api/v3/lesson/checkin', http.RequestMethod.POST,
      account.cookie, '', body, SITE + '/lesson/fullscreen/v3/', account.uid, true, true);
    const env = JSON.parse(this.text(response)) as CheckinEnvelope;
    if (env.code !== 0) {
      throw new ApiError('签到未通过（' + env.code + '）');
    }
    let token = '';
    if (env.data !== undefined && env.data !== null) {
      token = env.data.lessonToken !== undefined ? env.data.lessonToken : env.data.lesson_token;
    }
    const entry: LessonEntry = {
      lessonId: lessonId, lessonToken: token, bearer: this.headerValue(response, 'set-auth'),
      activePresentationId: '', presentation: null
    };
    return entry;
  }

  async refreshTokens(entry: LessonEntry, account: Account): Promise<void> {    const body = JSON.stringify({ lessonId: entry.lessonId, source: 21, joinIfNotIn: true });
    const response = await this.send('/api/v3/lesson/checkin', http.RequestMethod.POST,
      account.cookie, '', body, SITE + '/lesson/fullscreen/v3/', account.uid, true);
    const env = JSON.parse(this.text(response)) as CheckinEnvelope;
    if (env.code !== 0) {
      throw new ApiError('课堂令牌刷新失败');
    }
    if (env.data !== undefined && env.data !== null) {
      const token = env.data.lessonToken !== undefined ? env.data.lessonToken : env.data.lesson_token;
      if (token !== undefined && token.length > 0) {
        entry.lessonToken = token;
      }
    }
    const bearer = this.headerValue(response, 'set-auth');
    if (bearer.length > 0) {
      entry.bearer = bearer;
    }
  }

  async presentation(presentationId: string, entry: LessonEntry, account: Account): Promise<Presentation> {
    if (!/^[0-9]{1,24}$/.test(presentationId)) {
      throw new ApiError('课件编号无效');
    }
    const response = await this.send('/api/v3/lesson/presentation/fetch?presentation_id=' + presentationId,
      http.RequestMethod.GET, account.cookie, entry.bearer, '',
      SITE + '/lesson/fullscreen/v3/' + entry.lessonId, account.uid, true);
    const text = this.text(response);
    const env = JSON.parse(text) as PresentationEnvelope;
    if (env.code === 50000 || response.responseCode === 401) {
      throw new ApiError('课堂令牌已失效');
    }
    if (env.code !== 0 || env.data === undefined || env.data === null) {
      throw new ApiError('无法加载课件（' + env.code + '）');
    }
    const data: PresentationData = env.data;
    const title = data.title !== undefined && data.title.length > 0 ? data.title : data.Title;
    const rows: SlideRow[] = data.slides !== undefined && data.slides !== null ? data.slides : data.Slides;
    const presentation: Presentation = {
      id: presentationId,
      title: title !== undefined && title.length > 0 ? title : '课堂课件',
      slides: this.parseSlides(rows)
    };
    return presentation;
  }

  private parseSlides(rows: SlideRow[]): Slide[] {
    const slides: Slide[] = [];
    if (rows === undefined || rows === null) {
      return slides;
    }
    for (const row of rows) {
      let cover = row.Cover !== undefined && row.Cover.length > 0 ? row.Cover : row.cover;
      if (cover === undefined || cover.length === 0) {
        cover = row.cover_url;
      }
      if (cover === undefined || cover.length === 0 || cover.startsWith('rain://')) {
        continue;
      }
      if (cover.startsWith('//')) {
        cover = 'https:' + cover;
      } else if (!cover.startsWith('http')) {
        cover = 'https://qn-scd1.yuketang.cn/' + (cover.startsWith('/') ? cover.substring(1) : cover);
      }
      let id = row.lessonSlideID !== undefined && row.lessonSlideID.length > 0 ? row.lessonSlideID : row.lessonSlideId;
      if (id === undefined || id.length === 0) {
        id = row.id;
      }
      if (id === undefined) {
        id = row.slide_id;
      }
      const node = row.Problem !== undefined && row.Problem !== null ? row.Problem :
        (row.problem !== undefined && row.problem !== null ? row.problem : row.problemData);
      const slideIndex = row.index !== undefined && row.index !== null
        ? Number(row.index) : slides.length + 1;
      const slide: Slide = {
        id: id === undefined ? '' : id,
        index: slideIndex,
        cover: cover,
        problem: this.parseProblem(node, cover)
      };
      slides.push(slide);
    }
    return slides;
  }

  /** 兜底：网页版接口返回当前放映的课件 id。 */
  async lessonInfoId(lessonId: string, entry: LessonEntry, account: Account): Promise<string> {
    const response = await this.send('/v/lesson/lesson_info_v2?lesson_id=' + lessonId,
      http.RequestMethod.GET, account.cookie, entry.bearer, '',
      SITE + '/lesson/fullscreen/v3/' + lessonId, account.uid, false);
    const text = this.text(response);
    try {
      const root = JSON.parse(text) as Record<string, Object>;
      const data = root['data'];
      if (data === undefined || data === null) {
        return '';
      }
      const payload = data as Record<string, Object>;
      const active = payload['activePresentationID'] !== undefined
        ? payload['activePresentationID'] : payload['active_presentation_id'];
      if (active !== undefined && active !== null) {
        return active.toString();
      }
      const rows = payload['presentationList'] !== undefined
        ? payload['presentationList'] : payload['presentation_list'];
      if (rows !== undefined && rows !== null && Array.isArray(rows)) {
        const list = rows as Record<string, Object>[];
        if (list.length > 0) {
          const first = list[0];
          const id = first['id'] !== undefined ? first['id'] : first['presentation_id'];
          if (id !== undefined && id !== null) {
            return id.toString();
          }
        }
      }
    } catch (error) {
      return '';
    }
    return '';
  }

  parseProblem(node: Object, cover: string): Problem | null {
    if (node === undefined || node === null) {
      return null;
    }
    const raw = node as ProblemNode;
    let id = raw.ProblemID !== undefined ? raw.ProblemID : raw.problemID;
    if (id === undefined || id.length === 0) {
      id = raw.problemId;
    }
    if (id === undefined || id.length === 0) {
      id = raw.problemid;
    }
    if (id === undefined || id.length === 0) {
      id = raw.prob;
    }
    if (id === undefined || id.length === 0) {
      id = raw.id;
    }
    if (id === undefined || id.length === 0) {
      return null;
    }
    const typeName = raw.Type !== undefined ? raw.Type : (raw.type !== undefined ? raw.type : raw.problemType);
    let body = raw.Body !== undefined ? raw.Body : raw.body;
    if (body === undefined || body.length === 0) {
      body = raw.Content !== undefined ? raw.Content : raw.content;
    }
    if (body === undefined || body.length === 0) {
      body = raw.Title !== undefined ? raw.Title : raw.title;
    }
    const dt = raw.Dt !== undefined ? raw.Dt : (raw.dt !== undefined ? raw.dt : raw.Timestamp);
    const options: ProblemOption[] = [];
    const bullets = raw.options !== undefined && raw.options !== null ? raw.options :
      (raw.Options !== undefined && raw.Options !== null ? raw.Options : raw.Bullets);
    if (bullets !== undefined && bullets !== null && Array.isArray(bullets)) {
      const list = bullets as Object[];
      for (let i = 0; i < list.length; i++) {
        const item = list[i];
        if (typeof item === 'string') {
          const option: ProblemOption = { label: this.letter(i), text: item as string };
          options.push(option);
        } else {
          const obj = item as Record<string, Object>;
          const labelRaw = obj['label'] !== undefined ? obj['label'] : obj['key'];
          let textRaw = obj['text'] !== undefined ? obj['text'] : obj['value'];
          if (textRaw === undefined) {
            textRaw = obj['content'] !== undefined ? obj['content'] : obj['title'];
          }
          const label = labelRaw !== undefined && labelRaw !== null && labelRaw.toString().length > 0 ?
            labelRaw.toString() : this.letter(i);
          const text = textRaw !== undefined && textRaw !== null ? textRaw.toString() : '';
          const option: ProblemOption = { label: label, text: text };
          options.push(option);
        }
      }
    }
    const problem: Problem = {
      id: id,
      type: this.mapType(typeName === undefined ? '' : typeName as string),
      body: body === undefined ? '' : body,
      options: options,
      dt: dt === undefined ? 0 : dt as number,
      cover: cover,
      limit: raw.Limit !== undefined ? raw.Limit : (raw.limit !== undefined ? raw.limit : 0)
    };
    return problem;
  }

  private mapType(name: string): number {
    if (name.length === 0) {
      return 1;
    }
    const asNumber = Number(name);
    if (!isNaN(asNumber) && asNumber > 0) {
      return asNumber;
    }
    const lower = name.toLowerCase();
    if (lower.indexOf('multi') >= 0) {
      return 2;
    }
    if (lower.indexOf('poll') >= 0) {
      return 3;
    }
    if (lower.indexOf('blank') >= 0 || lower.indexOf('fill') >= 0) {
      return 4;
    }
    if (lower.indexOf('shortanswer') >= 0 || lower.indexOf('subjective') >= 0 || lower.indexOf('essay') >= 0) {
      return 5;
    }
    return 1;
  }

  private letter(index: number): string {
    if (index < 0 || index >= 26) {
      return (index + 1).toString();
    }
    return String.fromCharCode(65 + index);
  }

  async answer(entry: LessonEntry, account: Account, problem: Problem,
    labels: string[], text: string): Promise<AnswerResult> {
    const dt = problem.dt > 0 ? problem.dt : Math.floor(Date.now() / 1000);
    const result: Object = problem.type >= 4 ? text : labels;
    const body = JSON.stringify({ problemId: problem.id, dt: dt, problemType: problem.type, result: result });
    const response = await this.send('/api/v3/lesson/problem/answer', http.RequestMethod.POST,
      account.cookie, entry.bearer, body, SITE + '/lesson/fullscreen/v3/' + entry.lessonId, account.uid, true);
    const env = JSON.parse(this.text(response)) as CheckinEnvelope;
    if (env.code === 50026) {
      return await this.retry(entry, account, problem, result, dt);
    }
    let message = env.msg;
    if (message === undefined || message.length === 0) {
      message = env.message;
    }
    if (env.code === 0) {
      return { code: 0, message: '作答已提交' };
    }
    if (env.code === 50028) {
      return { code: env.code, message: '该题已在其他端作答' };
    }
    return { code: env.code, message: message.length > 0 ? message : '答题失败（' + env.code + '）' };
  }

  private async retry(entry: LessonEntry, account: Account, problem: Problem,
    result: Object, dt: number): Promise<AnswerResult> {
    const item: Record<string, Object> = {
      'problemId': problem.id,
      'dt': dt,
      'problemType': problem.type,
      'result': result
    };
    const body = JSON.stringify({ problems: [item] });
    const response = await this.send('/api/v3/lesson/problem/retry', http.RequestMethod.POST,
      account.cookie, entry.bearer, body, SITE + '/lesson/fullscreen/v3/' + entry.lessonId, account.uid, true);
    const env = JSON.parse(this.text(response)) as CheckinEnvelope;
    if (env.code === 0) {
      return { code: 0, message: '作答补交成功' };
    }
    if (env.code === 50028) {
      return { code: env.code, message: '该题已在其他端作答' };
    }
    let message = env.msg;
    if (message === undefined || message.length === 0) {
      message = env.message;
    }
    return { code: env.code, message: message.length > 0 ? message : '补交失败（' + env.code + '）' };
  }

  private checkinMessage(code: number): string {
    if (code === 50070) {
      return '课堂平台要求扫描动态二维码，请按教师要求扫码';
    }
    if (code === 50004) {
      return '课堂已结束';
    }
    if (code === 401 || code === 403 || code === 50000) {
      return '未获授权，请在课堂页面检查登录与操作要求（' + code + '）';
    }
    return '课堂平台未接受该操作（' + code + '）';
  }

  async qrPreInfo(): Promise<QrInfo> {
    const response = await this.send('/api/v3/user/login/pre-info', http.RequestMethod.GET, '', '', '', '');
    this.pendingCookies = this.mergeCookies('', response);
    hilog.info(0x0000, 'Hyacinthus', 'pre-info cookieKeys=%{public}s', this.cookieKeys(this.pendingCookies));
    const env = JSON.parse(this.text(response)) as QrEnvelope;
    if (env.code !== 0 || env.data === undefined || env.data === null) {
      throw new ApiError('无法生成登录二维码（' + env.code + '）');
    }
    const image = env.data.qrImage !== undefined && env.data.qrImage.length > 0 ? env.data.qrImage : env.data.qr_image;
    if (env.data.token.length === 0 || image === undefined || image.length === 0) {
      throw new ApiError('登录二维码数据为空');
    }
    const info: QrInfo = { token: env.data.token, image: image };
    return info;
  }

  async pollLogin(token: string): Promise<LoginResult | null> {
    const body = JSON.stringify({ token: token });
    const response = await this.send('/api/v3/user/login', http.RequestMethod.POST, '', '', body, '');
    const env = JSON.parse(this.text(response)) as QrEnvelope;
    hilog.info(0x0000, 'Hyacinthus', 'poll login code=%{public}d http=%{public}d', env.code, response.responseCode);
    if (env.code === 0) {
      const cookie = this.mergeCookies(this.pendingCookies, response);
      hilog.info(0x0000, 'Hyacinthus', 'login cookie length=%{public}d keys=%{public}s',
        cookie.length, this.cookieKeys(cookie));
      if (cookie.length === 0) {
        throw new ApiError('登录未返回会话 Cookie，请重新扫码');
      }
      // 登录响应本身可能已带 user_id；资料接口只是补充信息，失败不应让整次登录作废。
      let uid = '';
      let name = '';
      let school = '';
      if (env.data !== undefined && env.data !== null) {
        const rawId = env.data.user_id !== undefined ? env.data.user_id : env.data.id;
        if (rawId !== undefined && rawId !== null) {
          uid = rawId.toString();
        }
        const rawName = env.data.name !== undefined ? env.data.name : env.data.nickname;
        if (rawName !== undefined && rawName !== null) {
          name = rawName.toString();
        }
      }
      try {
        const profile = await this.profile(cookie);
        uid = profile.uid;
        name = profile.name;
        school = profile.school;
        hilog.info(0x0000, 'Hyacinthus', 'login profile uid=%{public}s', profile.uid);
      } catch (error) {
        hilog.warn(0x0000, 'Hyacinthus', 'login profile failed: %{public}s', (error as Error).message);
        if (!/^[0-9]{1,24}$/.test(uid)) {
          throw new ApiError('登录成功但无法确认账号，请重新扫码');
        }
      }
      const result: LoginResult = { cookie: cookie, uid: uid, name: name, school: school };
      return result;
    }
    if (env.code === 50400) {
      throw new ApiError('二维码已过期，请刷新');
    }
    if (env.code === 50001 || env.code === 50002 || env.code === 50000) {
      return null;
    }
    throw new ApiError('登录失败（' + env.code + '）');
  }

  // ---------- 位置确认 ----------

  private geoPath(name: string, entry: LessonEntry, extra: string): string {
    let query = 'lesson_id=' + entry.lessonId + '&lessonId=' + entry.lessonId;
    if (extra.length > 0) {
      query += '&' + extra;
    }
    return '/api/v3/lesson/location-checkin/' + name + '?' + query;
  }

  async geoState(entry: LessonEntry, account: Account): Promise<GeoState> {
    const response = await this.send(this.geoPath('teacher-state', entry, ''), http.RequestMethod.GET,
      account.cookie, entry.bearer, '', SITE + '/lesson/fullscreen/v3/' + entry.lessonId);
    const env = JSON.parse(this.text(response)) as ApiEnvelopeLike;
    const fallback: GeoState = {
      active: false, centerLat: 0, centerLng: 0, radius: 0, endMs: 0, message: '老师未开启位置确认或已结束'
    };
    if (env.code !== 0 || env.data === undefined || env.data === null) {
      fallback.message = env.code === 0 ? fallback.message : '无法获取位置确认状态（' + env.code + '）';
      return fallback;
    }
    const data = env.data as GeoData;
    const session = data.session !== undefined && data.session !== null ? data.session : data;
    const radius = session.radiusM !== undefined ? session.radiusM : session.radius;
    const endMs = session.endMs !== undefined ? session.endMs : session.endTime;
    const status = session.status === undefined ? '' : session.status;
    const lat = session.centerLat !== undefined ? session.centerLat : session.latitude;
    const lng = session.centerLng !== undefined ? session.centerLng : session.longitude;
    const active = lat !== 0 && lng !== 0 && radius > 0 && (endMs === 0 || endMs > Date.now()) && status !== 'ended';
    return {
      active: active, centerLat: lat, centerLng: lng, radius: radius, endMs: endMs,
      message: active ? '' : '老师未开启位置确认或已结束'
    };
  }

  async geoEligibility(entry: LessonEntry, account: Account): Promise<GeoResponse> {
    const response = await this.send(this.geoPath('eligibility', entry, ''), http.RequestMethod.GET,
      account.cookie, entry.bearer, '', SITE + '/lesson/fullscreen/v3/' + entry.lessonId);
    return this.toGeoResponse(response);
  }

  async geoPreview(entry: LessonEntry, account: Account, lat: number, lng: number): Promise<GeoResponse> {
    const extra = 'lat=' + lat + '&lng=' + lng + '&latitude=' + lat + '&longitude=' + lng;
    const response = await this.send(this.geoPath('preview', entry, extra), http.RequestMethod.GET,
      account.cookie, entry.bearer, '', SITE + '/lesson/fullscreen/v3/' + entry.lessonId);
    return this.toGeoResponse(response);
  }

  async geoSubmit(entry: LessonEntry, account: Account, lat: number, lng: number,
    accuracy: number, address: string): Promise<GeoResponse> {
    const body = JSON.stringify({
      lessonId: entry.lessonId, latitude: lat, longitude: lng, accuracy: accuracy, address: address
    });
    const response = await this.send(this.geoPath('submit', entry, ''), http.RequestMethod.POST,
      account.cookie, entry.bearer, body, SITE + '/lesson/fullscreen/v3/' + entry.lessonId);
    return this.toGeoResponse(response);
  }

  private toGeoResponse(response: http.HttpResponse): GeoResponse {
    let code = -1;
    let message = '';
    try {
      const env = JSON.parse(this.text(response)) as ApiEnvelopeLike;
      code = env.code;
      message = env.message !== undefined ? env.message : env.msg;
    } catch (error) {
      message = '';
    }
    return { status: response.responseCode, code: code, message: message };
  }
}

interface ApiEnvelopeLike {
  code: number;
  msg: string;
  message: string;
  data: Object;
}

interface GeoSession {
  centerLat: number;
  centerLng: number;
  latitude: number;
  longitude: number;
  radiusM: number;
  radius: number;
  endMs: number;
  endTime: number;
  status: string;
}

interface GeoData {
  session: GeoSession;
  centerLat: number;
  centerLng: number;
  latitude: number;
  longitude: number;
  radiusM: number;
  radius: number;
  endMs: number;
  endTime: number;
  status: string;
}
