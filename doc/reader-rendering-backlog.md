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
