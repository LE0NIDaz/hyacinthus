# 风信子 · 多端学生课堂客户端

一个面向学生的多端课堂辅助客户端，当前适配雨课堂（RainClassroom），Android、iOS/iPadOS、HarmonyOS 三端。默认纯本地直连官方接口，不经过任何第三方服务器；可选接入自建云端（`server/`），仅在用户明确同意后用于多人扫码签到与 AI 辅助答题。

- Android：Java + 原生 Activity，`minSdk 31 / targetSdk 35`，`applicationId` 为 `com.hyacinthus.rainclassroom`（Java 包名为 `io.github.rainstudent`）
- iOS/iPadOS：SwiftUI，最低 iOS 17.6，Bundle ID `com.hyacinthus.rainclassroom`
- HarmonyOS：ArkTS + ArkUI，最低 HarmonyOS 5.0（API 12），Bundle ID `com.hyacinthus.hmos`

> 本项目仅用于个人学习与技术研究。请不要用于代签、伪造考勤等违反校纪校规的行为。

## 功能

| 功能 | Android | iOS | HarmonyOS |
|---|:--:|:--:|:--:|
| 扫码登录、多账号切换 | ✅ | ✅ | ✅ |
| 手机号 + 验证码 / 手机号 + 密码登录 | ❌ | ❌ | ❌ |
| 课堂列表、签到（`source:21`） | ✅ | ✅ | ✅ |
| 课件实时跟随（WebSocket `slidenav`） | ✅ | ✅ | ✅ |
| 课件全览、图片预缓存（12h / 约 300 张） | ✅ | ✅ | ✅ |
| 随堂答题：单选 / 多选 / 填空 / 主观 | ✅ | ✅ | ✅ |
| 超时补交（`/problem/retry`） | ✅ | ✅ | ✅ |
| 位置签到（经纬度 + 范围校验，实验性） | ✅ | ✅ | ✅ |
| 课件导出 PDF | ✅ | ✅ | ✅ |
| 离线查看已缓存课件 | ✅ | ✅ | ✅ |
| 多人扫码签到 / AI 辅助答题（可选自建云端） | ✅ | ✅ | ✅ |

手机号登录未实现：官方登录页使用腾讯验证码，在普通 WebView 中白屏/被裁切，相关代码已从三端移除，仅保留扫码登录。

## 目录结构

```
android-client/   Android 源码（Gradle / AGP），含 keystore.properties 与 oss/full 两个 flavor
ios-client/       iOS SwiftUI 工程（XcodeGen），含 Info.plist 配置
harmony-client/   HarmonyOS ArkTS 工程（DevEco Studio / hvigor）
server/           可选自建云端（Node.js），多人扫码签到与 AI 辅助答题
.github/          GitHub Actions（iOS 未签名 IPA 构建）
```


## 构建

### Android（Windows）

工具链：Android SDK（`build-tools/35.0.0` + `platforms/android-35`）+ JDK 17。

```powershell
cd android-client

# 调试包（flavor：full 带内置服务器信息，oss 不带）
.\gradlew.bat assembleFullDebug

# 发布包（读取 keystore.properties；oss flavor 用于开源版本）
.\gradlew.bat assembleFullRelease
```

产物：`android-client/app/build/outputs/apk/<flavor>/<buildType>/`。

> `build-debug.ps1` / `build-release.ps1` 是早期的 javac + d8 直编脚本，仍可用于无 Gradle 场景。

### iOS（macOS）

需要 Xcode 15+ 与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```bash
cd ios-client
xcodegen generate
xcodebuild -project Hyacinthus.xcodeproj -scheme Hyacinthus \
  -sdk iphoneos -configuration Release -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
mkdir -p Payload && cp -R build/Build/Products/Release-iphoneos/Hyacinthus.app Payload/
zip -qr Hyacinthus-unsigned.ipa Payload
```

CI：推送到 `main` 后，`.github/workflows/ios.yml` 会在 macOS runner 上自动产出
`Hyacinthus-unsigned.ipa` artifact。真机安装需自行签名（见下）。

### HarmonyOS（Windows / macOS）

需要 DevEco Studio 26.0+（自带 HarmonyOS SDK 与 hvigor）。

```powershell
$env:DEVECO_SDK_HOME = '<DevEco Studio SDK 路径>'
cd harmony-client
& '<DevEco Studio 安装目录>\tools\hvigor\bin\hvigorw.bat' assembleHap --no-daemon
```

产物：`entry/build/default/outputs/default/entry-default-unsigned.hap`。

签名：
- 仅供个人测试设备使用：在 DevEco 中登录华为账号并勾选「自动生成签名文件」，Profile 会登记你的测试设备，构建后 `hdc install -r entry-default-signed.hap`
- 不提供正式签名包分发；未登记设备需自行构建并用调试签名安装（同样需要登记设备）

## 安装

本仓库仅提供源码，不提供 APK / IPA / HAP 构建产物，请按上文自行构建：

- Android：构建出 `hyacinthus-release.apk` 后自行签名安装（需允许安装未知来源）。
- iOS：构建未签名 IPA 后，用 [Sideloadly](https://sideloadly.io/) / AltStore 配合免费 Apple ID 自签；
  免费签名 7 天有效、最多 3 个 App，到期重新签名即可，本地数据不会丢失。
- HarmonyOS：用 DevEco 调试签名安装到已在 Profile 中登记的测试设备。

## 协议与实现要点

- 签到：`POST /api/v3/lesson/checkin`（`{"lessonId","source":21,"joinIfNotIn":true}`），响应头 `Set-Auth`
- 课堂列表：`GET /api/v3/classroom/on-lesson`
- 课件：`GET /api/v3/lesson/presentation/fetch?presentation_id=`
- 答题：`POST /api/v3/lesson/problem/answer`，失败走 `/api/v3/lesson/problem/retry`
- 位置签到：`/api/v3/lesson/location-checkin/{teacher-state,eligibility,preview,submit}`
- WebSocket：`wss://www.yuketang.cn/wsapp/`，`hello` / `xintiao`(30s) / `slidenav`
- 必需 Cookie：`sessionid`、`sid`、`csrftoken`、`django_language`

协议细节见下文，开发与调试记录仅保存在本地，不随仓库分发。

## 已知限制

- `lesson_info_v2` 对部分课堂返回 500，课件需等教师开始放映后由 WebSocket 下发
- 位置签到的服务端字段由抓包反推，未在教师真实开启时完整验证
- iOS 使用免费 Apple ID 自签，7 天需重签一次（功能已在多台 iPhone / iPad 真机验证正常）
- HarmonyOS 不发布构建产物，仅提供源码；本地测试用 DevEco 调试签名（仅限已登记设备）
- 未实现手机号登录；无课表功能

## 许可

本项目以 [GNU Affero General Public License v3.0](LICENSE)（AGPL-3.0）开源，Copyright (C) 2026 ZYTEric。

- 你可以自由使用、修改、分发，但衍生作品必须继续以 AGPL-3.0 发布，并保留版权与许可声明；修改过的文件需标注更改
- 通过网络向用户提供服务时，必须按 AGPL-3.0 第 13 条向使用者提供对应源码
- 不提供任何担保，使用风险自负
- 相关平台名称与商标归其权利人所有；本项目为第三方非官方客户端，与其无任何关联
- 第三方组件（ZXing、AndroidX / CameraX / Material Components 等）仍遵循其各自的许可证
