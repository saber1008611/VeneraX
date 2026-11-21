# VeneraX 交接日志：4.20.8（2026-11-21）

## 1. 当前状态

- 主工程：`G:\code\venera\VeneraX`
- 分支：`master`
- 版本：`4.20.8+603`
- 平板：联想 TB371FC `HA1ZW5E1`，已安装 `4.20.8 / 6030`
- 本次提交包含 4.20.7 与 4.20.8 两批改动，不 push
- 更早的 4.20.6 已提交为 `bcfd8cba`：九宫格点击区域、默认左上上一章/右上下一章、
  画廊章末继续点下一页自动进入下一章，旧四边点击配置已移除。

## 2. 4.20.7：200 px/s 急停

- `lib/pages/reader/continuous_mode.dart` 恢复 `_SnapStopScrollPhysics`。
- 弹道速度降到 **200 px/s** 时立即停下；旧版 500 px/s 因尾部顿挫被移除，
  这次阈更低，只截掉慢速滑行尾巴。
- 位于滚动边界外的回弹不会被冻结。

## 3. 4.20.8：云盘阅读器专属降低构建窗口

真机诊断（云盘 ZIP，`01 : 20/97`，6 次 1200px/800ms 滑动）：

- `drop=2.61%`，`p99=13.93ms`，`max=48.70ms`。
- 坏帧集中在 UI isolate：`build=9~12ms`、`lateUi`、`uiStalls`；
  `raster` 只有 1~7ms，`perf=` 为空。
- `ReaderIO` 在同一窗口准备 `page=21..28` 的 raw texture；网络取图 16~51ms，
  磁盘读取 1~4ms。
- 根因是连续模式默认 4 屏 cacheExtent 在云盘矮横向页上一次覆盖 6~8 张图，
  且这些页都会立即开始构建/纹理准备。

修复仅在云盘源生效：

- 连续模式 cacheExtent：4 屏 → 2 屏；
- 纹理预热前瞻：2 页 → 1 页；
- 空闲预解码窗口：1 页；
- 在线阅读器和本地漫画保持原逻辑。

## 4. 验证

- `dart analyze`：目标文件 No issues found。
- `continuous_reader_navigation_test.dart`、`continuous_reader_repivot_test.dart`
  共 12 条通过。
- arm64 release 构建、覆盖安装成功；设备 `versionName=4.20.8`、
  `versionCode=6030`。

## 5. 尚未闭环

- 修复后的云盘真机复测未完成，需要对比 `ReaderFrames` 的 `build90`、
  `lateUi`、`uiStalls` 和 `ReaderIO` 中 raw texture 的时间分布。
- 长条漫、PDF/MOBI、章节评论、翻译和缩放仍需逐项回归。
- 如果 2 屏仍卡，下一步对 raw texture 准备加云盘专属并发闸，而不是继续
  降低在线阅读器的预取窗口。

## 6. 结论

4.20.8 只针对云盘连续阅读器的“多页同时进入”做收窄；没有修改 C2 纹理架构、
下载队列并发或在线阅读器行为。
