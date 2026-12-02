# 方案 A：单层羽化遮罩（几何重构）

> 目标：把「按窗口切出来的多块毛玻璃」换成「每屏一整层毛玻璃 + 一张羽化遮罩」。
> 直接解决两件事：多块拼接出来的「方砖」边界与细缝、块数变化导致的整组重建闪烁。
>
> 本文所有数字都是在本机（macOS 27.2，M 系列，主屏 1800×1169 @2x、120Hz）实测的，
> 探针源码在 `build/`（被 git 忽略），复现方法见第 7 节。

---

## 1. 现在的做法与它的三个副作用

`Sources/OverlayManager.swift` 目前的渲染方式是「按窗口切块」：

```
OverlayLayout.regions(windows:focus:)          // 行 142
  → RegionMath.subtract(rect, holes)           // 行 101–133，把窗口矩形按洞竖切成条
  → ScreenOverlay.items: [CGWindowID: [OverlayItem]]
  → 每个 OverlayItem = NSVisualEffectView + 黑色暗化 NSView
```

一个被遮窗口如果被上层窗口戳出洞，就会被切成若干矩形块（实测 12 个窗口、焦点在最上层时，
一共产生 **77 块**）。块多本身不是问题，问题是：

1. **「方砖」拼出来的边界**：每一块都带 10pt 圆角（`RoundedMask.image`，行 4–18）。相邻两块在交界处是
   「两套圆角对着拼」，几何上必然留出细缝/缺口，块越多这种拼接痕迹越多；而真正的窗口边缘是圆的、
   连续的，块拼出来的边界是折线。这是「看起来被切割」的直接来源。
2. **重建闪烁**：块数一变，`ScreenOverlay.update(needed:settings:)`（行 194–224）在 `group.count == rects.count`
   不成立时会**整组移除再重建**（行 206–213）并重新淡入。实测重建 12 块 **1.837 ms**，加上 150ms 淡入，
   拖动窗口时形状每帧变 → 一直闪。
   （副作用：`makeGroup(_:settings:fadeIn:)` 行 226 的 `fadeIn` 参数实际没生效——行 233 两个分支都 `fade(to: 1)`。）
3. **块数是「上层窗口位置的函数」**：块数 = 每个被遮窗口被上层窗口切出的条数之和。真实场景下这个数字
   不稳定（探针里 12 个窗口就切出 77 块），上层任何窗口移动/缩放都会改变下面窗口的块数与形状，
   于是每帧都可能落进第 2 条的「重建」分支。

> 补充：现在的实现**不会**把同一块区域糊两遍——`OverlayLayout.regions` 把每个窗口上方的所有窗口都当成洞
> （`Sources/OverlayManager.swift:150` 那行 `holes.append(w.bounds)` 对每个窗口都执行），
> 所以各窗口的遮盖区域互不重叠。这一点没有被方案 A 改变，不需要修。

## 2. 方案设计

### 2.1 结构

每块屏只放**一个**全屏覆盖窗口 + **一个**全屏 `NSVisualEffectView`：

```
MaskedScreenOverlay（新文件，约 250 行）
├── window: NSWindow              沿用现有参数（borderless / .clear / 无阴影 / ignoresMouseEvents
│                                 / level = CGWindowLevelForKey(.floatingWindow) + 1
│                                 / collectionBehavior [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]）
└── effect: NSVisualEffectView    frame = 屏幕，blendingMode .behindWindow，state .active
    ├── maskImage / layer.mask    ← 每帧换的羽化遮罩
    └── dim: NSView               黑色，alpha = overlayDimAlpha，整层一块
```

不再有 `OverlayItem`、不再有 `RegionMath.subtract`。

### 2.2 遮罩怎么算

```
mask 全屏 = 1（生效）
清晰区域  = 焦点窗口 ∪ alwaysClear（设置窗口）∪ 反转白名单时的非列表 App …
mask[清晰区域] = 0（不生效），圆角 10pt
然后整张 mask 做 CIGaussianBlur(radius = 12…20pt) 羽化
```

- **羽化是本方案的核心卖点**：清晰窗口边缘是一条连续的柔边，而不是现在这种「若干圆角矩形对着拼」的折线，
  12–20pt 的过渡带，观感接近「聚焦」而不是「贴了几张纸」。
- 焦点窗口消失/切换时，只改 mask，**不动视图树** → 零重建、零淡入闪烁。
- 切换动画（`animationMS`）不再需要逐块 fade：整层 alpha 从 1 淡出/淡入即可，
  或者干脆不做动画（羽化边缘本身柔和，硬切换也不刺眼）——建议保留整层 80–120ms 淡入作为可选项。

### 2.3 遮罩从哪来（两种实现，原型里二选一）

| 方式 | 写法 | 实测 | 风险 |
|---|---|---|---|
| A1 `maskImage` | `effect.maskImage = NSImage(cgImage:size:)` | 赋值 CPU 侧 ≈0 ms（各种尺寸都是 0.000） | **语义没钉死**：实测 alpha 能控制强度，但坐标映射出现过异常（见 §6.1） |
| A2 `layer.mask` | `effect.layer?.mask = CALayer`，`contents = cgImage`，`contentsGravity = .resize` | 赋值 CPU 侧 ≈0 ms | 理论上语义确定（alpha 遮罩、contentsGravity 缩放），但要验证 `behind-window` 材质是否也被遮 |

建议：**原型第一天就同时试 A1 / A2**，用固定靶场景截图对比（见 §7），哪个语义确定就用哪个。

### 2.4 生成成本（实测）

`CGContext`（灰度、1/4 分辨率）+ `CIGaussianBlur` 羽化，1800×1169 屏幕：

| 分辨率 | 无羽化 | 羽化 16pt |
|---|---|---|
| 1/4（450×292） | **0.032 ms** | **1.58–1.94 ms**（两轮探针测法略有差异） |
| 1/2（900×584） | 0.077 ms | 2.967 ms |
| 全尺寸（1800×1169） | 0.269 ms | 7.399 ms |

结论：**1/4 或 1/2 分辨率 + 羽化，每帧重画是可行的**；全尺寸每帧重画在 120Hz 下太贵（7.4ms，
占 8.33ms 帧预算的 89%）。

⚠️ 不要用 `NSImage.lockFocus()` 画整屏遮罩：实测 **18.53 ms/次**（它在 2x 屏上按 3600×2338 像素光栅化），
比 `CGContext` 慢一个数量级。

### 2.5 每帧预算

| 步骤 | 实测 | 占比（120Hz 帧预算 8.33ms） |
|---|---|---|
| 鼠标位置 `NSEvent.mouseLocation` | 0.0003 ms | 0% |
| 窗口列表 `CGWindowListCopyWindowInfo` | 0.259 ms | 3% |
| 计算清晰区域（不再是 77 块） | < 0.042 ms | <1% |
| 生成羽化遮罩 @1/4 | 1.9 ms（1.58–1.94） | 23% |
| 交给视图（maskImage / layer.contents） | ≈0 ms CPU | — |
| **合计（进程内 CPU）** | **≈2.3 ms** | **≈28%** |

渲染侧（WindowServer 合成全屏 mask 位图）的开销**进程内测不到**，必须靠实测帧率和功耗判断（§7）。

### 2.6 优化空间（如果 1/4 分辨率不够快）

- 焦点/窗口几何没变时**不重画 mask**（缓存上一张）：静止时成本降到 0。
- 拖动窗口时用 1/8 分辨率 + 更大的羽化半径（反正边缘是软的）。
- 遮罩只在「清晰区域的并集矩形」范围内重画，其余部分复用。
- 羽化用 `CIGaussianBlur` 之外的做法：画 mask 时直接画径向/线性渐变，省掉一次卷积（未实测）。

## 3. 要改哪些文件

| 文件 | 改动 |
|---|---|
| `Sources/MaskedScreenOverlay.swift`（新增） | 全屏窗口 + 全屏 effect view + `update(clearRects:settings:)` + `applyMask(_:)` + `hide()` |
| `Sources/MaskBuilder.swift`（新增，可合并） | `makeMaskImage(size:clearRects:feather:scale:) -> CGImage`、`makeMaskLayer(...)` |
| `Sources/OverlayManager.swift` | 增加 `renderer` 分支：`blocks`（现有） / `mask`（新）。`OverlayLayout.regions` 保留给 blocks 用 |
| `Sources/SettingsStore.swift` | 新键 `pw.renderer`（枚举 `blocks` / `mask`），默认 `blocks` |
| `Sources/SettingsWindowController.swift` | 设置窗口「渲染方式」下拉（伪装成「实验」分组，默认不显示或折叠） |
| `Sources/AppController.swift` | tick 里根据 renderer 走不同更新路径；新增 `rendererRebuildCount` 计数器给自检用 |
| `Sources/SelfTest.swift` | MaskBuilder 的纯函数测试：清晰区域并集、圆角、羽化后 alpha 单调、空区域 = 全遮 |
| `spike/smoke.py` | 新增 `phase_mask_renderer`：`--set renderer=mask` 下焦点清晰/其余模糊/无接缝 |

## 4. 分步实施

1. **探针（0.5 天）**：定 A1/A2 的语义。用 `--mouse` 不变、靶窗口固定的场景截图对比。
   判定标准：遮罩里 alpha=0 的矩形边缘出现在**预期坐标 ±2pt**，且 alpha=0.5 的区域模糊强度介于两者之间。
2. **MaskBuilder（0.5 天）**：纯函数 + 自检，不碰渲染。
3. **MaskedScreenOverlay（0.5 天）**：接入 `--set renderer=mask`，能开能关。
4. **打磨（0.5–1 天）**：羽化半径、圆角、暗化叠加、低性能模式、暂停/全屏/台前调度分支、
   拖动时的 mask 缓存策略。
5. **验证 + 文档（0.5 天）**：smoke 新阶段、README/AGENTS 更新、对比截图。

合计 **1.5–2 天**（不含后续方案 B）。

## 5. 风险与对策

| 风险 | 严重度 | 对策 |
|---|---|---|
| mask 语义/坐标映射与预期不符（已见异常） | 高 | 第 1 步就验；A2 `layer.mask` 兜底 |
| 渲染侧（WindowServer）成本高，帧率掉 | 中高 | 静止缓存 + 降分辨率 + 只在变化区重画；实测帧间隔 |
| 全屏 `behind-window` 材质耗电上升 | 中 | 静止降频（现有 4Hz 逻辑沿用）；低性能模式直接用纯暗色遮罩 |
| 羽化区看起来「糊了一半」不自然 | 中 | 羽化半径 8–24pt 可调，写进设置；默认 14pt |
| 单层无法对不同窗口用不同材质 | 低 | 现在全局只有一个材质，无退化 |
| 与方案 B 的时序改造冲突 | 低 | 两者正交：B 换时钟/外推，A 换几何 |

## 6. 已知未验证点

1. **`maskImage` 的坐标映射**：用 `band 0 40`（alpha=1 的 40pt 竖条）得到「模糊正好出现在 x 0–40pt」，
   符合 1:1；但用整宽 0→1 渐变时，过渡却出现在 x 200–400pt（右半程），且 `band 200 240` 的测试
   没有复现出预期空洞（该次探针的窗口是否正常显示也未确认）。**这两次结果互相矛盾，说明要么是探针场景被别的东西干扰，要么 maskImage
   有自己的缩放规则。必须在原型阶段用干净场景重做。**
2. 渲染侧每帧换 mask 的真实耗时未知（进程内测不到），要实测帧间隔与 GPU 占用。
3. `behind-window` + 全屏 mask 在 5K 屏上的表现未知（本机只有 1800×1169）。
4. 多显示器时每屏一张 mask，内存/带宽翻倍，需实测。

## 7. 怎么验证（探针与指标）

探针（都在 `build/`，被 git 忽略，可随时重建）：

```bash
# 靶窗口：黑白条纹，清晰时截图方差 ≈16256，被毛玻璃盖住 ≈0–100
swiftc -O build/probe3.swift ... -o build/probe3 2>/dev/null || true

# 1) 遮罩生成成本
swiftc -O build/maskcost/main.swift ... -o build/maskcost/run && ./build/maskcost/run

# 2) mask 语义（alpha 竖条 / 渐变）
swiftc -O build/maskalpha/main.swift ... -o build/maskalpha/run
./build/probe3 baseline --stay &
./build/maskalpha/run 6 band 200 240 &
screencapture -x -R "300,577,400,292" /tmp/mask.png     # 用 Pillow 按列算方差
```

实现后的验收指标：

| 指标 | 目标 | 怎么测 |
|---|---|---|
| 块边界像素差 | 无硬边（羽化带 ≥8pt） | 截图沿边界采样，方差单调过渡 |
| 拖动时重建次数 | **0** | `--trace` 输出 `rebuild=0`（新增计数器） |
| 帧间隔 P95 | ≤ 9 ms（120Hz） | `--perf` 采样 600 帧 |
| 拖动时覆盖层滞后 | ≤ 2pt | 拖动中截图，量覆盖层左边缘与窗口左边缘差 |
| 静止时 CPU | ≤ 1%（现有 4Hz 逻辑） | 活动监视器 |

## 8. 结论

- **能做，成本可控**：进程内每帧 ≈2.3ms（28% 预算），主要成本是遮罩生成，且静止时可缓存到 0。
- **最大的不确定项是 mask 的语义与渲染侧开销**，所以第 1 步必须先做半天探针，再决定 A1 还是 A2。
- 这个方案**不解决**「跟手/滞后」（那属于方案 B），但会顺带消掉「重建闪烁」这一半的卡顿感。