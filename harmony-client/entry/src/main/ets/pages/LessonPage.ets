import { router, promptAction } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { YktApi } from '../common/Api';
import { CacheStore } from '../common/FileCache';
import { PdfExporter } from '../common/PdfExport';
import { LessonSocket } from '../common/Socket';
import { Store } from '../common/Store';
import { CloudClient, AiAnswer } from '../common/CloudClient';
import { Account, AnswerResult, LessonEntry, Presentation, Problem, ProblemOption, Slide } from '../common/Models';

interface LessonParams {
  lessonId: string;
  offline: boolean;
}

interface WsSlide {
  pres: string;
  si: number;
  sid: string;
}

interface WsEvent {
  op: string;
  slide: WsSlide;
  presentation: Object;
  problem: Object;
  slideindex: number;
  slideid: string;
  /** 新推送题目时，服务端把限时与起始时间放在事件根节点。 */
  limit?: number;
  Limit?: number;
  dt?: number;
}

@Entry
@Component
struct LessonPage {
  @State presentation: Presentation | null = null;
  @State page: number = 0;
  @State status: string = '';
  @State connected: boolean = false;
  @State showOverview: boolean = false;
  @State showProblems: boolean = false;
  @State problems: Problem[] = [];
  @State answers: Map<string, string> = new Map();
  @State submitting: string = '';
  @State aiBusy: string = '';
  @State exporting: boolean = false;
  @State exportStatus: string = '';
  @State nowTs: number = Date.now();

  private deadlines: Map<string, number> = new Map();
  private ticker: number = -1;

  private lessonId: string = '';
  private offline: boolean = false;
  private entry: LessonEntry | null = null;
  private socket: LessonSocket | null = null;
  private presentationId: string = '';
  private context: common.UIAbilityContext | null = null;
  private infoTried: boolean = false;
  private pendingIndex: number = -1;

  aboutToAppear(): void {
    this.context = getContext(this) as common.UIAbilityContext;
    const params = router.getParams() as LessonParams;
    this.lessonId = params !== undefined && params !== null && params.lessonId !== undefined ? params.lessonId : '';
    this.offline = params !== undefined && params !== null && params.offline === true;
    this.entry = Store.shared().entries.get(this.lessonId) ?? null;
    if (this.entry === null) {
      const cached = CacheStore.loadPresentation(this.context, this.lessonId);
      if (cached !== null) {
        this.applyPresentation(cached, -1);
        this.status = '离线课件';
        return;
      }
      this.status = '课堂会话已失效，请重新进入课堂';
      return;
    }
    const cached = Store.shared().presentations.get(this.lessonId);
    if (cached !== undefined) {
      this.applyPresentation(cached, -1);
    } else {
      const disk = CacheStore.loadPresentation(this.context, this.lessonId);
      if (disk !== null) {
        this.applyPresentation(disk, -1);
        this.status = '已加载上次缓存的课件，等待老师放映…';
      } else {
        this.status = '正在等待老师放映课件…';
      }
    }
    if (!this.offline) {
      this.connect();
    }
    this.ticker = setInterval(() => {
      this.nowTs = Date.now();
    }, 1000);
  }

  aboutToDisappear(): void {
    if (this.socket !== null) {
      this.socket.close();
      this.socket = null;
    }
    if (this.ticker !== -1) {
      clearInterval(this.ticker);
      this.ticker = -1;
    }
  }

  private account(): Account | null {
    return Store.shared().active();
  }

  private connect(): void {
    const account = this.account();
    if (account === null || this.entry === null) {
      return;
    }
    if (this.socket !== null) {
      this.socket.close();
    }
    const socket = new LessonSocket(this.lessonId, this.entry.lessonToken, account.uid, account.cookie);
    socket.onOpen = () => {
      this.connected = true;
      if (this.presentation === null && this.status.length === 0) {
        this.status = '已连接，等待课件…';
      }
      this.tryLessonInfo();
    };
    socket.onClosed = (reason: string) => {
      this.connected = false;
      this.status = reason;
    };
    socket.onEvent = (event: Object) => {
      this.handle(event as WsEvent);
    };
    this.socket = socket;
    socket.connect();
  }

  private handle(event: WsEvent): void {
    if (event.op === undefined) {
      return;
    }
    hilog.info(0x0000, 'Hyacinthus', 'ws event op=%{public}s', event.op);
    if (event.op === 'hello') {
      const rawIndex = event.slideindex === undefined || event.slideindex === null
        ? -1 : Number(event.slideindex);
      const rawPres = this.presentationIdOf(event.presentation);
      if (rawIndex >= 0) {
        this.pendingIndex = this.pageForSlide(rawIndex, event.slideid);
      }
      hilog.info(0x0000, 'Hyacinthus', 'hello si=%{public}d page=%{public}d pres=%{public}s',
        rawIndex, this.pendingIndex, rawPres);
      const id = this.presentationIdOf(event.presentation);
      if (id.length === 0) {
        if (this.presentation === null) {
          this.status = '已连接课堂，等待老师放映课件…';
        }
        this.tryLessonInfo();
        return;
      }
      if (id !== this.presentationId) {
        this.presentationId = id;
        this.load(id);
      }
      return;
    }
    if (event.op === 'slidenav' || event.op === 'presentationupdated') {
      if (event.slide !== undefined && event.slide !== null) {
        const pres = event.slide.pres;
        const si = event.slide.si;
        if (pres !== undefined && pres !== null) {
          const id = pres.toString();
          if (id.length > 0 && id !== this.presentationId) {
            this.presentationId = id;
            this.load(id);
          }
        }
        if (si !== undefined && si !== null) {
          this.page = this.pageForSlide(Number(si), event.slide.sid);
        }
      }
      return;
    }
    if (event.op === 'showpresentation' || event.op === 'presentation') {
      if (event.slideindex !== undefined && event.slideindex !== null) {
        this.pendingIndex = this.pageForSlide(Number(event.slideindex), event.slideid);
      }
      const id = this.presentationIdOf(event.presentation);
      if (id.length > 0) {
        if (id !== this.presentationId) {
          this.presentationId = id;
          this.load(id);
        } else if (this.pendingIndex >= 0) {
          this.page = this.pendingIndex;
          this.pendingIndex = -1;
        }
      }
      return;
    }
    if (event.op === 'extendtime' || event.op === 'probleminfo') {
      // 老师收题后手动延迟：更新截止时间，已存在的题卡继续可补答。
      const node = event.problem !== undefined && event.problem !== null ? event.problem : event as Object;
      const extended = YktApi.shared().parseProblem(node, '');
      if (extended !== null) {
        this.applyEventTiming(extended, event);
        if (extended.limit <= 0) {
          this.deadlines.delete(extended.id);
          this.nowTs = Date.now();
        } else {
          this.mergeProblem(extended);
        }
      }
      return;
    }
    if (event.op === 'unlockproblem' || event.op === 'problem') {
      const problem = YktApi.shared().parseProblem(event.problem, '');
      if (problem !== null) {
        // 新推送题目的限时在事件根节点，题目对象里通常没有。
        this.applyEventTiming(problem, event);
        this.mergeProblem(problem);
        promptAction.showToast({ message: '收到新题目' });
      }
      return;
    }
    if (event.op === 'lessonfinished') {
      this.status = '课堂已结束';
      const account = Store.shared().active();
      if (account !== null) {
        CloudClient.shared().reportLessonEnd(account.uid, this.lessonId);
      }
      return;
    }
    if (event.op === 'showfinished' || event.op === 'presentationoff' || event.op === 'presentationstop') {
      this.status = this.presentation === null
        ? '老师已结束课件放映' : '老师已结束课件放映，可继续查看课件';
      return;
    }
  }

  private async tryLessonInfo(): Promise<void> {
    if (this.infoTried || this.presentation !== null) {
      return;
    }
    this.infoTried = true;
    const account = this.account();
    const entry = this.entry;
    if (account === null || entry === null) {
      return;
    }
    try {
      const id = await YktApi.shared().lessonInfoId(this.lessonId, entry, account);
      if (id.length > 0 && this.presentation === null) {
        this.presentationId = id;
        this.load(id);
      }
    } catch (error) {
      hilog.info(0x0000, 'Hyacinthus', 'lesson_info failed %{public}s', (error as Error).message);
    }
  }

  /** 服务端 si / slideindex 从 1 开始，数组下标从 0 开始。 */
  private toPage(index: number): number {
    const page = index - 1;
    return page < 0 ? 0 : page;
  }

  /** 优先按课件里的 index / sid 精确匹配，避免跳过无效页后错位。 */
  private pageForSlide(index: number, sid: string): number {
    const presentation = this.presentation;
    if (presentation === null) {
      return this.toPage(index);
    }
    for (let i = 0; i < presentation.slides.length; i++) {
      if (presentation.slides[i].index === index) {
        return i;
      }
    }
    if (sid !== undefined && sid !== null && sid.length > 0) {
      for (let i = 0; i < presentation.slides.length; i++) {
        if (presentation.slides[i].id === sid) {
          return i;
        }
      }
    }
    return this.toPage(index);
  }

  private presentationIdOf(node: Object): string {
    if (node === undefined || node === null) {
      return '';
    }
    if (typeof node === 'string') {
      return node as string;
    }
    if (typeof node === 'number') {
      return (node as number).toString();
    }
    const record = node as Record<string, Object>;
    const raw = record['id'] !== undefined ? record['id'] : record['presentation_id'];
    if (raw !== undefined && raw !== null) {
      return raw.toString();
    }
    return '';
  }

  private registerDeadline(problem: Problem): void {
    if (problem.limit <= 0) {
      return;
    }
    let base = problem.dt;
    if (base <= 0) {
      base = Date.now();
    } else if (base < 1000000000000) {
      base = base * 1000;
    }
    this.deadlines.set(problem.id, base + problem.limit * 1000);
  }

  private countdown(problem: Problem): string {
    const deadline = this.deadlines.get(problem.id);
    if (deadline === undefined) {
      return '';
    }
    const left = deadline - this.nowTs;
    if (left <= 0) {
      return '已截止';
    }
    const seconds = Math.floor(left / 1000);
    const text = Math.floor(seconds / 60) + ':' + (seconds % 60 < 10 ? '0' : '') + (seconds % 60);
    return text;
  }

  /** 新题目/延时事件的限时与起始时间在事件根节点，题目对象里可能没有。 */
  private applyEventTiming(problem: Problem, event: WsEvent): Problem {
    if (problem.limit <= 0) {
      if (event.limit !== undefined && event.limit !== null) {
        problem.limit = Number(event.limit);
      } else if (event.Limit !== undefined && event.Limit !== null) {
        problem.limit = Number(event.Limit);
      }
    }
    if (problem.dt <= 0 && event.dt !== undefined && event.dt !== null) {
      problem.dt = Number(event.dt);
    }
    return problem;
  }

  private mergeProblem(problem: Problem): void {
    this.registerDeadline(problem);
    // 截止时间变化后立刻推动一次重绘，否则已打开的答题面板要等下次计时刷新才更新。
    this.nowTs = Date.now();
    for (const existing of this.problems) {
      if (existing.id === problem.id) {
        return;
      }
    }
    const next: Problem[] = this.problems.slice();
    next.push(problem);
    this.problems = next;
  }

  private async load(id: string): Promise<void> {
    const account = this.account();
    if (account === null || this.entry === null) {
      return;
    }
    try {
      const result = await YktApi.shared().presentation(id, this.entry, account);
      this.applyPresentation(result, -1);
      Store.shared().cachePresentation(this.entry);
      this.persist(result);
    } catch (error) {
      try {
        await YktApi.shared().refreshTokens(this.entry, account);
        const retry = await YktApi.shared().presentation(id, this.entry, account);
        this.applyPresentation(retry, -1);
        Store.shared().cachePresentation(this.entry);
        this.persist(retry);
      } catch (retryError) {
        this.status = (retryError as Error).message;
      }
    }
  }

  /** 写入磁盘缓存并后台预取整份课件图片。 */
  private persist(presentation: Presentation): void {
    const context = this.context;
    if (context === null) {
      return;
    }
    CacheStore.savePresentation(context, this.lessonId, presentation).then(() => {
      CacheStore.prefetch(context, presentation);
    }).catch(() => {});
  }

  private applyPresentation(presentation: Presentation, index: number): void {
    this.presentation = presentation;
    this.status = '';
    if (index >= 0 && index < presentation.slides.length) {
      this.page = index;
    } else if (this.pendingIndex >= 0 && this.pendingIndex < presentation.slides.length) {
      this.page = this.pendingIndex;
      this.pendingIndex = -1;
    }
    const collected: Problem[] = [];
    for (const slide of presentation.slides) {
      if (slide.problem !== null) {
        let exists = false;
        for (const problem of collected) {
          if (problem.id === slide.problem.id) {
            exists = true;
            break;
          }
        }
        if (!exists) {
          collected.push(slide.problem);
        }
      }
    }
    for (const problem of this.problems) {
      let exists = false;
      for (const item of collected) {
        if (item.id === problem.id) {
          exists = true;
          break;
        }
      }
      if (!exists) {
        collected.push(problem);
      }
    }
    this.problems = collected;
    for (const problem of collected) {
      this.registerDeadline(problem);
    }
    if (this.entry !== null) {
      this.entry.activePresentationId = presentation.id;
      this.entry.presentation = presentation;
    }
  }

  private currentSlide(): Slide | null {
    if (this.presentation === null || this.presentation.slides.length === 0) {
      return null;
    }
    const index = Math.max(0, Math.min(this.page, this.presentation.slides.length - 1));
    return this.presentation.slides[index];
  }

  private coverUrl(): string {
    const slide = this.currentSlide();
    if (slide === null) {
      return '';
    }
    return this.slideSource(slide);
  }

  private slideSource(slide: Slide): string {
    const context = this.context;
    return context === null ? slide.cover : CacheStore.localSlide(context, slide);
  }

  private slides(): Slide[] {
    return this.presentation === null ? [] : this.presentation.slides;
  }

  private pageLabel(): string {
    if (this.presentation === null) {
      return '--';
    }
    return (this.page + 1) + ' / ' + this.presentation.slides.length;
  }

  private async submit(problem: Problem): Promise<void> {
    const account = this.account();
    if (account === null || this.entry === null) {
      return;
    }
    const value = this.answers.get(problem.id) ?? '';
    if (value.length === 0) {
      promptAction.showToast({ message: '请先作答' });
      return;
    }
    this.submitting = problem.id;
    try {
      let result: AnswerResult;
      if (problem.type >= 4) {
        result = await YktApi.shared().answer(this.entry, account, problem, [], value);
      } else {
        const labels: string[] = value.split(',');
        result = await YktApi.shared().answer(this.entry, account, problem, labels, '');
      }
      promptAction.showToast({ message: result.message });
    } catch (error) {
      promptAction.showToast({ message: (error as Error).message });
    } finally {
      this.submitting = '';
    }
  }

  private async exportPdf(): Promise<void> {
    const context = this.context;
    const presentation = this.presentation;
    if (context === null || presentation === null) {
      promptAction.showToast({ message: '课件还未加载' });
      return;
    }
    if (this.exporting) {
      return;
    }
    this.exporting = true;
    this.exportStatus = '正在导出 PDF…';
    try {
      await PdfExporter.export(context, presentation, (done: number, total: number) => {
        this.exportStatus = '正在导出 ' + done + ' / ' + total;
      });
      this.exportStatus = '';
      promptAction.showToast({ message: 'PDF 已保存' });
    } catch (error) {
      this.exportStatus = '';
      promptAction.showToast({ message: (error as Error).message });
    } finally {
      this.exporting = false;
    }
  }

  private toggle(problem: Problem, label: string): void {    const current = this.answers.get(problem.id) ?? '';
    let labels: string[] = current.length === 0 ? [] : current.split(',');
    if (problem.type === 2) {
      const index = labels.indexOf(label);
      if (index >= 0) {
        labels.splice(index, 1);
      } else {
        labels.push(label);
      }
    } else {
      labels = [label];
    }
    const next: Map<string, string> = new Map();
    this.answers.forEach((value: string, key: string) => {
      next.set(key, value);
    });
    next.set(problem.id, labels.join(','));
    this.answers = next;
  }

  private setText(problem: Problem, text: string): void {
    const next: Map<string, string> = new Map();
    this.answers.forEach((value: string, key: string) => {
      next.set(key, value);
    });
    next.set(problem.id, text);
    this.answers = next;
  }

  private typeName(problem: Problem): string {
    if (problem.type === 2) {
      return '多选题';
    }
    if (problem.type === 3) {
      return '投票';
    }
    if (problem.type >= 4) {
      return '填空题';
    }
    return '单选题';
  }

  /** 用云端 AI 给出推荐答案并回填；结果仅供参考。 */
  private async askAi(problem: Problem): Promise<void> {
    const account = this.account();
    if (account === null || this.entry === null) {
      promptAction.showToast({ message: '请先进入课堂' });
      return;
    }
    if (!await CloudClient.shared().consentAgreed(account.uid)
      || !await CloudClient.shared().registered(account.uid)) {
      promptAction.showToast({ message: '请先在设置开启云端共享' });
      return;
    }
    if (this.aiBusy.length > 0) {
      return;
    }
    this.aiBusy = problem.id;
    try {
      const options: string[] = [];
      for (const option of problem.options) {
        options.push(option.text);
      }
      // 题干是图片时把课件页一起发给 AI（搜题接口支持 image）。
      let image = '';
      if (problem.body.length === 0 && problem.cover.length > 0) {
        try {
          const buffer = await CacheStore.download(problem.cover);
          image = 'data:image/jpeg;base64,' +
            new util.Base64Helper().encodeToStringSync(new Uint8Array(buffer));
        } catch (error) {
          hilog.warn(0x0000, 'Hyacinthus', 'ai image failed: %{public}s', (error as Error).message);
        }
      }
      const answer = await CloudClient.shared().aiAnswer(account.uid, problem.body, options,
        this.typeName(problem), image, this.entry.lessonId);
      this.applyAi(problem, answer);
    } catch (error) {
      promptAction.showToast({ message: (error as Error).message });
    } finally {
      this.aiBusy = '';
    }
  }

  private applyAi(problem: Problem, answer: AiAnswer): void {
    const choice = answer.choice.trim().toUpperCase();
    if (problem.type >= 4) {
      if (answer.text.length > 0) {
        this.setText(problem, answer.text.trim());
      }
    } else {
      const picks: string[] = [];
      if (choice.length > 0) {
        picks.push(choice);
      }
      if (problem.type === 2) {
        for (const alt of answer.alternatives) {
          const label = alt.trim().toUpperCase();
          if (label.length > 0 && picks.indexOf(label) < 0) {
            picks.push(label);
          }
        }
      }
      if (picks.length > 0) {
        const next: Map<string, string> = new Map();
        this.answers.forEach((value: string, key: string) => {
          next.set(key, value);
        });
        next.set(problem.id, picks.join(','));
        this.answers = next;
      }
    }
    const message = answer.explain.length > 0 ? answer.explain : 'AI 没有返回解析。';
    promptAction.showDialog({
      title: 'AI 辅助 · 仅供参考',
      message: message,
      buttons: [{ text: '知道了', color: '#5B3FD9' }]
    });
  }

  @Builder
  ProblemCard(problem: Problem) {
    Column({ space: 8 }) {
      Row() {
        Text(problem.type === 2 ? '多选题' : (problem.type >= 4 ? '填空题' : '单选题'))
          .fontSize(12).fontColor('#5B3FD9')
        Blank()
        if (this.countdown(problem).length > 0) {
          Text(this.countdown(problem)).fontSize(12).fontColor('#C62828')
        }
      }
      .width('100%')
      Text(problem.body.length > 0 ? problem.body : '（题干为图片，请参考课件）')
        .fontSize(15)
        .width('100%')
      if (problem.cover.length > 0 && problem.body.length === 0) {
        Image(problem.cover).width('100%').height(140).objectFit(ImageFit.Contain)
      }
      if (problem.type >= 4) {
        TextInput({ placeholder: '请输入答案' })
          .height(40)
          .onChange((value: string) => {
            this.setText(problem, value);
          })
      } else {
        ForEach(problem.options, (option: ProblemOption) => {
          Row({ space: 8 }) {
            Text(option.label)
              .fontSize(13)
              .fontColor('#5B3FD9')
              .width(22)
            Text(option.text).fontSize(14).layoutWeight(1)
            if ((this.answers.get(problem.id) ?? '').split(',').indexOf(option.label) >= 0) {
              Text('✓').fontSize(16).fontColor('#5B3FD9')
            }
          }
          .padding(10)
          .width('100%')
          .backgroundColor('#F5F5F7')
          .borderRadius(10)
          .onClick(() => {
            this.toggle(problem, option.label);
          })
        }, (option: ProblemOption) => option.label)
      }
      Row({ space: 8 }) {
        Button(this.aiBusy === problem.id ? 'AI 作答中…' : 'AI辅助')
          .height(36)
          .fontSize(14)
          .layoutWeight(1)
          .backgroundColor('#EDE8FB')
          .fontColor('#5B3FD9')
          .enabled(this.aiBusy.length === 0 && this.submitting !== problem.id)
          .onClick(() => {
            this.askAi(problem);
          })
        Button(this.submitting === problem.id ? '提交中…' : '提交')
          .height(36)
          .fontSize(14)
          .layoutWeight(1)
          .enabled(this.submitting !== problem.id)
          .onClick(() => {
            this.submit(problem);
          })
      }
      .width('100%')
    }
    .padding(14)
    .width('100%')
    .backgroundColor(Color.White)
    .borderRadius(14)
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column() {
        Text(this.status)
          .fontSize(13)
          .fontColor(Color.White)
          .width('100%')
          .padding(10)
          .backgroundColor('#66000000')
          .visibility(this.status.length > 0 ? Visibility.Visible : Visibility.None)

        Stack({ alignContent: Alignment.Center }) {
          if (this.currentSlide() !== null) {
            Image(this.coverUrl())
              .width('100%')
              .height('100%')
              .objectFit(ImageFit.Contain)
          } else {
            Column({ space: 8 }) {
              LoadingProgress().width(40).height(40).color(Color.White)
              Text('等待课件…').fontSize(14).fontColor(Color.White)
            }
          }
        }
        .layoutWeight(1)
        .width('100%')

        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Button('上一页').fontSize(12).height(38).layoutWeight(1)
              .onClick(() => {
                if (this.page > 0) {
                  this.page = this.page - 1;
                }
              })
            Text(this.pageLabel())
              .fontSize(12).fontColor(Color.White).width(70).textAlign(TextAlign.Center)
            Button('下一页').fontSize(12).height(38).layoutWeight(1)
              .onClick(() => {
                if (this.presentation !== null && this.page < this.presentation.slides.length - 1) {
                  this.page = this.page + 1;
                }
              })
          }
          .width('100%')

          Row({ space: 6 }) {
            Button('答题').fontSize(12).height(38).layoutWeight(1)
              .onClick(() => {
                this.showProblems = true;
              })
            Button('全览').fontSize(12).height(38).layoutWeight(1)
              .onClick(() => {
                this.showOverview = true;
              })
            Button(this.exporting ? '导出中…' : '导出')
              .fontSize(12).height(38).layoutWeight(1)
              .enabled(!this.exporting)
              .onClick(() => {
                this.exportPdf();
              })
            Button('重连').fontSize(12).height(38).layoutWeight(1)
              .onClick(() => {
                this.connect();
              })
            Button('关闭').fontSize(12).height(38).layoutWeight(1)
              .onClick(() => {
                router.back();
              })
          }
          .width('100%')

          if (this.exportStatus.length > 0) {
            Text(this.exportStatus).fontSize(11).fontColor(Color.White).width('100%')
              .textAlign(TextAlign.Center)
          }
        }
        .padding(8)
        .width('100%')
        .backgroundColor('#99000000')
      }
      .width('100%')
      .height('100%')
      .backgroundColor(Color.Black)

      if (this.showOverview) {
        Column({ space: 10 }) {
          Row() {
            Text('课件全览').fontSize(18).fontWeight(FontWeight.Bold)
            Blank()
            Button('关闭').fontSize(13).height(32).onClick(() => {
              this.showOverview = false;
            })
          }
          .width('100%')

          Grid() {
            ForEach(this.slides(), (slide: Slide, index: number) => {
              GridItem() {
                Column({ space: 4 }) {
                  Image(this.slideSource(slide)).width('100%').height(84).objectFit(ImageFit.Cover)
                    .borderRadius(6)
                  Text((index + 1).toString()).fontSize(11).fontColor('#666666')
                }
                .onClick(() => {
                  this.page = index;
                  this.showOverview = false;
                })
              }
            }, (slide: Slide, index: number) => slide.id + index)
          }
          .columnsTemplate('1fr 1fr 1fr')
          .columnsGap(8)
          .rowsGap(10)
          .layoutWeight(1)
          .width('100%')
        }
        .padding(16)
        .width('92%')
        .height('78%')
        .backgroundColor(Color.White)
        .borderRadius(18)
      }

      if (this.showProblems) {
        Column({ space: 10 }) {
          Row() {
            Text('随堂答题').fontSize(18).fontWeight(FontWeight.Bold)
            Blank()
            Button('关闭').fontSize(13).height(32).onClick(() => {
              this.showProblems = false;
            })
          }
          .width('100%')

          if (this.problems.length === 0) {
            Text('本节课暂未收到题目').fontSize(13).fontColor('#888888')
          }
          List({ space: 10 }) {
            ForEach(this.problems, (problem: Problem) => {
              ListItem() {
                this.ProblemCard(problem)
              }
            }, (problem: Problem) => problem.id)
          }
          .layoutWeight(1)
          .width('100%')
        }
        .padding(16)
        .width('92%')
        .height('78%')
        .backgroundColor('#F2F2F5')
        .borderRadius(18)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Black)
  }
}
