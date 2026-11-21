# 阅读器渲染待办（P0 之后）

记录时间：2026-11-20

## 已完成（P0，4.18.x）

- 画廊：surface-ready 门槛、屏幕级预览层、翻页前预热相邻页、分层淡入、
  滚动/翻页期间降 `FilterQuality`、每页 `RepaintBoundary`。
- 连续模式：惯性速度降到 500px/s 时急停；滚动中超分落地直接切换、不跑
  整屏淡入；没有超分层时不套 `AnimatedOpacity`。

P0 的目标是“翻页帧里不再解码、不再出现白帧”，不改变页面模型和手势。

## P1：把翻页变成纯合成

### P1a 页面快照 + 翻页合成器（优先）

- 静止时把当前页（双页时整屏 spread）抓成屏幕大小的 `ui.Image`，放入
  LRU；翻页只对快照做位移/透明度动画。
- 快照只在静止时抓，绝不在翻页帧里 `toImage()`。
- 失效条件：缩放、旋转、超分图替换、章节切换。
- 内存预算：0.75x~1.0x 屏幕分辨率，保留当前页 ±1，预算 96~128MB。
- 验收：翻页帧 0 次图片解码/纹理上传；build+layout+paint < 4ms，
  raster < 8ms；连续快速点翻 50 次无白帧。

### P1b 双页/合并页预合成

- 同屏 2 图、双页合并时，静止状态把两页合成一张整屏 surface；
  翻页搬一张，缩放时回退到两张独立图。
- 复用 P1a 的缓存和失效逻辑。

### P1c 统一 SurfaceCache

- 按 `(chapter, page, variant, width)` 索引，显式 refcount + 字节 LRU，
  统一管理 raw、屏幕预览、超分图、翻页快照。
- 替换目前分散的 Flutter ImageCache、`_decoded`、`_rawProviders`。
- 验收：同一页在一次会话内只解码一次；内存压力下不出现白占位。

## P2：连续模式与原生渲染

### P2a 连续模式原生区域解码 / band 预览

- 超长条图不再整张解码；按视口区域解码 band，先画屏幕级预览，再补清晰 band。
- 这是连续模式继续提升流畅度的关键，Dart 侧无法低成本完成，需要原生
  `BitmapRegionDecoder` 等价能力。

### P2b 单画布画廊

- 用一个 `CustomPaint` 画当前页 + 相邻页，自己维护缩放/平移/吸附，替换
  `PhotoViewGallery` 的每页 widget 树。
- 风险最高，放在 P1a/b 之后评估。

### P2c 原生 Texture / PlatformView

- Android 走 AHardwareBuffer/Texture，Windows 走 D3D11/ANGLE 共享纹理；
  Flutter 只负责 UI 覆盖层。

## 待验证的实验

- 超分队列再增加 2 页（`boostWindow`/`idleWindow`）：现有实测把 idle
  window 放宽到 6 曾变差（4.26% vs 2.83% 超预算帧），不建议直接加；
  如要试，做 A/B 并记录 jank。
- 超分图更早出现：滚动期间提前恢复推理会与合成抢 GPU；优先优化单页
  耗时或预览层，而不是缩短滚动暂停。
- 连续模式急停阈值 500px/s 的体感：如仍掉帧，再加 120ms 超分恢复延迟。

---

## 24. 4.19.6 → 4.20.0：普通原图外部纹理与 C2 复查（2026-11-21）

### 24.1 检查点与实现边界

- `f80e1f8b` 是 4.19.6 本地检查点，未推送。
- 4.20.0 新增独立 `ReaderRawTextures`，不复用 ACNet 的 C2 槽池：
  Android `ImageDecoder` 在单 worker 解码硬件 Bitmap，再通过
  `Surface.lockHardwareCanvas()` 写入 Flutter `SurfaceProducer`。
- Dart 侧新增 `ReaderRawTexturePool` / `RawPageImage`：4 槽、20 秒超时、
  key/path 校验、pending 去重、LRU 淘汰、Surface 销毁通知和位图回退。
- 原生纹理解码预算 6MP，源图超过 32MP、高度达到宽度 4 倍、动画、
  API 28 以下或原生失败均回退；翻译、自定义处理、shader、反色仍走旧路径。
- 连续模式 ACNet C2 开关 `_kUsePageTextures` 在本检查点仍为 `false`。
  普通原图外部纹理不代表增强页也已恢复零拷贝。

### 24.2 首轮问题与修正

- 4.19.7 首轮画面正确，但缓存窗外页面也争用纹理，慢滑 `drop=3.09%`，
  texture id 快速增长。修正为当前页 ±1 才主动发起显示解码，预加载使用
  剩余槽；native busy 短暂等待重试，非可见页不额外启动位图解码。
- 用户发现左下角没有超分进度。根因是 `preferRaw` Provider 的既有语义会
  跳过 ACNet 入队，新原图链路因此绕过了超分调度，并非进度条控件被删除。
- 修复为“原图上屏”和“提交 ACNet”分离：可见原图、原生预加载、位图
  预加载都显式调用去重后的 `enqueueReaderRawEnhancement`，不为了触发
  超分再物化一张 `ui.Image`。4.19.8 真机重新出现“增强中 / 待处理”，
  原生 ACNet 完成该批队列后进度按原逻辑隐藏。
- 位图回退组件重新参与可见图片加载状态判断，避免自动滚动越过未出图页。

### 24.3 构建与真机数据

环境：HA1ZW5E1，骁龙 870 / Adreno 650，1840×2944、144Hz。

- 4.20.0 arm64 release 构建、安装成功；全 `lib` analyzer 为 24 条既有
  warning/info、0 error。
- 普通原图原生解码常见约 20～50ms，硬件 Canvas 上屏多数约 1～4ms；
  首轮及前后台恢复截图均无白页、透明页、错图或方向错误。
- 同源码 A/B（4.19.9 仅是关闭新原图路径的内部对照版，不是正式功能版）：

  | 版本/路径 | 慢滑 900px/1100ms/gap350 | 快滑 1200px/320ms/gap150 |
  |---|---:|---:|
  | 4.19.9 对照，raw external off | 5.08% / 4.87% | 5.38% |
  | 4.19.8，raw external on | 1.29% / 1.25% | 2.13% |
  | 4.20.0 最终候选复测 | 1.97% / 2.33% | 2.62% |

- 用 4.7.2 的历史协议（进阅读器 2.5 秒后，12×1500px/260ms）复测
  4.20.0：`drop=1.77%`、`p99=34.59ms`。好于位图对照，但尚未达到历史
  0.90% 均值，不能宣称稳定 144Hz。
- 内存采样未见持续无界增长；普通原图池与增强页缓存会提高 Graphics
  预算，后续 C2 复测仍需同场记录，不只比较单次 PSS。
- 已验证普通原图、ACNet 入队、慢快滑和前后台恢复。长条漫、动画、翻译、
  自定义处理等仅确认保留回退代码，未逐项真机回归；旧“长图一截一截
  移动”问题不能视为已解决。

### 24.4 4.7.2 的 0.90% 与当前差异

- 历史提交：`976a9949772ac84a095eaa500be81b69bf1bc7fe`，版本 4.7.2，
  时间 2026-11-17 14:47:41 +0800。
- 当时六轮 `0.64 / 0.81 / 0.93 / 0.94 / 1.00 / 1.06%`，均值 0.90%，
  不是每轮固定 0.90%；mihon-webdav 同基准为 0.91%。
- 关键路径是 ACNet Vulkan 输出直接写 AHardwareBuffer，再由外部纹理显示，
  避免增强页 `ui.Image` 物化与首次整页上传。
- 当前 C2 的后台 present、槽位 pin、owner 映射和常驻原图底层应保留。
  不能直接回退 4.7.2：旧 `PageTextureView.initState()` 首次 present 会把
  EGL 交换放进落地帧，后续实测平台线程曾阻塞约 41.9ms。
- 旧“外部纹理导致分段移动”与滚动开始/结束时重绑图片混在一起；后者已
  移除，因此不能据此判定当前结构下 C2 仍有运动延迟。
- 白采样风险尚未根治：`scheduleFrame + 32ms`、一次 `FrameTiming` 和
  80ms 强制揭示都只是时间启发式，不能保证包含新 Texture 的光栅帧已经
  上屏。80ms 兜底在卡顿时仍可能提前撤掉原图。

### 24.5 下一阶段实施约束（本提交时尚未改 C2）

1. 保留普通原图池和 `_PageLayers`，只恢复 ACNet 增强层 C2，并保留 A/B
   对照能力；两条池的生命周期继续独立。
2. 保留后台 present，增加 token/内容代次校验，防止延迟返回时槽位已变。
3. 改为 post-frame 后等待确实包含新 Texture 的后续光栅帧；确认前绝不
   撤掉原图，Android 不用 80ms 定时器强行揭示。
4. C2 先保持 4 槽，不直接恢复 4.7.2 的 8 槽，避免与普通原图 4 槽叠加
   出不可控显存。
5. 冷/暖增强缓存分别跑六轮历史协议，检查白页、错图、ACNet 进度、帧率
   与 Graphics；目标是重新接近 0.9%，但不得提前承诺数值。

本检查点代码与本文一起提交；不推送，后续 C2 改动从该点单独审查。
## 25. C2 恢复后的真实根因与 0.178% 热缓存六轮（4.20.3）

### 25.1 表面症状：1.77% 与 3%～5% 交替

4.20.1 首次恢复 C2 后，历史协议 `12×1500px/260ms` 六轮为
`1.77 / 5.27 / 5.77 / 5.11 / 5.29 / 5.62%`。画面没有白页，但每轮 p99
都稳定落在 `34.5～34.9ms`，>2x 约 4%，并且左下角增强进度在滚动结束后
仍在继续推进。伪 144Hz 的 34.7ms 正是“每两三个 present 卡一帧”，不是
模型本身慢。

### 25.2 根因一：Vulkan descriptor pool 被永久耗尽

`ahb_vulkan_probe.cpp` 每复制一页都会 `vkAllocateDescriptorSets`，结束时
`vkFreeDescriptorSets`。但 descriptor pool 没有设置
`VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT`，此时
`vkFreeDescriptorSets` 是 no-op；32 个 set 全部用完后，后续每一页都报：

`ReaderTexture: page texture copy failed: vkAllocateDescriptorSets failed -1000069000`

`-1000069000` 是 `VK_ERROR_OUT_OF_POOL_MEMORY`。因此前 32 页还能偶尔
看到增强纹理，之后 C2 已事实上失效，只留下原图和持续的失败尝试。该缺陷
从 4.7.2 的同一份 native 代码继承而来；4.7.2 六轮碰巧没有超过 32 次
增强页复制，所以历史 0.90% 没有被它污染。

4.20.2 加上 `FREE_DESCRIPTOR_SET_BIT` 后，连续 token 33～108 均正常
`page texture ready`，没有一条 copy failed；同场三轮为
`1.83 / 4.90 / 1.66%`，证明池修复有效，但冷页与滑动结束后的补算仍在
拖帧。

### 25.3 根因二：划过的页仍留在 C2 队列里

`setCurrentPage` 只更新 priority，没有删除已经划过的请求；`dropOutside`
没有调用方。连续阅读一次慢拖会跨十几页，滚动时 C2 暂停，恢复后按页码
从小到大补算这些旧页。日志表现为停止滑动后每 0.3～0.5 秒仍有一次
`page texture ready/uploaded`，左下角长期“待处理 5”，合成器持续被
多兆像素复制和推理批打断。4.20.2 三轮里的 4.90% 就出现在这种尾随补算上。

4.20.3 在 `setCurrentPage` 中只保留当前页、前一页和向前预取窗口，删除
`page < current - 1` 的队列请求；`_drainLandingQueue` 取到已划过的落地项
时直接跳过，不再为离屏 entry 触发重建。日志确认逐页
`dropped 1 stale page(s) behind page N`，停止后不再连续上传旧页。

### 25.4 4.20.3 实测

所有数据均为联想 TB371FC（骁龙 870 / Adreno 650 / 1840×2944 / 144Hz），
历史协议：进阅读器 2.5s 后，12 次 1500px/260ms 慢拖，间隔 150ms。

冷/跨章场：第 05 话 P1 起跑，六轮跨到第 08 话：

| 轮次 | frames | p50 | p99 | drop | >2x |
|---|---:|---:|---:|---:|---:|
| r1 | 2163 | 6.94 | 7.24 | 0.18% | 0.1% |
| r2 | 2143 | 6.94 | 7.28 | 0.37% | 0.0% |
| r3 | 2103 | 6.94 | 7.91 | 0.81% | 0.4% |
| r4 | 2054 | 6.94 | 14.01 | 1.70% | 1.0% |
| r5 | 2041 | 6.94 | 27.78 | 1.52% | 1.2% |
| r6 | 2064 | 6.94 | 14.12 | 1.55% | 1.1% |

六轮均值 1.02%。前 3 轮仍在已缓存的第 05/06 话，均值 0.45%；后 3 轮
进入新章节，包含网络取图、首次原始解码和首次增强，均值 1.59%，是当前
唯一高于 0.9 的区间。

热缓存复测：重新从第 05 话 P1 起跑，同样六轮跨到第 08 话（图像、增强
纹理均已缓存）：

| 轮次 | frames | p50 | p99 | max | drop |
|---|---:|---:|---:|---:|---:|
| r1 | 2142 | 6.94 | 7.25 | 13.87 | 0.09% |
| r2 | 2153 | 6.94 | 7.26 | 20.82 | 0.14% |
| r3 | 2144 | 6.94 | 7.24 | 20.86 | 0.19% |
| r4 | 2148 | 6.94 | 7.24 | 13.88 | 0.14% |
| r5 | 2139 | 6.94 | 7.26 | 14.01 | 0.28% |
| r6 | 2140 | 6.94 | 7.27 | 34.69 | 0.23% |

**六轮均值 0.178%**，`p50=6.94ms`、`p99=7.25ms`，低于历史 4.7.2 的
0.90% 和 mihon-webdav 的 0.91%。六轮结束后截图仍为第 08 话 P7/17，
画面完整，无白页、透明页、错图或方向错误；左下角增强进度已消失。

### 25.5 结论与下一阶段

- 历史 0.90% 不是不可达；C2 零拷贝纹理在 token 校验、descriptor pool
  修复和旧页队列裁剪后，热缓存已经做到 0.178%。
- 当前 1.02% 的平均不是渲染路径退化，而是每跨入一个新章节都要重新
  下载、解码首屏原图和做首次增强。不能把跨章冷加载的 1.5% 归因于 C2。
- 下一阶段若要继续压冷章，应做章节级图片预取和磁盘缓存命中统计，而不是
  再增加纹理槽或改 reveal 时序。长条漫、动画、翻译、自定义处理和缩放
  仍需逐项回归。

4.20.3 变更：`ahb_vulkan_probe.cpp` 增加 pool free 标志；
`acnet_upscaler.dart` 增加当前页旧请求裁剪和落地跳过；`pubspec.yaml`
升至 `4.20.3+598`。

## 26. 4.20.4：冷章 IO 观测与下一章头部预取（2026-11-21）

### 26.1 改动

- `lib/network/images.dart` 新增 `ReaderIO` 日志，逐页记录：
  - `source=disk`：缓存查询、文件读取、总耗时、字节数；
  - `source=network`：槽位等待、网络取图、写缓存、总耗时、优先级；
  - `source=disk-invalid`：下载路径遇到不可用缓存时的删除。
- `lib/pages/reader/images.dart`、`continuous_mode.dart` 增加 `source=decode`
  与 `source=raw-texture`，把解码/原生纹理准备耗时和网络取图分开。
- `acnet_upscaler.dart` 增加 `source=acnet-cache`，并在 `Upscaled` 日志中补页码。
- 连续模式在距章末 8 页时提前加载下一章元数据，并以 `preload` 优先级预取
  下一章前 3 页（合并双页时连同第二页）；不改变可见页优先级、C2 槽数或 reveal 时序。
- 版本升至 `4.20.4+599`，正式版不保留隐藏 A/B 开关。

### 26.2 验证与注意

- 目标文件 `dart analyze`：No issues found。
- `continuous_reader_navigation_test.dart`、`continuous_reader_repivot_test.dart`、
  `acnet_upscaler_test.dart` 通过；`continuous_reader_rtl_test.dart` 因测试环境缺少
  `flutter_qjs_plugin.dll` 在初始化阶段失败，不是本次改动引入。
- arm64 release 构建、覆盖安装成功；设备版本 `4.20.4 / 5990`。
- 真机确认 `ReaderPrefetch next chapter=11 head pages=[1, 2, 3]`，
  且随后的 `ReaderIO` 分别出现磁盘命中或网络下载记录。
- 历史快滑协议（`1500px/260ms`）不再作为冷页结论：实测会越过仍在下载的页，
  预取开启六轮为 `0.76 / 1.00 / 1.10 / 0.86 / 1.97 / 0.61%`，只能说明
  预取没有引入渲染回归，不能证明冷页主观可见性改善。
- 慢速协议（`900px/1100ms/gap350`，每轮 38 次）前 3 轮为
  `0.35 / 0.46 / 0.35%`；完整六轮与关闭预取的对照仍需补齐。
- 下一阶段结论应以慢速、页面实际加载完成的阅读行为为准；若慢测仍高于 0.9%，
  再判断是首次解码、网络还是增强阶段，不能回到增加 C2 槽数或固定延时 reveal。

## 27. 4.20.7/4.20.8：200px/s 急停与云盘专属构建窗口（2026-11-21）

### 27.1 4.20.7：恢复 200 px/s 急停

- 连续模式重新接入 `_SnapStopScrollPhysics`，弹道速度降到 `200 px/s` 后直接停住。
- 旧版 500 px/s 急停因尾部明显顿挫被移除；本次阈值更低，只截掉更慢的滑行尾巴。
- 越过滚动边界时仍交给 Bouncing/Clamping 物理处理，不会冻结回弹。

### 27.2 4.20.8：云盘阅读器减少同时进入的图片

云盘阅读器真机日志（NARUTO 01.zip，`01 : 20/97`，6 次 1200px/800ms 滑动）：

- SurfaceFlinger：`drop=2.61%`、`p99=13.93ms`、`max=48.70ms`。
- `ReaderFrames` 坏帧以 UI 线程为主：
  - 常见 `build=9~12ms`；
  - `raster` 仅 1~7ms；
  - 批次出现 `lateUi` 与 `uiStalls`，峰值单帧 44ms，`overhead` 最高 36ms；
  - `perf=` 为空，说明 4.17.1 修掉的 cache DB 同步写不是本次根因。
- `ReaderIO` 在同一窗口连续准备 `page=21..28` 的 raw texture；网络取图本身
  只有 16~51ms，磁盘读取 1~4ms，但多页构建/纹理准备汇入 UI isolate。
- 根因：连续模式默认 4 个视口的 cacheExtent，在云盘较矮的横向页上会一次覆盖
  6~8 张图；`deferImageLoading: false` 又让这些页立即开始构建和纹理准备。

云盘专属修复（`WebDavLibrarySource.isCloudLibrarySourceKey` 判断）：

- 连续模式 cacheExtent：4 屏 → 2 屏；
- 静止后的纹理预热前瞻：2 页 → 1 页；
- 空闲预解码窗口：设备 tier 窗口 → 1 页；
- 在线阅读器和本地漫画保持原逻辑不变。

### 27.3 验证与未完成

- `dart analyze`：目标文件 No issues found。
- `continuous_reader_navigation_test.dart`、`continuous_reader_repivot_test.dart`
  共 12 条通过。
- arm64 release 构建、覆盖安装成功；设备版本 `4.20.8 / 6030`。
- 修复后的云盘真机复测尚未完成；需要重新记录 `ReaderFrames`，确认
  `build/lateUi/uiStalls` 是否下降，以及阅读过程中是否仍出现 6~8 页同时构建。
- 该修复只降低云盘连续模式的图片进入窗口，不改动 C2、下载并发和原图纹理池。
