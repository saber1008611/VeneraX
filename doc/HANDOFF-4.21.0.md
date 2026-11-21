# VeneraX 交接日志：4.21.0（2026-11-21）

## 1. 当前状态

- 主工程：`G:\code\venera\VeneraX`
- 分支：`master`
- 版本：`4.21.0+605`
- 平板：联想 TB371FC `HA1ZW5E1`，已安装 `4.21.0 / 6050`
- 接手时设备是 `4.20.9 / 6040`，本地源码是 `4.20.8+603`；本次已统一到
  `4.21.0+605` 并覆盖安装。
- 当前设备已打开阅读器：`第07卷 117/202`，可直接继续测试。
- 本地改动未提交、未 push。

## 2. 本次改动

### 2.1 低清页面预览缓存

新增 `lib/foundation/reader_page_preview.dart`：

- 从页面已经落盘的编码文件生成低清预览，不额外发起网络请求。
- 预览目标宽度约为物理屏宽的 `0.55`，并限制在 `320~900px`。
- 单张预览限制 `1.2MP`，缓存最多 6 项，按 LRU 淘汰。
- 每个调用方拿到独立的 `ui.Image.clone()`，缓存销毁不会影响仍在显示的页面。
- 淘汰/清空用 microtask 延后释放，避免阅读器关闭时与正在返回的预览 clone 竞争。

接入 `lib/pages/reader/raw_page_image.dart`：

- `RawPageImage` 在依赖建立后启动预览加载。
- 原生纹理尚未准备好时，用预览替代转圈/纯色占位。
- 原生纹理失败回退 `ComicImage` 时，把预览作为 `loadingPlaceholder`。
- 页面 key 变化、widget 销毁时释放自己持有的预览 handle。

阅读器生命周期 `lib/pages/reader/reader.dart`：

- 新建阅读器会话时 `ReaderPagePreviewCache.instance.clear()`。
- 退出阅读器时再次清空，避免旧图片 key 复用后显示上一本的预览。

### 2.2 连续模式构建窗口按页高/来源收敛

`lib/pages/reader/continuous_mode.dart` 新增 `_effectiveBuildScreens()`：

- 云盘阅读器：构建窗口最多 2 屏（保留 4.20.8 的修复）。
- 当前页高宽比 `>= 3` 的长条页：构建窗口最多 2 屏。
- 当前页高宽比 `>= 2`：构建窗口最多 3 屏。
- 普通漫画页：继续使用用户设置，范围仍为 `2~6` 屏。

这里只收窄 `CustomScrollView.scrollCacheExtent`，即“进入 widget 树并解码”的范围；
`_preDownloadAround()` 的网络预取距离不变，因此不会因为收窗口而减少已下载页。

## 3. 为什么做这两项

- 4.20.9 真机热缓存慢滑已经很好：`p50=2ms`、`p90=2~3ms`、`p99=10~13ms`，
  但冷页/texture 准备期间仍可能出现转圈或纯色空白。
- 同一批 `ReaderFrames` 里偶发慢帧主要仍是 `build=9~14ms`、`uiStalls=10~16ms`，
  继续增加纹理槽或缩短 reveal 延时不会解决这一类 UI isolate 峰值。
- Mihon 的 `PagePreviewCache` 证明“同页低清预览”比白/黑占位更稳；
  `WebtoonViewer` 则把预载窗口和构建窗口分开。本次只移植这两个低风险点，
  不改动 C2、raw texture 池和 ACNet 调度。

## 4. 验证

- 目标文件 `dart analyze`：No issues found。
- 相关单测 19 条通过：
  - `continuous_reader_navigation_test.dart`
  - `continuous_reader_repivot_test.dart`
  - `reader_local_page_read_test.dart`
- arm64 release 构建成功：
  - `flutter build apk --release --no-pub --target-platform android-arm64`
- 覆盖安装成功：`versionName=4.21.0`、`versionCode=6050`。
- 新版本 6 次慢滑冒烟：`p50=2ms`、`p90=3ms`、`p99=9~14ms`，
  `janky 0~1`，未见 `Image was disposed`、`E/flutter` 或崩溃日志。
- 构建前恢复了 pubspec 资产检查需要的 `doc/guide.zh.md`、`doc/guide.en.md`、
  `doc/import_comic.md`，否则 release 构建会因缺资产失败。

## 5. 尚未闭环

- 预览目前只覆盖 `RawPageImage` 和它的 `ComicImage` 回退；
  `BandedRawImage`、增强 bitmap 路径和画廊模式尚未接入。
- 窗口上限依赖 `ComicImage.knownPageSize()`；页面尺寸未知时仍按用户设置执行，
  等 header/codec 报出尺寸后才会生效。
- 冷章跨章、长条漫、动画、翻译、自定义处理、缩放和云盘 PDF/MOBI 仍需逐项回归。
- 本次只做了 6 次慢滑冒烟，没有补齐历史六轮 A/B，也没有重新统计内存峰值。

## 6. 下一步建议

- 先让用户实测冷页打开、长条页、跨章和退出重进阅读器。
- 若长条页仍出现空白，优先把同一个预览层接到 `BandedRawImage`，而不是继续降
  `cacheExtent`。
- 若 `build/lateUi` 仍高，先记录坏帧对应的 `ReaderIO` 和页面尺寸，再决定是否
  把构建窗口进一步固定为 2 屏；不要回到增加 C2 槽数。
- 若预览本身带来额外 UI 峰值，优先把预览解码改成固定小尺寸或延后到 idle，
  而不是关闭已有 raw texture 路径。

## 7. 改动文件

- `lib/foundation/reader_page_preview.dart`（新增）
- `lib/pages/reader/raw_page_image.dart`
- `lib/pages/reader/continuous_mode.dart`
- `lib/pages/reader/reader.dart`
- `pubspec.yaml`

## 8. 结论

4.21.0 给冷页增加同页低清预览，并把长条页/云盘的“同时进入构建”窗口收窄；
没有改动已经验证过的 C2 零拷贝、raw texture 池和网络预载逻辑。
