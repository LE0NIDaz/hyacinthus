import { router, promptAction } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common, abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import { geoLocationManager } from '@kit.LocationKit';
import { DynamicQrError, YktApi } from '../common/Api';
import { CloudClient, CloudJob } from '../common/CloudClient';
import { scanBarcode } from '@kit.ScanKit';
import { CacheStore, CachedInfo } from '../common/FileCache';
import { Store } from '../common/Store';
import { Account, Lesson, LessonEntry, Presentation, QrInfo } from '../common/Models';

@Entry
@Component
struct Index {
  @State lessons: Lesson[] = [];
  @State statusText: string = '';
  @State busy: boolean = false;
  @State signingId: string = '';
  @State accounts: Account[] = [];
  @State activeUid: string = '';
  @State activeName: string = '';
  @State showLogin: boolean = false;
  @State qrImage: string = '';
  @State loginStatus: string = '';
  @State showGeo: boolean = false;
  @State geoTitle: string = '';
  @State geoStatus: string = '';
  @State geoDetail: string = '';
  @State cached: CachedInfo[] = [];
  @State currentTab: number = 0;
  @State cloudStatus: string = '未登录';
  @State cloudReady: boolean = false;
  @State aiAuto: boolean = false;

  private store: Store = Store.shared();
  private context: common.UIAbilityContext | null = null;
  private loginTimer: number = -1;
  private loginGeneration: number = 0;
  private geoEntry: LessonEntry | null = null;
  /** 课堂列表请求序号与所属账号：切号后丢弃旧请求结果。 */
  private lessonsToken: number = 0;
  private lessonsAccount: string = '';

  aboutToAppear(): void {
    this.bootstrap();
  }

  aboutToDisappear(): void {
    this.stopLoginPolling();
  }

  private async bootstrap(): Promise<void> {
    const context = getContext(this) as common.UIAbilityContext;
    this.context = context;
    await this.store.init(context);
    await CloudClient.shared().init(context);
    this.syncAccounts();
    this.refreshCache();
    await this.refreshCloudState();
    if (this.store.active() !== null) {
      await this.refreshLessons();
      const account = this.store.active();
      if (account !== null && !await CloudClient.shared().consentDecided(account.uid)) {
        this.showConsentDialog();
      }
    } else {
      this.statusText = '请先在「设置」里扫码登录';
    }
  }

  private refreshCache(): void {
    const context = this.context;
    if (context === null) {
      return;
    }
    this.cached = CacheStore.list(context);
  }

  private timeText(millis: number): string {
    const date = new Date(millis);
    const pad = (value: number): string => value < 10 ? '0' + value : value.toString();
    return (date.getMonth() + 1) + '-' + pad(date.getDate()) + ' ' +
      pad(date.getHours()) + ':' + pad(date.getMinutes());
  }

  private syncAccounts(): void {
    this.accounts = this.store.accounts.slice();
    this.activeUid = this.store.activeUid;
    const account = this.store.active();
    this.activeName = account === null ? '' : (account.name.length > 0 ? account.name : account.uid);
  }

  private switchAccount(uid: string): void {
    this.store.activate(uid).then(() => {
      this.syncAccounts();
      this.lessonsToken++;
      this.lessonsAccount = '';
      this.lessons = [];
      this.statusText = '';
      this.refreshLessons();
      this.ensureCloudConsent();
      promptAction.showToast({ message: '已切换账号' });
    });
  }

  /** 新账号或从未选择过共享方式时补一次授权询问，否则该账号不会进入云端代签池。 */
  private async ensureCloudConsent(): Promise<void> {
    const account = this.store.active();
    if (account === null) {
      return;
    }
    if (!await CloudClient.shared().consentDecided(account.uid)) {
      this.showConsentDialog();
    }
  }

  private deleteAccount(uid: string): void {
    this.store.remove(uid).then(() => {
      this.syncAccounts();
      this.lessonsToken++;
      this.lessonsAccount = '';
      this.lessons = [];
      this.statusText = '';
      if (this.store.active() !== null) {
        this.refreshLessons();
      } else {
        this.statusText = '请先在「设置」里扫码登录';
      }
      promptAction.showToast({ message: '已删除账号' });
    });
  }

  private async refreshLessons(): Promise<void> {
    const account = this.store.active();
    if (account === null) {
      this.statusText = '请先在「设置」里扫码登录';
      return;
    }
    const token = this.lessonsToken + 1;
    this.lessonsToken = token;
    this.busy = true;
    this.statusText = '正在读取课堂…';
    try {
      const rows = await YktApi.shared().activeLessons(account.cookie);
      // 切号后旧请求可能晚到：只接受当前账号、最新一次请求的结果
      if (token !== this.lessonsToken || this.store.active()?.uid !== account.uid) {
        return;
      }
      this.lessons = rows;
      this.lessonsAccount = account.uid;
      this.statusText = '';
      await this.syncCloudAll();
    } catch (error) {
      if (token !== this.lessonsToken || this.store.active()?.uid !== account.uid) {
        return;
      }
      this.statusText = (error as Error).message;
    } finally {
      this.busy = false;
    }
  }

  private async refreshCloudState(): Promise<void> {
    const account = this.store.active();
    if (account === null) {
      this.cloudStatus = '未登录';
      this.cloudReady = false;
      this.aiAuto = false;
      return;
    }
    const agreed = await CloudClient.shared().consentAgreed(account.uid);
    const registered = await CloudClient.shared().registered(account.uid);
    if (agreed) {
      this.cloudStatus = registered ? '已共享到云端' : '已同意共享，等待同步…';
    } else if (await CloudClient.shared().consentDecided(account.uid)) {
      this.cloudStatus = '仅本地模式';
    } else {
      this.cloudStatus = '尚未选择共享方式';
    }
    this.cloudReady = agreed && registered;
    this.aiAuto = await CloudClient.shared().aiAuto(account.uid);
  }

  private classroomIds(lessons: Lesson[]): string[] {
    const ids: string[] = [];
    for (const lesson of lessons) {
      ids.push(lesson.id);
      const classroomId = lesson.classroomId;
      if (classroomId !== undefined && classroomId.length > 0) {
        ids.push(classroomId);
      }
    }
    return ids;
  }

  /** 把本机所有已授权账号的课堂池同步到云端。 */
  private async syncCloudAll(): Promise<void> {
    const active = this.store.active();
    // 当前账号看到的课堂要让本机所有账号都登记：
    // 同一台设备上的小号往往还没进过这节课，各自拉 on-lesson 会拿到空列表，导致代签池漏人。
    const activeIds = this.classroomIds(this.lessons);
    for (const account of this.store.accounts) {
      if (!await CloudClient.shared().consentAgreed(account.uid)) {
        continue;
      }
      const ids: string[] = activeIds.slice();
      if (active === null || account.uid !== active.uid) {
        try {
          const own = this.classroomIds(await YktApi.shared().activeLessons(account.cookie));
          for (const id of own) {
            if (ids.indexOf(id) < 0) {
              ids.push(id);
            }
          }
        } catch (error) {
          hilog.warn(0x0000, 'Hyacinthus', 'cloud sync %{public}s: own lessons failed %{public}s',
            account.uid, (error as Error).message);
        }
      }
      // 即使当前没有进行中的课堂也要注册：先拿到 clientToken，课堂列表由服务端按 Cookie 刷新。
      try {
        await CloudClient.shared().syncSession(account, ids);
        hilog.info(0x0000, 'Hyacinthus', 'cloud sync ok %{public}s rooms=%{public}d',
          account.uid, ids.length);
      } catch (error) {
        // 网络恢复后再同步
        hilog.warn(0x0000, 'Hyacinthus', 'cloud sync failed %{public}s: %{public}s',
          account.uid, (error as Error).message);
      }
    }
    await this.refreshCloudState();
  }

  private showConsentDialog(): void {
    const account = this.store.active();
    if (account === null) {
      return;
    }
    promptAction.showDialog({
      title: '云端共享说明',
      message: '开启共享后：\n\n'
        + '• 当前账号的雨课堂会话会被加密保存在自建服务；\n'
        + '• 同学扫到动态码时，云端会为同课堂成员自动签到；\n'
        + '• 共享会话可解锁 AI 辅助答题；\n'
        + '• 每次登录或切换账号都会自动同步最新会话；\n'
        + '• 可随时撤回，撤回后只保留本地功能。\n\n'
        + '不同意也可以继续使用本机签到、课件和 PDF 导出。',
      buttons: [
        { text: '仅本地', color: '#666666' },
        { text: '同意共享', color: '#5B3FD9' }
      ]
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      const agree = result.index === 1;
      CloudClient.shared().setConsent(account.uid, agree).then(() => {
        this.refreshCloudState();
        if (agree) {
          this.syncCloudAll();
        }
      });
    }).catch(() => {
    });
  }

  private async enterLesson(lesson: Lesson): Promise<void> {
    const account = this.store.active();
    if (account === null) {
      promptAction.showToast({ message: '请先扫码登录' });
      return;
    }
    // 列表还是上一个账号的：不拿新账号的会话去签旧账号的课堂
    if (this.lessonsAccount.length > 0 && this.lessonsAccount !== account.uid) {
      promptAction.showToast({ message: '账号已切换，正在刷新课堂' });
      this.refreshLessons();
      return;
    }
    this.signingId = lesson.id;
    try {
      const entry = await YktApi.shared().checkin(lesson.id, account);
      this.store.entries.set(lesson.id, entry);
      router.pushUrl({ url: 'pages/LessonPage', params: { lessonId: lesson.id } });
    } catch (error) {
      if (error instanceof DynamicQrError) {
        await this.startDynamicScan(lesson);
      } else {
        promptAction.showToast({ message: (error as Error).message });
      }
    } finally {
      this.signingId = '';
    }
  }

  private async signIn(lesson: Lesson): Promise<void> {
    const account = this.store.active();
    if (account === null) {
      promptAction.showToast({ message: '请先扫码登录' });
      return;
    }
    this.signingId = lesson.id;
    try {
      if (await CloudClient.shared().registered(account.uid)) {
        try {
          const checkin = await CloudClient.shared().lastCheckin(account.uid);
          if (checkin !== null && checkin.ok && checkin.classroomId === lesson.id
            && Date.now() - checkin.at < 15 * 60 * 1000) {
            this.showCheckedInDialog(lesson);
            return;
          }
        } catch (error) {
          // 云端状态未知，继续本机签到
        }
      }
      const entry = await YktApi.shared().checkin(lesson.id, account);
      this.store.entries.set(lesson.id, entry);
      promptAction.showToast({ message: '已进入课堂' });
    } catch (error) {
      if (error instanceof DynamicQrError) {
        await this.startDynamicScan(lesson);
      } else {
        promptAction.showToast({ message: (error as Error).message });
      }
    } finally {
      this.signingId = '';
    }
  }

  private async revokeCloud(): Promise<void> {
    const account = this.store.active();
    if (account === null) {
      return;
    }
    try {
      await CloudClient.shared().setAiAuto(account.uid, false);
    } catch (error) {
      // 离线时仅收回本机令牌
    }
    await CloudClient.shared().revokeServer(account.uid);
    await CloudClient.shared().revoke(account.uid);
    await this.refreshCloudState();
    promptAction.showToast({ message: '已撤回云端共享' });
  }

  private async setAiAuto(enabled: boolean): Promise<void> {
    const account = this.store.active();
    if (account === null || !this.cloudReady) {
      return;
    }
    this.aiAuto = enabled;
    await CloudClient.shared().setAiAuto(account.uid, enabled);
    promptAction.showToast({ message: enabled ? '已开启云端自动答题' : '已关闭云端自动答题' });
  }

  private openRepo(): void {
    const context = this.context;
    if (context === null) {
      return;
    }
    context.openLink('https://github.com/ZYTEric/hyacinthus')
      .catch(() => {
        promptAction.showToast({ message: '无法打开浏览器' });
      });
  }

  private showCheckedInDialog(lesson: Lesson): void {
    promptAction.showDialog({
      title: '已签到',
      message: '云端已为当前账号完成签到。',
      buttons: [
        { text: '知道了', color: '#666666' },
        { text: '仍要扫码签到', color: '#5B3FD9' }
      ]
    }).then((result: promptAction.ShowDialogSuccessResponse) => {
      if (result.index === 1) {
        this.startDynamicScan(lesson);
      }
    }).catch(() => {
    });
  }

  /** 调用系统扫码，扫到动态码后先让云端 fan-out；多人未完成时提示再扫下一张新码。 */
  private async startDynamicScan(lesson: Lesson): Promise<void> {
    const account = this.store.active();
    const context = this.context;
    if (account === null || context === null) {
      return;
    }
    const uid = account.uid;
    let cloud = await CloudClient.shared().registered(uid);
    // 发起共享前把「当前课堂」写进本机所有已授权账号的云端池：
    // 其他账号往往还没进过这节课，按自己的 on-lesson 同步会漏掉它，fan-out 就只能签到自己。
    const ids = this.classroomIds(this.lessons);
    if (ids.indexOf(lesson.id) < 0) {
      ids.push(lesson.id);
    }
    if (lesson.classroomId !== undefined && lesson.classroomId.length > 0
      && ids.indexOf(lesson.classroomId) < 0) {
      ids.push(lesson.classroomId);
    }
    for (const member of this.store.accounts) {
      if (!await CloudClient.shared().consentAgreed(member.uid)) {
        continue;
      }
      try {
        await CloudClient.shared().syncSession(member, ids);
      } catch (error) {
        hilog.warn(0x0000, 'Hyacinthus', 'cloud presync %{public}s failed: %{public}s',
          member.uid, (error as Error).message);
      }
    }
    cloud = await CloudClient.shared().registered(uid);
    let lastCode = '';
    for (let round = 0; round < 5; round++) {
      let code = '';
      try {
        const result = await scanBarcode.startScanForResult(context);
        code = result.originalValue;
      } catch (error) {
        return;
      }
      if (code.length === 0 || !code.includes('/api/v3/lesson/check-in/dynamic-qr-code')) {
        promptAction.showToast({ message: '不是课堂动态码' });
        return;
      }
      if (code === lastCode) {
        promptAction.showToast({ message: '请等二维码刷新后再扫' });
        continue;
      }
      lastCode = code;
      this.busy = true;
      this.statusText = '签到中…';
      let jobId = '';
      try {
        jobId = await CloudClient.shared().postQr(uid, lesson.id, code);
      } catch (error) {
        // 云端 fan-out 失败时走本机兜底
      }
      // 本机账号没进云端代签池时，云端任务里不会有它，必须自己直接签；
      // 云端仍会按课堂池给其他账号代签，保证「一人扫码，全课堂受益」。
      let localEntry: LessonEntry | null = null;
      if (!cloud) {
        try {
          localEntry = await YktApi.shared().joinByDynamicQr(code, account);
        } catch (error) {
          hilog.warn(0x0000, 'Hyacinthus', 'local join failed: %{public}s',
            (error as Error).message);
        }
      }
      let job: CloudJob | null = null;
      if (jobId.length > 0) {
        for (let i = 0; i < 15; i++) {
          await new Promise<void>((resolve) => setTimeout(() => resolve(), 500));
          try {
            job = await CloudClient.shared().jobStatus(uid, jobId);
            if (job.status !== 'running') {
              break;
            }
          } catch (error) {
            break;
          }
        }
      }
      const total = job === null ? 0 : job.total;
      const ok = job === null ? 0 : job.ok;
      if (job !== null && (total === 0 || ok >= total)) {
        this.busy = false;
        this.statusText = '';
        promptAction.showToast({
          message: total > 0 ? '扫码完成 · 云端 ' + ok + '/' + total : '扫码完成'
        });
        if (localEntry !== null) {
          this.store.entries.set(lesson.id, localEntry);
          router.pushUrl({ url: 'pages/LessonPage', params: { lessonId: lesson.id } });
        } else {
          await this.enterAfterCloudCheckin(lesson, account);
        }
        return;
      }
      if (jobId.length === 0 || job === null) {
        try {
          const entry: LessonEntry = localEntry !== null
            ? localEntry : await YktApi.shared().joinByDynamicQr(code, account);
          this.store.entries.set(lesson.id, entry);
          this.busy = false;
          this.statusText = '';
          promptAction.showToast({ message: '扫码完成' });
          router.pushUrl({ url: 'pages/LessonPage', params: { lessonId: lesson.id } });
          return;
        } catch (error) {
          // 本机也失败，继续尝试下一张码
        }
      }
      this.busy = false;
      this.statusText = '';
      if (round < 4) {
        promptAction.showToast({ message: '云端 ' + ok + '/' + total + '，请继续扫下一张新二维码' });
      }
    }
    promptAction.showToast({ message: '仍有账号未签到，可稍后重试' });
  }

  /** 云端已为该账号签到，补取课堂 entry 后进入。 */
  private async enterAfterCloudCheckin(lesson: Lesson, account: Account): Promise<void> {
    try {
      const entry = await YktApi.shared().checkin(lesson.id, account);
      this.store.entries.set(lesson.id, entry);
      router.pushUrl({ url: 'pages/LessonPage', params: { lessonId: lesson.id } });
    } catch (error) {
      promptAction.showToast({ message: '已签到，请重新进入课堂' });
    }
  }

  // ---------------- 扫码登录 ----------------

  private startLogin(): void {
    this.stopLoginPolling();
    this.loginGeneration = this.loginGeneration + 1;
    const generation = this.loginGeneration;
    this.showLogin = true;
    this.qrImage = '';
    this.loginStatus = '正在生成二维码…';
    YktApi.shared().qrPreInfo().then((info: QrInfo) => {
      if (generation !== this.loginGeneration) {
        return;
      }
      this.qrImage = this.normalizeQr(info.image);
      this.loginStatus = '请用课堂 App 扫码';
      this.pollLogin(info.token, generation);
    }).catch((error: Error) => {
      if (generation !== this.loginGeneration) {
        return;
      }
      this.loginStatus = error.message;
    });
  }

  private normalizeQr(image: string): string {
    if (image.startsWith('data:') || image.startsWith('http')) {
      return image;
    }
    return 'data:image/png;base64,' + image;
  }

  private pollLogin(token: string, generation: number): void {
    this.clearLoginTimer();
    let busy = false;
    this.loginTimer = setInterval(() => {
      if (busy) {
        return;
      }
      busy = true;
      YktApi.shared().pollLogin(token).then((result) => {
        busy = false;
        if (generation !== this.loginGeneration) {
          return;
        }
        if (result === null) {
          return;
        }
        this.clearLoginTimer();
        const account: Account = {
          uid: result.uid, name: result.name, school: result.school, cookie: result.cookie
        };
        this.store.saveAccount(account).then(() => {
          if (generation !== this.loginGeneration) {
            return;
          }
          this.showLogin = false;
          this.syncAccounts();
          this.refreshLessons();
          this.ensureCloudConsent();
          promptAction.showToast({ message: '登录成功' });
        }).catch((error: Error) => {
          // 保存失败（例如密钥库异常）不能静默：否则扫码后界面毫无反应。
          this.loginStatus = '登录信息保存失败：' + error.message;
          this.stopLoginPolling();
        });
      }).catch((error: Error) => {
        busy = false;
        if (generation !== this.loginGeneration) {
          return;
        }
        this.loginStatus = error.message;
        this.stopLoginPolling();
      });
    }, 1500);
  }

  private clearLoginTimer(): void {
    if (this.loginTimer !== -1) {
      clearInterval(this.loginTimer);
      this.loginTimer = -1;
    }
  }

  private stopLoginPolling(): void {
    this.loginGeneration = this.loginGeneration + 1;
    this.clearLoginTimer();
  }

  // ---------------- 位置确认 ----------------

  private async openGeo(lesson: Lesson): Promise<void> {
    const account = this.store.active();
    if (account === null) {
      promptAction.showToast({ message: '请先扫码登录' });
      return;
    }
    this.geoTitle = lesson.title;
    this.geoStatus = '正在获取课堂状态…';
    this.geoDetail = '';
    this.showGeo = true;
    this.busy = true;
    try {
      const entry = await YktApi.shared().checkin(lesson.id, account);
      this.geoEntry = entry;
      const state = await YktApi.shared().geoState(entry, account);
      if (!state.active) {
        this.geoStatus = state.message;
        return;
      }
      this.geoStatus = '正在检查课堂资格…';
      const eligibility = await YktApi.shared().geoEligibility(entry, account);
      if (eligibility.code !== 0) {
        this.geoStatus = eligibility.message.length > 0 ? eligibility.message : '课堂资格校验失败';
        return;
      }
      this.geoStatus = '正在获取定位…';
      const location = await this.locate();
      const lat = location.latitude;
      const lng = location.longitude;
      const accuracy = location.accuracy;
      const distance = this.distance(lat, lng, state.centerLat, state.centerLng);
      this.geoDetail = '当前位置 ' + lat.toFixed(6) + ', ' + lng.toFixed(6) +
        '（精度约 ' + accuracy.toFixed(0) + ' 米）\n距课堂中心约 ' + distance.toFixed(0) +
        ' 米，允许范围 ' + state.radius + ' 米';
      this.geoStatus = '正在校验课堂范围…';
      await YktApi.shared().geoPreview(entry, account, lat, lng);
      if (distance > state.radius) {
        this.geoStatus = '未进入课堂范围（距离 ' + distance.toFixed(0) + ' 米，范围 ' + state.radius + ' 米）';
        return;
      }
      this.geoStatus = '正在提交…';
      const result = await YktApi.shared().geoSubmit(entry, account, lat, lng, accuracy, '');
      if (result.code === 0) {
        this.geoStatus = '已进入课堂';
        this.geoDetail = '位置 ' + lat.toFixed(6) + ', ' + lng.toFixed(6) +
          '\n距中心 ' + distance.toFixed(0) + ' 米';
      } else {
        this.geoStatus = result.message.length > 0 ? result.message : '提交失败（HTTP ' + result.status + '）';
      }
    } catch (error) {
      this.geoStatus = (error as Error).message;
    } finally {
      this.busy = false;
    }
  }

  private async locate(): Promise<geoLocationManager.Location> {
    const context = getContext(this) as common.UIAbilityContext;
    const permissions: Permissions[] = ['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION'];
    const atManager = abilityAccessCtrl.createAtManager();
    const result = await atManager.requestPermissionsFromUser(context, permissions);
    let granted = false;
    for (const code of result.authResults) {
      if (code === 0) {
        granted = true;
      }
    }
    if (!granted) {
      throw new Error('未授予定位权限，无法完成位置确认');
    }
    const request: geoLocationManager.CurrentLocationRequest = {
      priority: geoLocationManager.LocationRequestPriority.FIRST_FIX,
      scenario: geoLocationManager.LocationRequestScenario.UNSET,
      timeoutMs: 15000,
      maxAccuracy: 200
    };
    return await geoLocationManager.getCurrentLocation(request);
  }

  private distance(lat1: number, lng1: number, lat2: number, lng2: number): number {
    const earth = 6371000;
    const rad = Math.PI / 180;
    const dLat = (lat2 - lat1) * rad;
    const dLng = (lng2 - lng1) * rad;
    const a = Math.sin(dLat / 2) * Math.sin(dLat / 2) +
      Math.cos(lat1 * rad) * Math.cos(lat2 * rad) * Math.sin(dLng / 2) * Math.sin(dLng / 2);
    return earth * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
  }

  private cachedIds(): string[] {
    const ids: string[] = [];
    this.store.presentations.forEach((value: Presentation, key: string) => {
      ids.push(key);
    });
    return ids;
  }


  // ---------------- UI ----------------

  @Builder
  LessonCard(lesson: Lesson) {
    Column({ space: 10 }) {
      Text(lesson.title)
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .width('100%')
      Text(lesson.id)
        .fontSize(12)
        .fontColor('#888888')
        .width('100%')
      Row({ space: 10 }) {
        Button(this.signingId === lesson.id ? '进入中…' : '进入课堂')
          .fontSize(14)
          .height(36)
          .onClick(() => {
            this.enterLesson(lesson);
          })
        Button('仅进入课堂')
          .fontSize(14)
          .height(36)
          .backgroundColor('#E8E0FF')
          .fontColor('#5B3FD9')
          .onClick(() => {
            this.signIn(lesson);
          })
        Button('位置确认')
          .fontSize(14)
          .height(36)
          .backgroundColor('#E8E0FF')
          .fontColor('#5B3FD9')
          .onClick(() => {
            this.openGeo(lesson);
          })
      }
      .width('100%')
    }
    .padding(16)
    .width('100%')
    .backgroundColor(Color.White)
    .borderRadius(16)
  }

  @Builder
  LessonsTab() {
    Scroll() {
      Column({ space: 12 }) {
        Row() {
          Text('正在上课').fontSize(22).fontWeight(FontWeight.Bold)
          Blank()
          Button('刷新').fontSize(14).height(32).onClick(() => {
            this.refreshLessons();
          })
        }
        .width('100%')
        .padding({ top: 8 })

        if (this.statusText.length > 0) {
          Text(this.statusText).fontSize(13).fontColor('#888888').width('100%')
        }
        if (this.activeName.length > 0) {
          Text('当前账号：' + this.activeName).fontSize(12).fontColor('#888888').width('100%')
        }
        if (this.busy) {
          LoadingProgress().width(36).height(36).alignSelf(ItemAlign.Center)
        }
        ForEach(this.lessons, (lesson: Lesson) => {
          this.LessonCard(lesson)
        }, (lesson: Lesson) => lesson.id)

        if (this.lessons.length === 0 && !this.busy) {
          Column({ space: 6 }) {
            Text('没有进行中的课堂').fontSize(16).fontWeight(FontWeight.Medium)
            Text('请确认已扫码登录，且老师已经开始授课').fontSize(13).fontColor('#888888')
          }
          .padding(16)
          .width('100%')
          .backgroundColor(Color.White)
          .borderRadius(16)
          .alignItems(HorizontalAlign.Start)
        }
      }
      .padding({ left: 16, right: 16, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .backgroundColor('#F5F5F7')
  }

  @Builder
  CoursewareTab() {
    Scroll() {
      Column({ space: 12 }) {
        Row() {
          Text('课件缓存').fontSize(22).fontWeight(FontWeight.Bold)
          Blank()
          Button('刷新').fontSize(14).height(32).onClick(() => {
            this.refreshCache();
          })
        }
        .width('100%')
        .padding({ top: 8 })

        Text('进入课堂后会自动缓存整份课件，离线也能查看').fontSize(13).fontColor('#888888').width('100%')

        ForEach(this.cached, (item: CachedInfo) => {
          Row({ space: 8 }) {
            Column({ space: 4 }) {
              Text(item.title).fontSize(16).fontWeight(FontWeight.Medium)
              Text(item.count + ' 页 · ' + this.timeText(item.savedAt)).fontSize(12).fontColor('#888888')
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Button('打开').fontSize(13).height(32).onClick(() => {
              router.pushUrl({
                url: 'pages/LessonPage',
                params: { lessonId: item.lessonId, offline: true }
              });
            })
            Button('删除').fontSize(13).height(32)
              .backgroundColor('#FFE9E9').fontColor('#C62828')
              .onClick(() => {
                const context = this.context;
                if (context !== null) {
                  CacheStore.remove(context, item.lessonId);
                  this.refreshCache();
                }
              })
          }
          .padding(16)
          .width('100%')
          .backgroundColor(Color.White)
          .borderRadius(16)
        }, (item: CachedInfo) => item.lessonId)

        if (this.cached.length === 0) {
          Column({ space: 6 }) {
            Text('暂无缓存的课件').fontSize(16).fontWeight(FontWeight.Medium)
            Text('进入任意课堂后会自动缓存').fontSize(13).fontColor('#888888')
          }
          .padding(16)
          .width('100%')
          .backgroundColor(Color.White)
          .borderRadius(16)
          .alignItems(HorizontalAlign.Start)
        }
      }
      .padding({ left: 16, right: 16, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .backgroundColor('#F5F5F7')
  }

  @Builder
  SettingsTab() {
    Scroll() {
      Column({ space: 12 }) {
        Text('设置').fontSize(22).fontWeight(FontWeight.Bold).width('100%').padding({ top: 8 })
        Column({ space: 8 }) {
          Text(this.activeName.length > 0 ? this.activeName : '未登录')
            .fontSize(17).fontWeight(FontWeight.Medium)
          Text(this.activeUid.length > 0 ? ('UID ' + this.activeUid) : '请扫码登录课堂账号')
            .fontSize(12).fontColor('#888888')
          Flex({ wrap: FlexWrap.Wrap }) {
            Button('扫码登录').fontSize(14).height(36).margin({ right: 10, top: 6 }).onClick(() => {
              this.startLogin();
            })
            Button('重新读取课堂').fontSize(14).height(36)
              .backgroundColor('#E8E0FF').fontColor('#5B3FD9')
              .margin({ right: 10, top: 6 })
              .onClick(() => {
                this.refreshLessons();
              })
            Button('清空课件缓存').fontSize(14).height(36)
              .backgroundColor('#F0F0F3').fontColor('#444444')
              .margin({ top: 6 })
              .onClick(() => {
                const context = this.context;
                if (context !== null) {
                  CacheStore.clear(context);
                  this.refreshCache();
                  promptAction.showToast({ message: '已清空课件缓存' });
                }
              })
          }
          .width('100%')
        }
        .padding(16)
        .width('100%')
        .backgroundColor(Color.White)
        .borderRadius(16)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 6 }) {
          Row() {
            Text('账号列表').fontSize(13).fontColor('#888888')
            Blank()
            Button('扫码添加').fontSize(12).height(28).onClick(() => {
              this.startLogin();
            })
          }
          .width('100%')

          ForEach(this.accounts, (account: Account) => {
            Row({ space: 8 }) {
              Column({ space: 2 }) {
                Text(account.name.length > 0 ? account.name : account.uid).fontSize(15)
                Text('UID ' + account.uid).fontSize(11).fontColor('#999999')
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              if (account.uid === this.activeUid) {
                Text('使用中').fontSize(12).fontColor('#5B3FD9')
              } else {
                Button('切换').fontSize(12).height(28).onClick(() => {
                  this.switchAccount(account.uid);
                })
              }
              Button('删除').fontSize(12).height(28)
                .backgroundColor('#FFE9E9').fontColor('#C62828')
                .onClick(() => {
                  this.deleteAccount(account.uid);
                })
            }
            .width('100%')
            .padding({ top: 6, bottom: 6 })
          }, (account: Account) => account.uid)

          if (this.accounts.length === 0) {
            Text('还没有账号，点右上角「扫码添加」').fontSize(13).fontColor('#888888')
          }
        }
        .padding(16)
        .width('100%')
        .backgroundColor(Color.White)
        .borderRadius(16)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 8 }) {
          Text('云端共享').fontSize(13).fontColor('#888888')
          Text(this.cloudStatus).fontSize(15)
          Text('共享后，当前账号的雨课堂会话会加密保存在自建服务；同学扫到动态码时，'
            + '云端会为同课堂成员自动签到。可随时撤回，撤回后只保留本地功能。')
            .fontSize(12).fontColor('#888888')
          Row({ space: 10 }) {
            Button('隐私说明').fontSize(13).height(32).onClick(() => {
              this.showConsentDialog();
            })
            Button('撤回共享').fontSize(13).height(32)
              .backgroundColor('#F0F0F3').fontColor('#444444')
              .onClick(() => {
                this.revokeCloud();
              })
          }
        }
        .padding(16)
        .width('100%')
        .backgroundColor(Color.White)
        .borderRadius(16)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 8 }) {
          Row() {
            Text('自动答题').fontSize(15)
            Blank()
            Toggle({ type: ToggleType.Switch, isOn: this.aiAuto })
              .enabled(this.cloudReady)
              .onChange((isOn: boolean) => {
                this.setAiAuto(isOn);
              })
          }
          .width('100%')

          Text('开启后，云端会在你未打开风信子时用本账号自动作答。'
            + '需要云端 AI 权限（用动态码扫码入课后自动获得）。'
            + '可能答错、提交过快或触发风控，请自行评估风险。')
            .fontSize(12).fontColor('#888888')
        }
        .padding(16)
        .width('100%')
        .backgroundColor(Color.White)
        .borderRadius(16)
        .alignItems(HorizontalAlign.Start)

        Column({ space: 6 }) {
          Text('风信子 1.1.0（3）').fontSize(14).fontWeight(FontWeight.Medium)
          Text('GitHub 开源：ZYTEric/hyacinthus（AGPL-3.0）\n'
            + '公开版不含自建服务、私密密钥与答题密钥。')
            .fontSize(12).fontColor('#888888')
          Text('第三方组件：HarmonyOS 系统能力（Scan Kit 等）。\n'
            + '图标：Rednotes Moonlight。\n'
            + '雨课堂为学堂在线旗下产品，本项目与其无隶属关系。')
            .fontSize(12).fontColor('#888888')
          Text('打开开源项目').fontSize(14).fontColor('#5B3FD9').onClick(() => {
            this.openRepo();
          })
        }
        .padding(16)
        .width('100%')
        .backgroundColor(Color.White)
        .borderRadius(16)
        .alignItems(HorizontalAlign.Start)
      }
      .padding({ left: 16, right: 16, bottom: 24 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .backgroundColor('#F5F5F7')
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Tabs({ barPosition: BarPosition.End, index: this.currentTab }) {
        TabContent() {
          this.LessonsTab()
        }.tabBar('上课')

        TabContent() {
          this.CoursewareTab()
        }.tabBar('课件')

        TabContent() {
          this.SettingsTab()
        }.tabBar('设置')
      }
      .width('100%')
      .height('100%')
      .onChange((index: number) => {
        this.currentTab = index;
        if (index === 1) {
          this.refreshCache();
        }
      })

      if (this.showLogin) {
        Column({ space: 14 }) {
          Text('扫码登录').fontSize(20).fontWeight(FontWeight.Bold)
          if (this.qrImage.length > 0) {
            Image(this.qrImage).width(220).height(220).objectFit(ImageFit.Contain)
          } else {
            LoadingProgress().width(40).height(40)
          }
          Text(this.loginStatus).fontSize(13).fontColor('#888888').textAlign(TextAlign.Center)
          Button('关闭').width('60%').height(40).onClick(() => {
            this.stopLoginPolling();
            this.showLogin = false;
          })
        }
        .padding(24)
        .width('82%')
        .backgroundColor(Color.White)
        .borderRadius(20)
      }

      if (this.showGeo) {
        Column({ space: 12 }) {
          Text('位置确认').fontSize(20).fontWeight(FontWeight.Bold)
          Text(this.geoTitle).fontSize(13).fontColor('#888888')
          Text(this.geoStatus).fontSize(16).width('100%')
          if (this.geoDetail.length > 0) {
            Text(this.geoDetail).fontSize(13).fontColor('#888888').width('100%')
          }
          if (this.busy) {
            LoadingProgress().width(30).height(30)
          }
          Button('关闭').width('60%').height(40).onClick(() => {
            this.showGeo = false;
          })
        }
        .padding(24)
        .width('82%')
        .backgroundColor(Color.White)
        .borderRadius(20)
        .alignItems(HorizontalAlign.Start)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F5F5F7')
  }
}
