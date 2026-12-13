# 风信子（学生课堂客户端 Android）

最低支持 Android 12（API 31），目标 API 35。应用包名为 `com.hyacinthus.rainclassroom`（Java 命名空间仍为 `io.github.rainstudent`），应用名为「风信子」，当前版本 `1.1.2`（versionCode 5）。

## 使用

界面采用 Material 3 风格：Android 12 及以上读取系统动态取色生成配色，低版本使用内置配色；暗色模式使用灰色背景而非纯黑。应用跟随系统的旋转与方向锁定，不强制任何方向。

1. 首次使用：底部「设置」→「扫码登录」，用微信扫码完成官方 App 登录。会话保存在本机，登录后才能签到；「退出登录」会清除会话和网页 Cookie。
2. 「上课」：显示正在授课的课堂卡片，可「进入课堂」（全屏课件、自动跟随老师翻页、导出整份 PDF、参与随堂答题）、「签到」、「位置签到（实验性）」或打开网页。
   课堂答题按「待答题目列表」展示，可同时看到多道题、每题独立倒计时与提交按钮；整张图片作为题干的题目会直接显示原题图；老师延长作答时间时倒计时会自动更新，收题后只要本节课仍在进行就通过官方补交通道提交。
   进入课堂后会后台预缓存当前课件的全部页面（磁盘保留 12 小时），底部「全览」可查看整份课件的缩略图并直接跳页；网络较慢时也不必逐页等待。
   若老师忘记结束上一节课，可在放映页点「换课」选择其他正在进行的课堂，自动签到并进入。
3. 「课件」：列出已缓存的课件（保留 12 小时、最多 5 节），可离线查看和导出 PDF，也可单份删除。
4. 「设置」：账号信息、登录/退出、服务器节点切换、云端签到（服务地址默认 `https://example.com`，可切到自建服务器地址）、加入码、注册/取消注册、打开平台网页、清空课件缓存。
5. 「云端签到」：注册后当前账号的雨课堂会话会加密保存在自建服务器。老师开启动态二维码时，任一同学把动态码共享给云端，服务器会为同课堂成员并发完成 `verify + checkin`；本机在「动态码签到」弹窗里粘贴动态码即可触发，也可只点「刷新云端结果」等待同学共享。首位有效共享者会获得云端 AI 使用权。
6. 「AI辅助」：课堂题目卡片上的「AI辅助」会把题干与选项发给云端 AI（当前为大学搜题酱接口），自动勾选推荐选项、在选项后标注「（AI推荐）」，并弹出解析；填空题直接回填答案。结果仅供参考。
7. 官方网页是次要入口：「设置 → 打开平台网页」。网页内可选取已加载图片并合成为 PDF（最多 80 页）。

「进入课堂」时如果老师尚未翻页，可能先显示「等待课件」；应用会用带课堂 ID 的 `Referer` 重试一次 `lesson_info_v2`（测试课堂仍返回 HTTP 500），失败则由本地缓存兜底。

扫码登录与签到已于 2026-11-18 在真机和自有动态二维码课堂完成端到端验证（教师名单 0/7 → 1/7）。同一日验证了实时课堂的 `slidenav` 跟随、横屏显示、6 页课件的整份 PDF 导出、60 秒心跳与断线自动重连（阻断该 App 的 443 流量后立即提示断开，恢复网络后自动重连），以及课件本地缓存（重新进入和强杀进程重启后均立即显示 6 页）。位置签到已完成客户端流程与接口封装，但当前教师账号的 `locationCheckInConfig.permission` 为 0，尚未做真实签到验证。

## 构建与升级

使用 JDK 17、Android SDK 35 和 Gradle 8.9，从本目录执行 `gradle :app:assembleDebug`。也可在 Android Studio 打开本目录。对于当前仅依赖 Android 平台 API 的项目，Windows 可使用已安装的 Android SDK Build Tools 35.0.0 和以下脚本生成调试 APK：

```powershell
.\build-debug.ps1 -Sdk '<Android SDK 路径>'
```

发布签名版本使用独立脚本，密钥库应保存在源码目录之外：

```powershell
.\build-release.ps1 -Sdk '<Android SDK 路径>' -Keystore '<keystore 路径>' `
  -StorePass '<密码>' -KeyAlias 'hyacinthus'
```

脚本输出 `app/build/hyacinthus-release.apk`。包名变更后系统会把它视为新应用，旧包的数据不会自动迁移。

调试脚本从 [app/build.gradle](app/build.gradle) 读取版本与 API 设置，输出到 `app/build/rainstudent-debug.apk`，使用当前 Windows 用户的 `.android/debug.keystore` 签名。更新发布版时保持包名与签名一致，并递增 `versionCode`；发布密钥必须保存在源码之外并妥善备份。

当前清单里 `usesCleartextTraffic="true"`，用于 `example.com` 备案与 HTTPS 就绪前，在设置里把云端地址切到 `http://127.0.0.1:8788` 做真机联调。备案完成后应改回 `false`，只保留 HTTPS 域名。

## 源码入口

| 文件 | 职责 |
| --- | --- |
| `HomeActivity.java` | Material 3 外壳：上课 / 课件 / 设置；云端注册与动态码签到弹窗 |
| `Cloud.java` | 自建云端客户端：自助注册、课堂同步、动态码共享、代签结果、AI 辅助 |
| `YktLogin.java`、`QrLoginDialog.java` | 官方 App 扫码登录与会话保存 |
| `RainClassroom.java` | 课堂发现、签到、课件列表与拉取 |
| `LessonActivity.java` | 横屏课件查看器、跟随翻页、整份导出 |
| `YktSocket.java` | 课堂 WebSocket、心跳与自动重连 |
| `GeoCheckin.java`、`GeoCheckinActivity.java` | 位置签到（待有权限账号验证） |
| `SlidePdf.java` | 图片读取与纯图 PDF 生成 |
| `MainActivity.java` | 官方网页（次要入口）与网页图片转 PDF |

主流程使用官方 App 扫码登录，不再依赖网页登录；官方网页仅作为查看原始页面的次要入口。
