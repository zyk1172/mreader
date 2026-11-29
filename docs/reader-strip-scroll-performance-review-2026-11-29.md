# 条漫阅读卡顿：代码层性能审核报告

日期：2026-11-29
范围：`mreader/ReaderView.swift`、`mreader/ReaderStripTiles.swift`、`mreader/ReaderMemoryBudget.swift`、`mreader/ReaderPrefetchPolicy.swift`、`mreader/SharedPageTaskPool.swift`
基线：`main` @ `52262a4`

---

## PR #112 复核记录

下文保留 DeepSeek Pro 针对 `52262a4` 的原始判断。复核后采用了以下处理。

| 原建议 | 代码核对与处理 |
| --- | --- |
| 1、2 · 取消放大层级、改画整图 | 条漫仍挂有双指缩放手势，最高 5×。常规宽度下使用基础层级，仅捏合放大时启用额外层级，恢复原大后关闭。保留原有子图绘制。上调 LOD 会让图层支持相应放大倍率，首帧实际请求哪些 tile 需要运行时观测。子图保留对原图的引用，不能据此推导每次都会复制像素。[Apple · CATiledLayer](https://developer.apple.com/documentation/quartzcore/catiledlayer/levelsofdetailbias) · [Apple · CGImage 裁剪](https://developer.apple.com/documentation/coregraphics/cgimage/cropping%28to%3A%29) |
| 3 · 增加预载并发 | 空闲时最多启动两项预载。有前台请求时最多准入一项邻页预载，已进入 ImageIO 的任务自然完成。候选排队后若已有足够清晰的缓存或在途任务，则复用它。一次预载窗口内每页只解析一次源文件标识，减少主线程反复查询压缩包或 PDF 文件属性。 |
| 4 · 扩大保留窗口 | 保留当前页前后各三页的视图持图范围。放开到五页也会让更多视图具备主动加载图片的资格。超出范围后仍可命中按字节预算管理的图片缓存。 |
| 5 · 降低未知页面的解码上限 | 现有实现已优先采用本页尺寸、其次采用邻页比例，均缺失时保留 8192 上限。修正了缩略图解码后把小图尺寸写回页面几何的问题，预载估算和占位高度使用应用旋转方向后的原始像素尺寸。 |
| 6 · 优化可见页判断 | 页框来自本次布局，字典随布局替换。现在始终保留最新页框，由已有定时回调合并计算，停止滚动时也能取到最后一次布局。回滑进入超长首页的中下段时，结合实际页框和滚动距离识别首页，进度与预载可以及时跟上。筛选可见页使用惰性遍历，滚动期间复用空闲计时器。 |

**绘制对照。** 在 macOS 的 Core Graphics 位图上下文中，把解码图绘到 512 × 512 像素的区域。预热后交替测两种画法，每轮 96 块，取五轮中位数。1024 × 8192、328 × 8192 两组放大绘制以及双倍显示宽度的一组，耗时差异均低于 1%。1536 × 6144 缩到 1170 像素宽时，裁子图为 3.88 毫秒／块，绘整图并裁切为 5.23 毫秒／块。该实验只覆盖 Mac 上的绘制调用，iPhone 上的合成、掉帧和常驻内存需要单独测量。

---

## 结论速览

| # | 现象 | 主根因 | 证据 | 优先级 |
|---|------|--------|------|--------|
| 1 | 条漫首屏与滚动时主线程掉帧 | `ReaderStripTileLayer` 设 `levelsOfDetailBias = 2`，为"永不缩放"的条漫维护多级放大图，首帧即绘制最高 LOD | `ReaderStripTiles.swift:38-41` | **P0** |
| 2 | 每个 tile 都额外分配一块中间位图 | `draw(in:)` 里对每个 tile 调 `CGImage.cropping(to:)`，滚动时高频分配/释放位图 | `ReaderStripTiles.swift:62-68` | **P0** |
| 3 | 滚动时持续出现加载圈 | 连续滚动预载并发被硬限为 1，且存在前台消费时直接暂停预载，预载追不上滚动 | `ReaderView.swift:3011`、`ReaderView.swift:1150-1157` | **P0** |
| 4 | 回看上一页时白屏/重复解码 | `retainsDecodedImage` 阈值 `<= 3`，已渲染页滚动出 3 页外即被置空 | `ReaderView.swift:3870`、`ReaderView.swift:6265-6277` | P1 |
| 5 | 内存峰值高、NSCache 频繁逐出 | 条漫无几何时预载直接上 8192px，单页位图可达百 MB 级，多条同时持有 | `ReaderView.swift:3008-3009` | P1 |
| 6 | 滚动回调遍历全量页框 | 每次 `contentOffset` KVO 后 `visiblePageIndex` 遍历整个 frames 字典 | `ReaderView.swift:3551-3573` | P2 |

---

## 条漫渲染链路概览

条漫（长条图 / webtoon）进入阅读器后，由 `InitialReadingPresetDetector` 判定为 `continuousScroll + fitWidth`（`ReaderView.swift:440-444`），走以下链路：

```
ReaderView (body)
  └─ ContinuousScrollReader          ReaderView.swift:3805
       └─ ScrollView + LazyVStack    ReaderView.swift:3839-3840
            └─ LocalImageView         ReaderView.swift:5741
                 └─ fittedImage(.fitWidth)
                      └─ ReaderStripTiles (CATiledLayer)   ReaderView.swift:6324-6326
```

- 解码：`decodeReaderImage`（`ReaderView.swift:1284`）用 `CGImageSourceCreateThumbnailAtIndex` 一次性解出整张位图。
- 分片渲染：`ReaderStripTileLayer`（`ReaderStripTiles.swift:33`）继承 `CATiledLayer`，声称"避免一张巨大纹理"，但**解码出的 `UIImage` 本身仍是整张位图**，tile 只在合成（compositing）层分片。
- 页框跟踪：`ScrollViewAccessor` 用 KVO 观察 `contentOffset`（`ReaderView.swift:3637`），`PageFramePreferenceKey` 上报每页 frame，`ReaderVisiblePageDetector` 据此判定当前页。

下面逐条展开六个问题。

---

## 问题 1（P0）：`levelsOfDetailBias = 2` 让条漫维护无用多级 LOD

### 已验证的事实

`ReaderStripTiles.swift:36-41`：

```swift
override init() {
    super.init()
    tileSize = CGSize(width: 512, height: 512)
    levelsOfDetail = 1
    levelsOfDetailBias = 2
}
```

`CATiledLayer` 的语义：

- `levelsOfDetail` 是**缩小方向的额外层级数**（LOD 从 1 递减），用于在图层被缩小显示时取更小尺寸的缓存 tile 以省内存。
- `levelsOfDetailBias` 是**放大方向的额外层级数**（LOD 从 1 递增），用于在图层被放大（scale > 1）时预取更高清的 tile。

`levelsOfDetailBias = 2` 意味着系统会为这条条漫**额外维护 2 级放大图**（等效 LOD 从 1 升到 4）。带来的后果：

1. 首帧渲染时，因为 bias 让图层"预放大两档"，会**立即请求最高 LOD 的 tile**，主线程在首屏就做一次完整高清重采样，而不是渐进式先糊后清。
2. 内存里要为同一张条漫同时保留多级 tile 位图，内存峰值翻倍。
3. 滚动时每进入一个 tile，都要为多级 LOD 重绘。

而条漫在 `fitWidth` 模式下**永远铺满屏宽、从不缩放**（`LocalImageView` 的缩放手势在连续滚动模式下被 `ReaderGestureGate.allowsSingleFingerPan` 关闭，`ReaderView.swift:236-238`）。因此放大方向的 LOD 完全用不上。

### 建议

```swift
tileSize = CGSize(width: 512, height: 512)
levelsOfDetail = 1
levelsOfDetailBias = 0   // 条漫 fitWidth 从不缩放，去掉放大方向的多级 LOD
```

这一行改动是本次修复中**单点收益最大**的一项。

---

## 问题 2（P0）：`draw(in:)` 对每个 tile 分配中间裁剪位图

### 已验证的事实

`ReaderStripTiles.swift:54-70`：

```swift
override func draw(in context: CGContext) {
    guard let state = snapshotLock.withLock({ snapshot }), ... else { return }
    let region = context.boundingBoxOfClipPath.intersection(...)
    ...
    let pixels = CGRect(...).integral.intersection(...)
    guard let tile = state.image.cropping(to: pixels) else { return }
    let target = CGRect(...)
    context.saveGState()
    context.translateBy(x: target.minX, y: target.maxY)
    context.scaleBy(x: 1, y: -1)
    context.interpolationQuality = .medium
    context.draw(tile, in: CGRect(origin: .zero, size: target.size))
    context.restoreGState()
}
```

`CGImage.cropping(to:)` 会**分配一块全新的位图**。条漫被切成 512×512 的 tile，一条 8192px 高的条漫约产生 16 个纵向 tile，滚动过程中每次 `draw(in:)` 被回调都至少 `cropping` 一次 —— 这是**高频的位图分配/释放**，在滚动热路径上直接造成内存抖动与掉帧。

此外，裁剪出的 `tile` 只是中间产物，最终仍要 `context.draw` 把它缩放到 target。CoreGraphics 本身支持"从大图取子区域直接绘制"，无需手动裁剪。

### 建议

用 `context.draw(_:in:)` 配合 `context.clip`，让 CoreGraphics 自己在绘制时裁到 clip 区域，省掉中间位图：

```swift
override func draw(in context: CGContext) {
    guard let state = snapshotLock.withLock({ snapshot }), ... else { return }
    let region = context.boundingBoxOfClipPath.intersection(
        CGRect(origin: .zero, size: state.size))
    guard !region.isNull, region.width > 0, region.height > 0 else { return }
    let sx = CGFloat(state.image.width) / state.size.width
    let sy = CGFloat(state.image.height) / state.size.height
    // 整图按 clip 区域直接绘制，避免为每个 tile 额外 cropping 一块位图。
    let fullRect = CGRect(x: 0, y: 0, width: state.size.width, height: state.size.height)
    context.saveGState()
    context.clip(to: region)
    context.translateBy(x: 0, y: state.size.height)
    context.scaleBy(x: 1, y: -1)
    context.interpolationQuality = .medium
    context.draw(state.image, in: fullRect)
    context.restoreGState()
}
```

---

## 问题 3（P0）：连续滚动预载并发被压到 1，且前台消费时直接停预载

### 已验证的事实

`ReaderView.swift:3003-3014`，条漫预载参数：

```swift
ReaderImageCache.shared.preload(
    urls,
    maxPixelSize: isContinuous ? ReaderImageCache.fitWidthMaxPixelSize : ...,
    maximumConcurrent: isContinuous ? 1 : 2,
    ...
)
```

`ReaderView.swift:1150-1157`，`drainPreloadQueue` 里的"前台消费暂停"：

```swift
while activePreloadCount < maximumConcurrentPreloads, !preloadQueue.isEmpty {
    if hasAnyForegroundConsumers, activePreloadCount >= 1 {
        return   // 只要有前台页在解码，就不再启动任何预载
    }
    ...
}
```

同时，解码全局限流只有 2 个许可（`ReaderView.swift:804-805`）：

```swift
private let readerForegroundImageLoadLimiter = ReaderAsyncPermitPool(maximumConcurrentPermits: 3)
private let readerImageDecodeLimiter = ReaderAsyncPermitPool(maximumConcurrentPermits: 2)
```

对条漫（连续滚动）这个场景：

- 用户快速下滑时，一屏要连续经过多页长图；`maximumConcurrent = 1` 意味着同一时刻只有 1 页在预载解码。
- 而一旦当前页正在解码（`hasAnyForegroundConsumers == true`），`drainPreloadQueue` 会**完全停止**启动新的预载（`activePreloadCount >= 1` 即 return）。
- 结果：预载永远追不上滚动速度，前端页解完码才轮到下一页 → 用户持续看到加载圈，这是"看条漫卡顿"最直接的可感知来源。

对分页阅读（paged）来说"前台消费时停预载"是合理的——避免预载抢占当前页的解码许可。但条漫是**流式阅读**，用户几乎总在滚动，这条保护反而成了瓶颈。

### 建议

1. 把连续滚动的预载并发放宽：

```swift
maximumConcurrent: isContinuous ? 2 : 2,
```

2. 给条漫预载一个"前台消费豁免"，让它在流式阅读时保持预载不中断。在 `ReaderImageCache` 中为连续滚动引入一个 `allowPreloadDuringForegroundLoad` 标志，`drainPreloadQueue` 据此决定是否套用"前台消费暂停"逻辑。保守起见可保留一个上限（例如前台解码进行中最多再并行 1 个预载），在"流畅"与"不抢占当前页"之间取平衡。

---

## 问题 4（P1）：`retainsDecodedImage` 阈值 `<= 3` 导致回看重复解码

### 已验证的事实

`ReaderView.swift:3870`：

```swift
retainsDecodedImage: abs(page.index - currentPageIndex) <= 3,
```

`ReaderView.swift:6265-6277`，`performImageLoadTask` 开头：

```swift
guard retainsDecodedImage else {
    cancelLiveTranslationForPage()
    ...
    uiImage = nil
    loadedPageURL = nil
    isLoadingImage = false
    return
}
```

`currentPageIndex` 由 `updateCurrentPageFromVisibleFrames` 在滚动时高频更新（`ReaderView.swift:4088`）。当页面滚出当前页 3 页之外，**已经解码并渲染好的页会被立即置空**；滚回去时 `LocalImageView` 要重新走一遍 `loadImage`（即便 `ReaderImageCache` 命中内存缓存，也要重新做 `uiImage` 赋值、OCR/翻译状态重建、`fittedImage` 重算）。

`LazyVStack` 本身只在滚动到可视区才实例化视图，二者叠加：往下滚快、往上回看时，上一页会先白屏/加载圈再恢复。这个阈值对分页阅读无感，但对连续滚动是明显的回看抖动源。

### 建议

把阈值放宽（例如 `<= 5`），或改为"按可视距离"而非"按 index 差值"判定。更稳妥的方案是让 `retainsDecodedImage` 与 `LazyVStack` 的懒加载窗口对齐，保持可见区 ±5 页内都保留解码图。

---

## 问题 5（P1）：条漫无几何时预载直接上 8192px，单页位图可达百 MB

### 已验证的事实

`ReaderView.swift:3008-3009`：

```swift
maxPixelSize: isContinuous
    ? ReaderImageCache.fitWidthMaxPixelSize        // = 8192
    : ReaderImageCache.fitScreenMaxPixelSize,       // = 4096
```

`ReaderFitWidthDecodePolicy.tiers = [4096, 6144, 8192]`，`maximumPixelSize = 8192`（`ReaderView.swift:244-245`）。

`decodeReaderImage` 用 `CGImageSourceCreateThumbnailAtIndex` 一次性解出整张位图（`ReaderView.swift:1313`），`cacheCost` 按 `bytesPerRow × height` 计（`ReaderView.swift:1266-1271`）。8192px 高的一条长图，RGBA 位图可达 **8192 × 8192 × 4 ≈ 256MB 量级**（视实际宽高比）。

虽然 `ReaderMemoryBudget` 给 8GB 机型配了 896MB 解码缓存（`ReaderMemoryBudget.swift:25`），但条漫连续滚动时是**同时持有可见页 + 预载页多条**，叠加问题 3 的低并发，容易触顶触发 NSCache 逐出 → 正在显示的页被逐出 → 重新解码 → 卡顿。

`ReaderFitWidthDecodePolicy.maxPixelSize`（`ReaderView.swift:248-277`）本身已有"按屏幕宽度 × scale 精算"的逻辑，但预载路径在**无几何信息时直接跳到 8192 兜底**，绕开了精算。

### 建议

- 预载路径尽量先取 `neighbouringAspectRatio`（已有 `inferredAspectRatios` 机制，`ReaderView.swift:2989-3002`），仅在确实无法推断时才回退 8192。
- 对条漫，解码上限可以按"最长边"更精确地绑定到 `viewportWidth × displayScale` 的实际需求，避免无谓产出 8192 高位的巨型位图。

---

## 问题 6（P2）：滚动回调每次遍历全量页框

### 已验证的事实

`ReaderVisiblePageDetector.visiblePageIndex`（`ReaderView.swift:3552-3573`）每次都对 `frames` 字典做 `compactMap` 全量遍历：

```swift
let candidates = frames.compactMap { index, frame -> ... in
    let intersection = frame.intersection(viewport)
    ...
}
```

`frames` 由 `PageFramePreferenceKey` 累积（`ReaderView.swift:3576-3582`），随滚动不断增长；`onScroll` 的 KVO（`ReaderView.swift:3637`）每次 `contentOffset` 变化都触发（虽后续有 0.04s debounce，`ReaderView.swift:3910`）。页面越多，单次判定越慢。这条相对次要，但与问题 1/2/3 叠加会放大抖动。

### 建议

- 在 `frames` 里只保留"与 viewport 相交"的候选子集，或维护一个按 `minY` 排序的有序结构做二分定位，避免全量 `compactMap`。
- 或者：把 `visiblePageIndex` 的调用频率进一步压低（增大 debounce），用"最后一帧已知页 ± 若干页"缩小遍历范围。

---

## 修复计划与风险

| 优先级 | 改动 | 文件 | 风险 |
|--------|------|------|------|
| P0 | `levelsOfDetailBias` 2 → 0 | `ReaderStripTiles.swift` | 极低（仅去掉无用 LOD） |
| P0 | `draw(in:)` 去掉 `cropping` 中间位图 | `ReaderStripTiles.swift` | 低（需回归验证 tile 画面正确性） |
| P0 | 连续滚动预载并发 1 → 2 + 前台消费豁免 | `ReaderView.swift` | 中（需验证不抢占当前页解码、内存峰值可控） |
| P1 | `retainsDecodedImage` 阈值放宽 | `ReaderView.swift` | 低（内存略增） |
| P1 | 条漫预载尺寸精算替代 8192 兜底 | `ReaderView.swift` | 中（依赖几何推断准确性） |
| P2 | 可见页判定遍历优化 | `ReaderView.swift` | 中（逻辑改动较大，建议单独 PR） |

**验证手段**：修复后建议用 Instruments 的 Core Animation（掉帧检测）+ Allocations（内存峰值/位图分配）在真机条漫场景下对比修复前后；`mreaderTests` 中 `ReaderVisiblePageDetector` 已有单测，可补充 `ReaderStripTileLayer` 的裁剪/绘制正确性测试。

---

## 附：本轮其他代码质量观察（非性能）

- `ReaderView.swift` 8553 行单文件过大，`LocalImageView` 含 100+ 个 `@State`，body 依赖链极长；已有提交 `1f2cc48`（"Decompose LocalImageView to unblock Swift type checking"）证明 SwiftUI 类型检查开销真实存在，建议后续继续拆分。
- `ReaderStripTileLayer` 用 `nonisolated + @unchecked Sendable + NSLock` 手动加锁（`ReaderStripTiles.swift:33-35`），注释正确但属易错点；`CATiledLayer` 的 `draw(in:)` 本就在后台线程回调且图层本身线程安全，锁可能过度防御，可评估是否可简化。
- `decodeReaderImage` 使用 `kCGImageSourceShouldCacheImmediately: true`（`ReaderView.swift:1309`）强制立即解码，对后台 `.utility` 优先级的预载任务也会抢占内存，建议预载路径关闭立即缓存。
