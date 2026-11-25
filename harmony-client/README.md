# 风信子（雨课堂学生端 · HarmonyOS）

ArkTS + ArkUI 的 HarmonyOS 客户端，功能与 Android 1.0.1 / iOS 版对齐。

## 环境

- DevEco Studio 26.0（内置 HarmonyOS SDK API 26、hvigor 6.26.20、hdc）
- 包名：`com.hyacinthus.hmos`（AGC 新控制台不允许包名含保留字 `harmony`）
- 目标设备：HarmonyOS 5.0 及以上（工程 `compatibleSdkVersion` 为 `5.0.0(12)`）
- 已在 Mate 80 Pro、MatePad 11.5 S（HarmonyOS 7.0.0.111）上验证编译与安装

## 目录

```
AppScope/                 应用级配置与图标
entry/src/main/ets/
  entryability/           UIAbility 入口
  common/Api.ets          接口层（签到/课件/答题/位置签到/扫码登录）
  common/Models.ets       数据模型
  common/Store.ets        多账号与内存缓存
  common/Socket.ets       课堂 WebSocket（hello / 心跳 / 重连）
  pages/Index.ets         上课 / 课件 / 设置
  pages/LessonPage.ets    放映页、全览、答题面板
```

## 构建

```powershell
$env:DEVECO_SDK_HOME = 'D:\DevEco Studio\sdk'
cd harmony-client
& 'D:\DevEco Studio\tools\hvigor\bin\hvigorw.bat' assembleHap --no-daemon
```

产物：`entry/build/default/outputs/default/entry-default-unsigned.hap`

安装到真机需要签名：在 DevEco Studio 中登录华为账号 →
File → Project Structure → Signing Configs → 勾选 **Automatically generate signature**，
之后运行：

```powershell
$hdc = 'D:\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
& $hdc install entry\build\default\outputs\default\entry-default-signed.hap
```

## 已实现

- 扫码登录、多账号保存与切换（preferences 持久化）
- 课堂列表、签到（`source:21`）、进入课堂
- 课件加载、WebSocket `slidenav` 跟随翻页、全览缩略图
- 随堂答题：单选 / 多选 / 填空，提交失败自动走 `/problem/retry` 补交
- 位置签到：teacher-state → eligibility → 定位 → preview → 范围校验 → submit
- 课件磁盘缓存：整套课件 JSON + 全部页面图片落到 `filesDir`，可在「课件」页离线打开或删除
- PDF 导出：把缓存的 JPEG 直接嵌入 PDF（DCTDecode），通过系统文件选择器保存

## 未实现 / 待验证

- 缓存没有过期时间与容量上限，需在「设置 → 清空课件缓存」手动清理
- 手机号验证码 / 手机号密码登录（与 Android、iOS 一致暂不提供）

## 签名说明

- 正式签名：AGC 发布证书 + 发布 Profile（`HyacinthusRelease`，包名 `com.hyacinthus.hmos`）。Release 中的 HAP 即用该材料签名，材料在 `风信子应用签名/harmony-release.{p12,cer,p7b}`（不随仓库分发）
- 日常测试：DevEco 自动签名（调试证书 + Debug Profile），Profile 设备列表为 Mate 80 Pro 与 MatePad 11.5 S；换机需连接设备后重新生成
- 正式签名包无法用 `hdc install` 侧载（not trusted app source），调试包仅用于已登记设备
- 调试包与正式包共用包名 `com.hyacinthus.hmos` 与 versionCode（1000002），用 `hdc install -r` 可互相覆盖安装并保留应用数据；后续发布新版本时两者 versionCode 需同步递增，调试包的 versionCode 不得低于已安装的正式包
