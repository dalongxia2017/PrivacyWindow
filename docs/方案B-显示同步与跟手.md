# 方案 B：显示同步与跟手（时序重构）

> 目标：把「感觉慢半拍、拖影、拖动时毛玻璃追不上窗口」消掉。
> 手段只有三个：**换成显示同步的时钟**、**给清晰区域做一帧外推**、**彻底不重建**。
> 明确**不做**第六轮被回滚的那件事（系统动画期间隐藏覆盖层）——那一轮失败的教训见 §4。
>
> 数据同样是本机实测（macOS 27.2，120Hz 主屏 1800×1169 @2x）。

---

## 1. 现状：时间花在哪

`Sources/AppController.swift`：

```swift
var pollInterval: TimeInterval { settings.enabled ? 1.0 / 60 : 0.25 }   // 行 53
let timer = Timer(timeInterval: pollInterval, repeats: true) { ... }     // 行 57，RunLoop.main .common
```

每帧的活都在 `tick(now:)`（行 228–269）里同步做完：

```
鼠标位置 → 窗口列表(CGWindowListCopyWindowInfo) → HitTest → 焦点防抖
        → PausePolicy → OverlayManager.update(windows:focus:pausedScreens:)
```

实测每帧的**计算**成本很低：

| 步骤 | 实测 |
|---|---|
| `NSEvent.mouseLocation` | 0.0003 ms |
| `CGWindowListCopyWindowInfo`（全屏窗口列表） | 0.259 ms |
| `OverlayLayout.regions`（12 窗口 → 77 块） | 0.042 ms |
| 复用已有块、只改 frame（12 块） | ≈0 ms（测不出） |
| **合计** | **≈0.30 ms / 帧（帧预算的 3.6%）** |

所以「卡」不是算出来的。真正的原因有三个：

### 1.1 时钟不跟屏幕

`Timer(1/60)` 对齐的是「1/60 秒」，屏幕是 **120Hz**（8.33ms）。实测：

| 时钟 | 平均 | P50 | P95 | 最大 |
|---|---|---|---|---|
| `Timer` 1/60（现状） | 16.67 ms | 16.67 | 17.56 | 19.85 |
| `CADisplayLink`（NSScreen.displayLink） | **8.33 ms** | 8.31 | 8.71 | 9.34 |

Timer 本身很稳（抖动 < 1ms），问题在于**它每 16.7ms 才产生一次新位置**，而屏幕每 8.33ms 刷新一次：
平均每个位置晚 8.3ms 才上屏，最坏 16.7ms。在 120Hz 屏上这等于「一半的刷新周期里覆盖层没更新」。

### 1.2 覆盖层永远落后一帧

tick 拿到的是**上一瞬间**的窗口位置，合成又晚一到两帧。以 400 pt/s 的拖动速度算：

```
每帧位移 = 400 / 60 ≈ 6.7 pt   （60Hz 时钟）
系统合成延迟 ≈ 1–2 帧 ≈ 8–17 ms
→ 覆盖层边缘与真实窗口边缘的位移差 ≈ 7–15 pt
```

用户看到的「拖动时毛玻璃追不上」，量级就是这个 7–15pt。

### 1.3 重建把闪烁放大

块数一变就整组移除重建（`Sources/OverlayManager.swift:206-213`），12 块重建实测 **1.837 ms**，
并且带 150ms 淡入。拖动时块数每帧都可能变 → 每一帧都在重新淡入。

## 2. 方案设计

三件事，互相独立，都可以单独开关、单独 A/B：

### 2.1 显示同步时钟（`FrameClock`）

```
NSScreen.screens.first?.displayLink(target:selector:)   // macOS 14+
  → add(to: .main, forMode: .common)
  → 回调里做 tick（只做计算与属性赋值，不做重活）
```

- 实测 120Hz 屏上回调间隔 8.31ms（P50）/ 8.71ms（P95），比 Timer 快一倍。
- 60Hz 屏上自然退化为 16.7ms，无需分支。
- 关闭状态（`settings.enabled == false`）仍用 4Hz Timer，别让 displayLink 白转。
- 保留 `--set clock=timer` 回退开关。

**为什么这次不会重蹈第六轮**：第六轮把「displayLink + 外推 + 系统动画期间隐藏」打成一个包，
回滚时全丢了。这次先只上时钟（改动 < 40 行），单独验证，再上外推。

### 2.2 一帧外推（`LeadPredictor`）

只对**清晰区域**（焦点窗口矩形、alwaysClear 矩形）做外推，因为那里是「看得见边界」的地方：

```
上一帧矩形 R₀，本帧矩形 R₁，速度 v = R₁ − R₀
渲染用 R' = R₁ + v × k        k = 0.5–1.0（可调，默认 0.6）
```

约束（避免「弹性」观感）：

- 只在**位移连续且同向**时外推：连续 2 帧同向才启用，速度方向一变立即归零。
- 速度上限 1200 pt/s，外推量上限 40 pt。
- 静止一帧后停止外推（速度 < 1pt/帧）。
- 鼠标悬停导致的焦点切换**不**外推（那是跳变，不是移动）。
- 外推只影响「挖洞的位置」，不影响窗口列表与 z 序。

效果：400pt/s 时把 7–15pt 的滞后压到 **≤ 2pt**（k=0.6 时理论值 ≈ 2.7pt，含合成延迟）。

### 2.3 零重建（`ItemPool`）

把「块数变了就整组重建」改成「池子里拿/还」：

```
每个屏幕维护 items 池（NSVisualEffectView + dim 的固定集合）
update(needed:)：
  - 需要的块数 ≤ 池大小 → 复用，多余的直接 alpha=0 且 isHidden=true（瞬时，不淡入）
  - 需要的块数 > 池大小 → 一次性扩容到 max(need, 池大小 × 1.5)，新块初始 alpha=0 后瞬时置 1
  - 拖动/缩放期间一律 setDisableActions(true)，不做任何动画
```

配套：

- `CATransaction.begin(); CATransaction.setDisableActions(true)` 包住 frame/alpha 赋值。
- 顺手修掉 `makeGroup` 的 `fadeIn` 参数失效（`Sources/OverlayManager.swift:226`、行 233 两个分支都淡入）。
- 只有「焦点切换」这种真正的状态变化才走 150ms 淡入；几何变化（拖动、缩放）永不淡入。

### 2.4 明确不做

- ❌ 系统动画（切 Space、Mission Control、最小化）期间隐藏覆盖层 —— 第六轮做过，被回滚。
- ❌ 用鼠标位移猜「用户是不是在拖窗口」来决定隐藏。
- ❌ 降低刷新率/跳帧。

## 3. 每帧预算

| 步骤 | 实测/估算 |
|---|---|
| 时钟回调 | 8.33 ms 一次（120Hz） |
| 计算（窗口列表 + 命中 + 区域） | 0.30 ms |
| 外推 | < 0.01 ms |
| 池化更新（复用，不重建） | ≈0 ms |
| **合计** | **≈0.31 ms / 帧（3.7%）** |

留出来的预算足够以后叠加方案 A 的遮罩生成（1.9ms）。

## 4. 第六轮失败的教训（必须写清楚，否则会重犯）

第六轮（提交 `04c90ea`）做的是：

1. `MotionDetector`：判定「系统动画进行中」，期间 `overlays.hideAll()`，动画结束再恢复；
2. `CADisplayLink` 换掉 Timer；
3. 块数变化时在原组上增减，不重建。

用户反馈「还是没修好，这个卡顿问题还不如不修」。可能的原因（按可能性排序）：

- **隐藏覆盖层本身是最大的观感劣化**：切 Space 时覆盖层先整屏消失再出现，比「慢半拍」刺眼得多；
- `MotionDetector` 的判定条件（鼠标抖动 + 鼠标按键）在正常拖动时也会命中，导致误隐藏；
- 三项改动打包提交，出问题时无法定位是哪一项。

本方案的应对：

- 不隐藏、不暂停、不降频——覆盖层在切 Space 时依旧保持 `.canJoinAllSpaces` 的现有行为；
- 三项改动拆成三个开关（`pw.timing.clock` / `pw.timing.predict` / `pw.timing.pool`），可单独验证；
- 每次只提交一项，测完一项再下一项。

## 5. 要改哪些文件

| 文件 | 改动 |
|---|---|
| `Sources/FrameClock.swift`（新增，约 80 行） | displayLink / Timer 两种时钟，统一 `onTick` 回调；`isRunning`、`restart()` |
| `Sources/LeadPredictor.swift`（新增，约 60 行） | 纯函数 + 状态机：`predict(rects:now:) -> [CGWindowID: CGRect]`，含速度/上限/衰减 |
| `Sources/OverlayManager.swift` | `ItemPool`：`update(needed:settings:motion:)` 改为池化；`fadeIn` 只在 focus 变化时为 true |
| `Sources/AppController.swift` | `scheduleTimer()` → `FrameClock`；tick 里接 `LeadPredictor`；`--set clock/predict/pool` |
| `Sources/SettingsStore.swift` | 三个布尔键（默认全开或全关见下） |
| `Sources/SelfTest.swift` | `LeadPredictor` 单测：同向 2 帧启用、反向归零、上限 40pt、静止停止；`ItemPool` 扩容/复用不重建 |
| `spike/smoke.py` | `phase_drag_lag`：拖动靶窗口时用 `--trace` 记录「清晰矩形」与真实窗口 bounds 的差，断言 P95 ≤ 2pt |

默认值建议：`clock` 开、`predict` 开（k=0.6）、`pool` 开；任何一项出问题可以单独关。

## 6. 分步实施

1. **时钟（0.3 天）**：`FrameClock` + 开关 + `--trace` 打印实际间隔。验证帧间隔 P95 ≤ 9ms。
2. **池化（0.3 天）**：`ItemPool` + 修 `fadeIn` bug。验证拖动全程 `rebuild==0`。
3. **外推（0.5 天）**：`LeadPredictor` + 单测 + 拖动实测滞后。验证 P95 滞后 ≤ 2pt、无过冲。
4. **验证与文档（0.3 天）**：smoke 新阶段、README/AGENTS、变更记录。

合计 **1–1.5 天**。

## 7. 风险与对策

| 风险 | 严重度 | 对策 |
|---|---|---|
| 外推导致「弹性/过冲」 | 中 | k 可调、方向反转立即归零、上限 40pt；默认 k=0.6 |
| displayLink 在睡眠/切 Space 时回调行为异常 | 中 | 监听 `NSWorkspace.activeSpaceDidChangeNotification` 后重置时钟状态；`--set clock=timer` 兜底 |
| 120Hz 下每帧都跑 tick，功耗上升 | 中 | 静止 15s 后降到 4Hz（沿用现有降频逻辑）；displayLink 的 `isPaused` |
| 池化后残留空块（alpha=0 但仍在窗口里） | 低 | `isHidden` + `alpha=0` 双保险；自检断言不可见块数不影响截图 |
| 与方案 A 冲突 | 低 | A 换几何、B 换时序；A 上线后 B 的外推作用于「清晰区域矩形」，接口不变 |

## 8. 怎么验证

```bash
# 时钟间隔
./build/PrivacyWindow.app/Contents/MacOS/PrivacyWindow --set clock=displaylink --trace --smoke 5
# 期望：trace 里的 dt 行 P95 ≤ 9ms（120Hz）

# 拖动滞后（靶窗口用 probe3 --stay --drift，或 --mouse 模拟）
python3 spike/smoke.py --drag-lag
# 期望：lag P95 ≤ 2pt；关掉 predict 时 ≈7–15pt

# 帧重建
--trace 输出 rebuild=0（拖动全程）
```

验收指标：

| 指标 | 现状 | 目标 |
|---|---|---|
| 帧间隔 P95（120Hz 屏） | 17.56 ms | ≤ 9 ms |
| 拖动时覆盖层滞后 P95 | 7–15 pt | ≤ 2 pt |
| 拖动时重建次数 | 每帧可能 1 次 | 0 |
| 静止时 CPU | < 1% | < 1%（不退化） |
| 切 Space 时覆盖层 | 保持可见（有滞后） | 保持可见（不变） |

## 9. 结论

- **便宜、见效快**：1–1.5 天，改动 ~200 行，全是公开 API。
- 直接解决用户说的「跟手」问题，并把「滞后」从 10pt 量级压到 2pt 量级。
- **不解决切割/接缝**（那是方案 A），但顺带消灭「重建闪烁」。
- 最大风险是历史包袱（第六轮被回滚过），所以**必须拆开、可开关、逐项提交验证**。