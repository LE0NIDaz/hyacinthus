# 风信子 · 雨课堂学生客户端

一个面向学生的雨课堂（Yuketang）第三方客户端，Android、iOS/iPadOS、HarmonyOS 三端，纯本地直连官方接口、无中间服务器。

- Android：Java + 原生 Activity，`minSdk 26 / targetSdk 35`，包名 `io.github.rainstudent`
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
| 位置签到（经纬度 + 范围校验） | ✅ | ✅ | ✅ |
| 课件导出 PDF | ✅ | ✅ | ✅ |
| 离线查看已缓存课件 | ✅ | ✅ | ✅ |

手机号登录未实现：官方登录页使用腾讯验证码，在普通 WebView 中白屏/被裁切，故入口已隐藏。

## 目录结构

```
android-client/   Android 源码、构建脚本（javac + d8 + aapt2，无需 Gradle）
ios-client/       iOS SwiftUI 工程（XcodeGen），含 Info.plist 配置
harmony-client/   HarmonyOS ArkTS 工程（DevEco Studio / hvigor）
notes/            交接文档、协议记录、实验与测试报告
scripts/          逆向/抓包/探测脚本（Python、Node）
artifacts/        已构建的 APK、未签名 IPA 与正式签名 HAP
.github/          GitHub Actions（iOS 未签名 IPA 构建）
```


## 构建

### Android（Windows）

工具链：Android SDK（`build-tools/35.0.0` + `platforms/android-35`）+ JDK 17。

```powershell
cd android-client
.\build-debug.ps1 -Sdk 'd:\Yuketang-Tools\toolchain\AndroidSdk'

.\build-release.ps1 -Sdk 'd:\Yuketang-Tools\toolchain\AndroidSdk' `
  -Keystore '<你的>.jks' -StorePass '<密码>' -KeyAlias 'hyacinthus'
```

产物：`android-client/app/build/rainstudent-debug.apk` 或 `hyacinthus-release.apk`。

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
$env:DEVECO_SDK_HOME = 'D:\DevEco Studio\sdk'
cd harmony-client
& 'D:\DevEco Studio\tools\hvigor\bin\hvigorw.bat' assembleHap --no-daemon
```

产物：`entry/build/default/outputs/default/entry-default-unsigned.hap`。

签名：
- 日常测试：在 DevEco 中登录华为账号并勾选「自动生成签名文件」，Profile 会登记 Mate 80 Pro 与 MatePad 11.5 S，构建后 `hdc install -r entry-default-signed.hap`
- 正式发布：AGC 发布证书 + 发布 Profile（`HyacinthusRelease`），用 `hap-sign-tool` 对 unsigned HAP 签名（参数见 [`harmony-client/README.md`](harmony-client/README.md)）；正式签名包不能 `hdc` 侧载

## 安装

最新构建见 [Releases](https://github.com/ZYTEric/hyacinthus/releases)：

- Android：下载 `hyacinthus-1.0.1-release.apk` 直接安装（需允许安装未知来源），或使用仓库内 `artifacts/风信子-1.0.1-release.apk`。
- iOS：下载 `Hyacinthus-1.0.1-unsigned.ipa`，用 [Sideloadly](https://sideloadly.io/) / AltStore 配合免费 Apple ID 自签；
  免费签名 7 天有效、最多 3 个 App，到期重新签名即可，本地数据不会丢失。
- HarmonyOS：下载 `Hyacinthus-1.0.1-harmony.hap`（AGC 发布证书正式签名，仅用于归档与正式渠道，不能 `hdc` 侧载）。
  日常安装到已登记设备请用 DevEco 自动签名生成的调试包。

当前版本校验值（SHA-256）：

```
APK  E6419E7932F86A73573A1C503E939FCA4EA2F962FA783FA957354C7A0F55D428
IPA  31803268BB850F05FE004FFB8BB15329815EE474E8230C6458CFD58FC668C530
HAP  A1AEF92532B1A53CE18019F3F4D3735D9E267BF1B4D19118B5FEFBA722E5179F
```

## 协议与实现要点

- 签到：`POST /api/v3/lesson/checkin`（`{"lessonId","source":21,"joinIfNotIn":true}`），响应头 `Set-Auth`
- 课堂列表：`GET /api/v3/classroom/on-lesson`
- 课件：`GET /api/v3/lesson/presentation/fetch?presentation_id=`
- 答题：`POST /api/v3/lesson/problem/answer`，失败走 `/api/v3/lesson/problem/retry`
- 位置签到：`/api/v3/lesson/location-checkin/{teacher-state,eligibility,preview,submit}`
- WebSocket：`wss://www.yuketang.cn/wsapp/`，`hello` / `xintiao`(30s) / `slidenav`
- 必需 Cookie：`sessionid`、`sid`、`csrftoken`、`django_language`

更完整的记录见 [`notes/HANDOVER-2026-11-22.md`](notes/HANDOVER-2026-11-22.md)。

## 已知限制

- `lesson_info_v2` 对部分课堂返回 500，课件需等教师开始放映后由 WebSocket 下发
- 位置签到的服务端字段由抓包反推，未在教师真实开启时完整验证
- iOS 使用免费 Apple ID 自签，7 天需重签一次（功能本身已在 4 台 iPhone/iPad 真机验证正常）
- HarmonyOS 正式签名包不能直接侧载，日常测试需用 DevEco 调试签名（仅限已登记设备）
- 未实现手机号登录；无课表功能

## 许可

未附带开源许可证，未经作者许可请勿转载或分发。
