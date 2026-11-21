# VeneraX 交接日志：4.20.3（2026-11-21）

> 本文件只描述 **4.20.3 当前状态**。仓库根目录之外的旧
> `G:\code\venera\HANDOFF.md` 主要停在 4.17.1 之前，只能当历史背景，
> 不要据此判断当前代码状态。

## 0. 接手起点

- 主工程：`G:\code\venera\VeneraX`
- 分支：`master`
- HEAD：`0c84313f fix(reader): restore C2 textures and drop stale enhancement work (4.20.3)`
- 版本：`4.20.3+598`
- 工作区：应保持干净；接手后先执行 `git status --short` 确认。
- 已安装到平板：`io.github.kyosee.venera`，versionName `4.20.3`，
  versionCode `5980`。
- **没有 push**。按项目规则，只有用户明确要求才推送。

真机：

- 联想 TB371FC，序列号 `HA1ZW5E1`
- 骁龙 870 / Adreno 650
- 1840×2944，144Hz；逻辑刷新预算 `6.94ms`
- root / USB 可用

常用路径：

- Flutter：`D:\flutter_sdk\flutter\bin\flutter.bat`
- Dart：`D:\flutter_sdk\flutter\bin\dart.bat`
- ADB：`C:\Users\saber\AppData\Local\Android\Sdk\platform-tools\adb.exe`
- 自动化 Python：`C:\Users\saber\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe`

## 1. 一句话现状

连续漫画阅读器的两条零拷贝显示链路都已经重新启用：

1. 普通原图：原生 `ImageDecoder` → 硬件 Bitmap → `SurfaceProducer` 外部纹理；
2. ACNet 增强页：ncnn Vulkan packed RGBA → Vulkan compute 直写
   `AHardwareBuffer` → EGLImage → Flutter `Texture`，不在 UI isolate
   物化 `ui.Image`，不做整页 CPU 回读。

4.20.3 修掉了 C2 的两个关键问题：descriptor pool 永久耗尽，以及划过的页
继续补算。热缓存历史协议六轮已经做到 **均值 0.178%**，低于历史 4.7.2
的 0.90%；p50 6.94ms、p99 7.25ms。跨新章节的冷加载场六轮均值 1.02%，
剩余差异来自网络取图 / 首次解码 / 首次增强，不是 C2 渲染路径退化。

## 2. 本次提交包含什么

提交 `0c84313f` 共 8 个文件，相对 4.20.0 的 `a284914a`：

- `android/app/src/main/cpp/ahb_vulkan_probe.cpp`
  - descriptor pool 增加 `VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT`。
  - 这是 4.20.1 后 C2 假死的根因：缺少该标志时
    `vkFreeDescriptorSets` 是 no-op；32 个 set 用完后每页都报
    `vkAllocateDescriptorSets failed -1000069000`
    （`VK_ERROR_OUT_OF_POOL_MEMORY`）。
- `lib/foundation/image_enhance/acnet_upscaler.dart`
  - `setCurrentPage` 删除 `page < current - 1` 的旧请求。
  - `_drainLandingQueue` 跳过已划过的落地项，不再为离屏 entry 重建。
  - 这两个改动解决“滑动停止后仍连续上传旧页纹理、左下角长期待处理”的尾随抖动。
- `lib/pages/reader/continuous_mode.dart`
  - 4.20.1 的 C2 reveal gate：post-frame 记录时间基线，只接受
    `vsyncStart` 严格晚于基线的下一条 `FrameTiming` 后才撤原图；已删除
    旧的 80ms 定时揭示。
- `lib/foundation/image_enhance/acnet_upscaler.dart`（同文件，token 部分）
  - `_presentingTextures`：槽位已映射但 present 未成功时，`textureFor`
    返回 null。
  - landing drain 不再把 mapped-but-not-presented 的纹理当作 ready。
- `lib/foundation/reader_texture.dart`
  - `PageTextureSlots.present(index, token)` 增加 token。
- `android/app/src/main/kotlin/com/github/kyosee/venera/ReaderTextures.kt`
  - `nativePageSlotPresent(index: Int, token: Long)`；present 前后校验 token。
- `android/app/src/main/cpp/flutter_texture.cpp`
  - JNI present 在 draw 前后锁内校验 `has_content && token`。
- `doc/reader-rendering-backlog.md`
  - 新增第 25 节，完整记录根因、冷/暖两组数据和下一阶段约束。
- `pubspec.yaml`：`4.20.3+598`。

## 3. 当前显示链路，改之前必须看懂

### 3.1 普通原图外部纹理

- Dart：`lib/foundation/reader_raw_texture.dart`
- 组件：`lib/pages/reader/raw_page_image.dart`
- Kotlin：`ReaderRawTextures.kt`
- 独立 MethodChannel：`venera/reader_raw_texture`
- 4 槽，单 worker；当前页和前后各一页优先；不做 RGBA CPU 回读。
- 有 key/path 校验、同 key 等待者、generation 防过期、LRU、保护 key、
  淘汰通知、Surface 销毁通知和 Dart 20 秒超时。
- 回退条件：高度达到宽度 4 倍、动画 GIF/WebP、API 28 以下、解码失败。

### 3.2 ACNet C2 增强纹理

- Dart：`lib/foundation/image_enhance/acnet_upscaler.dart`
- 槽池：`lib/foundation/reader_texture.dart`
- Kotlin / C++：`ReaderTextures.kt` 的 page slot 部分、
  `flutter_texture.cpp` 的 `nativePageSlot*`、`ahb_vulkan_probe.cpp`
  的 `VeneraAhbCopyPackedBuffer`。
- 4 个 `PageTextureSlot`，每个有自己的 `SurfaceProducer` 和 AHB。
- 推理完成后由 native `OnPageTexture` 在 upscale worker 上直接把 packed
  GPU 输出写进 AHB，然后发 `page texture ready`。
- `PageTextureSlots.present` 再从 AHB 画到 producer surface；此时才把
  `textureFor(key)` 暴露给页面。
- `_PageLayers` 先显示原图；等待包含新 Texture 的真实光栅帧后才撤原图。
  卡顿时不要退回固定延时，白页会复现。

### 3.3 关键日志

C2 是否真的工作，不要只看截图，查：

```powershell
adb logcat -d | Select-String "ReaderTexture: page slot attached"
adb logcat -d | Select-String "page texture ready token="
adb logcat -d | Select-String "page texture uploaded token="
adb logcat -d | Select-String "page texture copy failed"
```

正常应看到：

- `page slot attached` 4 次；
- 连续 `page texture ready token=N WxH`；
- **不应出现** `page texture copy failed ... -1000069000`。

原图纹理正常日志：

```powershell
adb logcat -d | Select-String "ReaderRawTexture"
```

## 4. 验收数据

协议固定为：进阅读器后 2.5 秒，12 次 `1500px / 260ms` 慢拖，间隔 150ms。
脚本：`G:\temp\smooth_rec.py`。

### 4.1 热缓存：目标已达到

从第 05 话 P1 起，六轮跨到第 08 话，图片和增强纹理均已缓存：

| 轮次 | frames | p50 | p99 | max | drop |
|---|---:|---:|---:|---:|---:|
| r1 | 2142 | 6.94 | 7.25 | 13.87 | 0.09% |
| r2 | 2153 | 6.94 | 7.26 | 20.82 | 0.14% |
| r3 | 2144 | 6.94 | 7.24 | 20.86 | 0.19% |
| r4 | 2148 | 6.94 | 7.24 | 13.88 | 0.14% |
| r5 | 2139 | 6.94 | 7.26 | 14.01 | 0.28% |
| r6 | 2140 | 6.94 | 7.27 | 34.69 | 0.23% |

**均值 0.178%**。截图：

`G:\code\venera\_probe\warm_4203_six.png`

结果：第 08 话 P7/17，画面完整；无白页、透明页、错图、方向错误；
左下角增强进度已消失。

### 4.2 跨新章节冷加载：1.02%

从第 05 话 P1 起，六轮跨到第 08 话，包含首次下载和首次增强：

`0.18 / 0.37 / 0.81 / 1.70 / 1.52 / 1.55%`，均值 1.02%。

- 前 3 轮在已缓存的第 05/06 话：均值 0.45%。
- 后 3 轮进入新章节：均值 1.59%。

截图：`G:\code\venera\_probe\c2_4203_six.png`

不要把这两组数据混为一谈：0.178% 是渲染稳态，1.02% 包含章节冷加载。
历史 4.7.2 的 0.90% 用的是同一六轮协议，但没有单独标注每轮缓存状态；
因此只能确认“热缓存稳态已经低于 0.90%”，不能据此宣称冷章也已达标。

### 4.3 4.20.1 的失败数据（对照）

4.20.1 首次恢复 C2 时六轮：

`1.77 / 5.27 / 5.77 / 5.11 / 5.29 / 5.62%`

原因就是 descriptor pool 耗尽；不能再回到这个状态。

## 5. 构建、安装、复测

构建只允许 arm64：

```powershell
Set-Location "G:\code\venera\VeneraX"
& "D:\flutter_sdk\flutter\bin\flutter.bat" build apk --release --no-pub --target-platform android-arm64
```

安装：

```powershell
adb install -r "G:\code\venera\VeneraX\build\app\outputs\flutter-apk\app-release.apk"
adb shell am force-stop io.github.kyosee.venera
adb shell monkey -p io.github.kyosee.venera -c android.intent.category.LAUNCHER 1
```

历史协议单轮：

```powershell
& "C:\Users\saber\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe" `
  "G:\temp\smooth_rec.py" "tag" --rounds 12 --dist 1500 --ms 260 --gap 150 --delay 2.5
```

六轮顺序跑：

```powershell
1..6 | ForEach-Object {
  & "C:\Users\saber\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe" `
    "G:\temp\smooth_rec.py" "tag_r$_" --rounds 12 --dist 1500 --ms 260 --gap 150 --delay 2.5
}
```

注意：

- `smooth_rec.py` 不强制进章节，只把应用前台化；必须先在阅读器里。
- `enter_reader.py` 会从首页历史卡进入并点“继续”。
- 慢拖后的 fling 惯性会一次推进多页，六轮可能跨 2～3 个章节，这是正常现象。
- 每轮测完等待 1～2 分钟再切下一章，避免上一轮尾随推理混入下一轮。

## 6. 已知缺口与下一步

### 6.1 还没解决的问题

- **跨新章节冷加载仍 1.5% 左右**。这是当前唯一高于 0.9% 的区间，来自网络
  取图、首次原图解码、首次增强，不是 C2 copy。
- 长条漫、动画 GIF/WebP、翻译、自定义图片处理、复制/保存、跨章定位、
  缩放等场景没有逐项回归；普通页通过不能扩大为全场景通过。
- C2 白页只通过 token/present、FrameTiming 握手和当前截图验证；尚未做
  Surface 销毁、后台恢复、连续多 landing、快速跨页的逐项压力测试。

### 6.2 下一阶段建议

若用户要求“冷章也压到 0.9”，优先做：

1. 章节级图片预取：距本章末尾若干页时预取下一章前 2～3 页，
   不要等用户跨章才发请求。
2. 统计磁盘缓存命中率，把网络取图与渲染帧分开记录，不要把 IO 抖动归因给 C2。
3. 只有在确认冷页解码是瓶颈后，才调整原图 worker 预取窗口；此前扩大窗口
   的尝试曾让结果更差。

不建议：

- 增加 C2 槽数；当前 4 槽够用，增加会叠高显存。
- 把 `present` 改回 `PageTextureView.initState()`；旧路径 EGL 交换曾阻塞
  平台线程约 41.9ms。
- 用固定 80ms / 多次 `scheduleFrame` 强制揭示；会重新引入白页。
- 把 C2 的 `present` 放回落地帧或 UI 帧内。
- 删除 descriptor pool 的 free 标志。
- 恢复“划过的页继续算”的队列行为。

### 6.3 版本与提交纪律

- 版本号只增不减，patch 0～9 循环后进 minor：
  `4.20.3` 之后下个构建是 `4.20.4+599`。
- 改 `pubspec.yaml` 用 bundled Python 精确替换，不用 PowerShell 正则。
- 不主动 `git push`；用户明确要求才推。
- 每批改动先跑目标文件 `dart analyze`，再构建 arm64。
- 修改 native 后必须同时确认 Android arm64 与非 Android stub 签名一致。

## 7. 可直接引用的产物

- 热缓存六轮截图：`G:\code\venera\_probe\warm_4203_six.png`
- 冷跨章六轮截图：`G:\code\venera\_probe\c2_4203_six.png`
- 4.20.1 C2 首轮截图：`G:\code\venera\_probe\c2_4201_smoke.png`
- 4.20.1 落地后截图：`G:\code\venera\_probe\c2_4201_after.png`
- 渲染完整日志：`doc/reader-rendering-backlog.md` 第 24～25 节
- 构建日志：`G:\temp\build_4203.txt`
- 目标文件 analyze：`G:\temp\analyze_c2_4203.txt`（No issues found）
- 六轮原始记录：`G:\temp\rec_warm_4203_r1_raw.txt` 等
- 应用日志：`/sdcard/Android/data/io.github.kyosee.venera/files/logs.txt`

## 8. 接手第一步

```powershell
Set-Location "G:\code\venera\VeneraX"
git status --short
git log -1 --oneline
adb devices
adb shell dumpsys package io.github.kyosee.venera | Select-String "versionName|versionCode"
```

确认 HEAD 是 `0c84313f`、设备在线、版本 `4.20.3/5980`、工作区干净后，
再决定是继续压冷章预取，还是先做长条漫/动画/缩放回归。

最后一句话：**C2 已经恢复且热缓存 0.178%，不要重做已经验证过的纹理架构；
当前瓶颈在跨章冷加载，不在渲染链路。**
