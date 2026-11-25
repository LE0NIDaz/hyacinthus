import { router, promptAction } from '@kit.ArkUI';
import { common, abilityAccessCtrl, Permissions } from '@kit.AbilityKit';
import { geoLocationManager } from '@kit.LocationKit';
import { YktApi } from '../common/Api';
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

  private store: Store = Store.shared();
  private context: common.UIAbilityContext | null = null;
  private loginTimer: number = -1;
  private loginGeneration: number = 0;
  private geoEntry: LessonEntry | null = null;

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
    this.syncAccounts();
    this.refreshCache();
    if (this.store.active() !== null) {
      await this.refreshLessons();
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
      this.lessons = [];
      this.statusText = '';
      this.refreshLessons();
      promptAction.showToast({ message: '已切换账号' });
    });
  }

  private deleteAccount(uid: string): void {
    this.store.remove(uid).then(() => {
      this.syncAccounts();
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
    this.busy = true;
    this.statusText = '正在读取课堂…';
    try {
      this.lessons = await YktApi.shared().activeLessons(account.cookie);
      this.statusText = '';
    } catch (error) {
      this.statusText = (error as Error).message;
    } finally {
      this.busy = false;
    }
  }

  private async enterLesson(lesson: Lesson): Promise<void> {
    const account = this.store.active();
    if (account === null) {
      promptAction.showToast({ message: '请先扫码登录' });
      return;
    }
    this.signingId = lesson.id;
    try {
      const entry = await YktApi.shared().checkin(lesson.id, account);
      this.store.entries.set(lesson.id, entry);
      router.pushUrl({ url: 'pages/LessonPage', params: { lessonId: lesson.id } });
    } catch (error) {
      promptAction.showToast({ message: (error as Error).message });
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
      const entry = await YktApi.shared().checkin(lesson.id, account);
      this.store.entries.set(lesson.id, entry);
      promptAction.showToast({ message: '已进入课堂' });
    } catch (error) {
      promptAction.showToast({ message: (error as Error).message });
    } finally {
      this.signingId = '';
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
          promptAction.showToast({ message: '登录成功' });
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

        Column({ space: 6 }) {
          Text('风信子 鸿蒙版 1.0.1').fontSize(13).fontColor('#888888')
          Text('最低支持 HarmonyOS 5.0（API 12）').fontSize(12).fontColor('#AAAAAA')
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
