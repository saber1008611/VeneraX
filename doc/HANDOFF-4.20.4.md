# VeneraX 交接日志：4.20.4（2026-11-21）

## 1. 当前状态

- 主工程：`G:\code\venera\VeneraX`
- 分支：`master`
- 版本：`4.20.4+599`
- 平板：联想 TB371FC `HA1ZW5E1`，已安装 `4.20.4 / 5990`
- 本地提交，不 push

4.20.3 已验证的 C2 零拷贝架构没有改动：普通原图仍走 ReaderRawTextures，
增强页仍走 ncnn Vulkan → AHardwareBuffer → Flutter Texture。4.20.4 只补冷章
可观测性和下一章头部预取。

## 2. 本次改动

- `lib/network/images.dart`
  - 新增 `ReaderIO` 日志，区分 `disk` / `disk-invalid` / `network`。
  - 网络页记录 `waitMs`（下载槽排队）、`fetchMs`、`writeMs`、`totalMs`、
    `bytes`、`priority`；磁盘页记录 `lookupMs`、`readMs`、`totalMs`。
- `lib/pages/reader/images.dart`
  - `_precacheImageEntry` 记录 `source=decode` 和 `resolveMs`。
- `lib/pages/reader/continuous_mode.dart`
  - `_prepareRawPageTexture` 记录 `source=raw-texture`。
  - 距章末 8 页时加载下一章元数据，并以 `preload` 优先级预取前 3 页；
    合并双页时同时预取第二页。
- `lib/foundation/image_enhance/acnet_upscaler.dart`
  - 增强缓存命中记录 `source=acnet-cache`；`Upscaled` 日志补页码。
- `pubspec.yaml`：升至 `4.20.4+599`。

## 3. 验证

- 目标文件 `dart analyze`：No issues found。
- 相关单测通过；RTL 用例因测试环境缺 `flutter_qjs_plugin.dll` 失败，与本次改动无关。
- arm64 release 构建、覆盖安装成功；`versionName=4.20.4`、`versionCode=5990`。
- 真机日志确认 `ReaderPrefetch next chapter=11 head pages=[1, 2, 3]`。
- `ReaderIO` 可区分磁盘命中、网络下载、解码和 raw texture 准备。

## 4. 尚未闭环

- 快速历史协议会越过仍在下载的页面，不能再用来判断冷章体验。
- 慢速协议 `900px/1100ms/gap350` 已跑前 3 轮：`0.35 / 0.46 / 0.35%`；
  完整六轮以及关闭预取的对照仍需补齐。
- 长条漫、动画、翻译、自定义处理和缩放仍需逐项回归。
- C2 的 Surface 销毁、后台恢复、连续多页落地和快速跨页仍需压力测试。

## 5. 结论

4.20.4 是冷章优化的观测与预取版本，不改变已经验证过的热缓存 C2 路径。
后续若慢速六轮仍高于 0.9%，应先看 `ReaderIO` 的实际分项，再决定是否调整
预取距离、下载优先级或首次解码策略。
