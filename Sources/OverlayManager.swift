import AppKit

// 覆盖层的做法：每块屏幕一整层 `NSVisualEffectView`（铺满），用一张低分辨率遮罩决定哪里模糊。
// 遮罩里不透明 = 模糊，透明 = 清晰。清晰区域只有三类：鼠标悬停的焦点窗口、不处理的窗口（白名单、太小的窗口等）、
// 永远清晰的窗口（设置窗口）。前两类只把**露出来**的部分当洞，否则压在它们上面的窗口会跟着清晰。
//
// 为什么不是“给每个被遮窗口算几块”：
// 那样要按 z 序做矩形减法，把窗口切成一条条“方砖”，窗口一露一挡块数就变，覆盖层跟着重建，
// 拖窗口时一闪一闪；切换桌面时窗口在滑、覆盖层不滑，残留的方块盖不住新桌面。
// 一整层永远铺满屏幕，这些问题从几何上就不存在：只会改变“哪里是洞”。

enum RegionMath {
    /// `rect` 减去若干 `holes` 之后剩下的矩形（互不重叠，覆盖原区域）。
    static func subtract(_ rect: CGRect, _ holes: [CGRect]) -> [CGRect] {
        let valid = holes.map { $0.intersection(rect) }.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
        guard !valid.isEmpty else { return [rect] }

        // 用所有洞的左右边把区域竖着切成条；每条内，每个洞要么整条覆盖、要么完全不碰
        var cuts: [CGFloat] = [rect.minX, rect.maxX]
        for h in valid { cuts.append(h.minX); cuts.append(h.maxX) }
        cuts = Array(Set(cuts)).sorted()

        var out: [CGRect] = []
        for i in 0..<(cuts.count - 1) {
            let x0 = cuts[i], x1 = cuts[i + 1]
            guard x1 - x0 >= 1 else { continue }
            var spans: [(CGFloat, CGFloat)] = [(rect.minY, rect.maxY)]
            for h in valid where h.minX <= x0 && h.maxX >= x1 {
                var next: [(CGFloat, CGFloat)] = []
                for (lo, hi) in spans {
                    if h.maxY <= lo || h.minY >= hi {
                        next.append((lo, hi))
                    } else {
                        if h.minY - lo >= 1 { next.append((lo, h.minY)) }
                        if hi - h.maxY >= 1 { next.append((h.maxY, hi)) }
                    }
                }
                spans = next
            }
            out.append(contentsOf: spans.map { CGRect(x: x0, y: $0.0, width: x1 - x0, height: $0.1 - $0.0) })
        }
        return out
    }
}

// MARK: - 清晰区域

enum ClearRegion {
    /// 应该保持清晰的矩形（CG 全局坐标，z 序前 → 后）：焦点窗口 + `alwaysClear` 的窗口。
    /// 黑名单窗口即使被当成焦点也不清晰（`pinned`），由调用方保证不会传进来；这里再防一次。
    static func rects(windows: [WindowInfo], focus: CGWindowID?) -> [CGRect] {
        // z 序前 → 后：排在前面的窗口盖在后面的上面
        var clear: [CGRect] = []
        for (index, window) in windows.enumerated() {
            if window.alwaysClear {
                clear.append(window.bounds)
            } else if window.ignored || (window.id == focus && !window.pinned) {
                // 焦点窗口和不处理的窗口只把**露出来**的部分当洞。如果整块矩形都挖掉，
                // 压在它上面的别的窗口会跟着清晰（实测：焦点是几乎铺满屏幕的窗口时，上面的小窗全漏了）。
                clear.append(contentsOf: RegionMath.subtract(window.bounds, windows[..<index].map(\.bounds)))
            }
        }
        return clear
    }

    /// 桌面本身永远不盖：每块屏幕的可见区域减去所有窗口，剩下的部分当洞。
    /// 壁纸和桌面文件在窗口之间露出来的地方因此始终清晰；被窗口压住的部分仍照常处理。
    /// 传进来的是屏幕可见区域的 CG 全局坐标（与窗口 bounds 同一套坐标）。
    static func desktopRects(screens: [CGRect], windows: [WindowInfo]) -> [CGRect] {
        let occupied = windows.map(\.bounds)
        return screens.flatMap { RegionMath.subtract($0, occupied) }
    }

    /// `rect` 落在这些清晰矩形里的面积。矩形之间可能重叠，所以按 x 切成不重叠的竖条再累加。
    static func covered(_ rects: [CGRect], by rect: CGRect) -> CGFloat {
        let clipped = rects.map { $0.intersection(rect) }.filter { !$0.isNull }
        guard !clipped.isEmpty else { return 0 }
        let edges = Set(clipped.flatMap { [$0.minX, $0.maxX] }).sorted()
        var total: CGFloat = 0
        for i in 0..<(edges.count - 1) {
            let x0 = edges[i], x1 = edges[i + 1]
            guard x1 > x0 else { continue }
            // 每一竖条里，被覆盖的 y 区间并集长度
            let spans = clipped.filter { $0.minX <= x0 && $0.maxX >= x1 }.map { ($0.minY, $0.maxY) }.sorted { $0.0 < $1.0 }
            var length: CGFloat = 0, currentMinY: CGFloat = -1, currentMaxY: CGFloat = -1
            for (y0, y1) in spans {
                if y0 > currentMaxY {
                    length += currentMaxY - currentMinY
                    currentMinY = y0; currentMaxY = y1
                } else {
                    currentMaxY = max(currentMaxY, y1)
                }
            }
            length += currentMaxY - currentMinY
            total += (x1 - x0) * length
        }
        return total
    }

    /// 几何是否变了。亚像素级的抖动不值得重画遮罩。
    static func isSame(_ a: [CGRect], _ b: [CGRect], tolerance: CGFloat = 0.5) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if abs(x.minX - y.minX) > tolerance || abs(x.minY - y.minY) > tolerance
                || abs(x.width - y.width) > tolerance || abs(x.height - y.height) > tolerance {
                return false
            }
        }
        return true
    }
}

// MARK: - 遮罩位图

/// 把“整屏不透明 + 若干透明洞”画成一张小图。位图坐标 = 屏幕本地坐标（原点左下）× scale。
///
/// 只用 CPU 和一个字节数组，不走 Core Image：`--selftest` 这种没有窗口的进程里初始化 Metal 会崩
/// （`_MTLBinaryArchive` 里的断言），而且 450×292 的图手写盒式模糊只要零点几毫秒。
enum MaskRenderer {
    /// 遮罩分辨率相对屏幕点数的比例。1/4 时 1800×1169 的屏只有 450×292 像素。
    static let scale: CGFloat = 0.25
    /// 生成的位图：只有 alpha 通道，255 = 模糊，0 = 清晰
    private(set) static var lastImage: CGImage?

    static func image(screenSize: CGSize, holes: [CGRect], feather: CGFloat) -> CGImage? {
        let width = max(1, Int((screenSize.width * scale).rounded()))
        let height = max(1, Int((screenSize.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return nil }
        // alphaOnly 位图只有 alpha 通道：填任何不透明颜色 = 不透明；.clear = 透明
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setBlendMode(.clear)
        for hole in holes {
            context.fill(CGRect(x: hole.minX * scale, y: hole.minY * scale,
                                width: hole.width * scale, height: hole.height * scale))
        }
        let radius = Int((feather * scale).rounded())
        if radius > 0, let data = context.data {
            // 直接在位图的缓冲区上原地模糊，不用再拷一份出来
            let buffer = UnsafeMutableRawBufferPointer(start: data, count: width * height)
            var pixels = [UInt8](buffer)
            boxBlur(&pixels, width: width, height: height, radius: radius, passes: 3)
            pixels.withUnsafeBytes { raw in buffer.copyBytes(from: raw) }
        }
        guard let image = context.makeImage() else { return nil }
        lastImage = image
        return image
    }

    /// 盒式模糊，滑动窗口 O(n)。屏幕外当作不透明，所以图的四边不会被磨薄。
    static func boxBlur(_ pixels: inout [UInt8], width: Int, height: Int, radius: Int, passes: Int) {
        guard radius > 0, width > 0, height > 0 else { return }
        var temp = [UInt8](repeating: 0, count: pixels.count)
        for _ in 0..<passes {
            horizontal(&pixels, into: &temp, width: width, height: height, radius: radius)
            vertical(&temp, into: &pixels, width: width, height: height, radius: radius)
        }
    }

    private static func horizontal(_ src: inout [UInt8], into dst: inout [UInt8], width: Int, height: Int, radius: Int) {
        let window = 2 * radius + 1
        for y in 0..<height {
            let row = y * width
            var sum = 0
            for k in -radius...radius { sum += Int(src[row + min(width - 1, max(0, k))]) }
            for x in 0..<width {
                dst[row + x] = UInt8(sum / window)
                let leaving = x - radius, entering = x + radius + 1
                sum -= Int(src[row + max(0, leaving)])
                sum += Int(src[row + min(width - 1, entering)])
            }
        }
    }

    private static func vertical(_ src: inout [UInt8], into dst: inout [UInt8], width: Int, height: Int, radius: Int) {
        let window = 2 * radius + 1
        for x in 0..<width {
            var sum = 0
            for k in -radius...radius { sum += Int(src[min(height - 1, max(0, k)) * width + x]) }
            for y in 0..<height {
                dst[y * width + x] = UInt8(sum / window)
                let leaving = y - radius, entering = y + radius + 1
                sum -= Int(src[max(0, leaving) * width + x])
                sum += Int(src[min(height - 1, entering) * width + x])
            }
        }
    }
}

// MARK: - 每块屏幕一层

final class ScreenOverlay {
    let screen: NSScreen
    let displayID: CGDirectDisplayID
    let window: NSWindow
    private let blur = NSVisualEffectView()
    private let dim = NSView()
    /// 两层各要一个 mask layer（CALayer 不能共享），但 contents 指向同一张位图
    private let blurMask = CALayer()
    private let dimMask = CALayer()
    private let mainHeight: CGFloat

    /// 本屏当前用于画遮罩的洞（屏幕本地坐标）
    private(set) var holes: [CGRect] = []
    /// 遮罩累计重画次数。稳定运行时只应在几何真的变化时增长。
    private(set) var maskRedraws = 0
    private(set) var shown = false
    /// 当前暗化 alpha，调试自检用
    var dimAlpha: CGFloat { dim.alphaValue }

    init(screen: NSScreen) {
        self.screen = screen
        self.displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
        self.mainHeight = Geometry.mainCG.height

        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true          // 点击、拖拽、滚动全部穿透
        window.isMovable = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.floatingWindow)) + 1) // 高于普通窗口，低于 Dock 与菜单栏
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.alphaValue = 0
        window.contentView?.wantsLayer = true

        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        dim.wantsLayer = true
        dim.layer?.backgroundColor = NSColor.black.cgColor
        dim.layer?.masksToBounds = true
        blurMask.contentsGravity = .resize
        dimMask.contentsGravity = .resize
        blur.layer?.mask = blurMask
        dim.layer?.mask = dimMask
        window.contentView?.addSubview(blur)
        window.contentView?.addSubview(dim)
        layoutSubviews()
    }

    /// 屏幕位置或分辨率变了
    func layoutSubviews() {
        window.setFrame(screen.frame, display: false)
        blur.frame = CGRect(origin: .zero, size: screen.frame.size)
        dim.frame = blur.frame
        blurMask.frame = blur.frame
        dimMask.frame = blur.frame
    }

    /// 本屏可见区域（CG 全局坐标），用来算“桌面”在哪
    var visibleFrameCG: CGRect { Geometry.nsToCG(screen.visibleFrame, mainHeight: mainHeight) }

    /// 把 CG 全局矩形换成本屏本地坐标（原点在本屏左下），并裁到本屏范围
    func localRect(for cgRect: CGRect) -> CGRect? {
        let screenCG = Geometry.nsToCG(screen.frame, mainHeight: mainHeight)
        let clipped = cgRect.intersection(screenCG)
        guard !clipped.isNull, clipped.width > 0.5, clipped.height > 0.5 else { return nil }
        let ns = Geometry.cgToNS(clipped, mainHeight: mainHeight)
        return CGRect(x: ns.minX - screen.frame.minX, y: ns.minY - screen.frame.minY, width: ns.width, height: ns.height)
    }

    /// `clear`：应保持清晰的矩形（CG 全局坐标）；`visible`：这块屏是否需要覆盖。
    /// 焦点切换时做淡入淡出；只是洞的位置变了就立刻重画遮罩，不做动画（跟手优先）。
    func update(clear: [CGRect], visible: Bool, settings: SettingsStore) {
        let local = clear.sorted { $0.minX < $1.minX }.compactMap { localRect(for: $0) }
        if !shown {
            holes = local
            redrawMask(feather: settings.feather)
        } else if !ClearRegion.isSame(holes, local) {
            // 新洞先立刻补上遮罩（宁可多糊一帧，也不要漏出清晰的一块），再更新
            holes = local
            redrawMask(feather: settings.feather)
        }
        if visible != shown {
            shown = visible
            if visible { window.orderFrontRegardless() }
            window.animator().alphaValue = visible ? 1 : 0
        }
    }

    func applySettings(_ settings: SettingsStore) {
        blur.material = settings.material.effect
        blur.isHidden = settings.lowPower          // 低性能模式：不用毛玻璃，只留暗色遮罩
        dim.alphaValue = CGFloat(settings.overlayDimAlpha)
        if shown { redrawMask(feather: settings.feather) }
    }

    func hide(settings: SettingsStore) {
        update(clear: [], visible: false, settings: settings)
    }

    private func redrawMask(feather: CGFloat) {
        maskRedraws += 1
        guard let image = MaskRenderer.image(screenSize: screen.frame.size, holes: holes, feather: feather) else { return }
        blurMask.contents = image
        dimMask.contents = image
    }
}

// MARK: - 管理

/// 管理所有屏幕的覆盖层。
final class OverlayManager {
    private let settings: SettingsStore
    private var screens: [CGDirectDisplayID: ScreenOverlay] = [:]
    /// 是否被整体关闭（设置里的开关）。关着时不画任何覆盖。
    private var disabled = false

    init(settings: SettingsStore) {
        self.settings = settings
        disabled = !settings.enabled
        rebuildScreens()
    }

    /// 覆盖层窗口数 = 屏幕数
    var overlayWindowCount: Int { screens.count }
    var visibleOverlayWindowCount: Int { screens.values.filter(\.shown).count }
    var coveredWindowIDs: Set<CGWindowID> { [] }

    /// 所有覆盖层窗口都应忽略鼠标事件（点击、拖拽、滚动穿透）
    var allIgnoreMouse: Bool { screens.values.allSatisfy { $0.window.ignoresMouseEvents } }

    /// 调试统计：正在显示的层数、遮罩重画次数
    var debugCounts: (items: Int, pooled: Int, created: Int) {
        (screens.values.reduce(0) { $0 + $1.maskRedraws }, 0, 0)
    }

    /// 任一屏覆盖层上的暗化 alpha（所有屏应该一致），调试自检用
    var appliedDimAlpha: CGFloat? { screens.values.first?.dimAlpha }

    /// `windows`：本帧的可处理窗口（z 序，前 → 后）；`focus`：保持清晰的窗口 id；
    /// `pausedScreens`：完全暂停覆盖的屏幕（例如上面有全屏 App）。
    func update(windows: [WindowInfo], focus: CGWindowID?, pausedScreens: Set<CGDirectDisplayID>) {
        syncScreensIfNeeded()
        let clear: [CGRect]
        if disabled {
            clear = []
        } else {
            // 桌面永远不盖：屏幕可见区域里没有窗口的部分一律当洞。
            // 按 displayID 排序，保证每帧的洞顺序稳定，不会因为字典顺序变化反复重画遮罩。
            let ordered = screens.values.sorted { $0.displayID < $1.displayID }
            let desktop = ClearRegion.desktopRects(screens: ordered.map(\.visibleFrameCG), windows: windows)
            clear = ClearRegion.rects(windows: windows, focus: focus) + desktop
        }
        for (id, overlay) in screens {
            overlay.update(clear: clear, visible: !disabled && !pausedScreens.contains(id), settings: settings)
        }
    }

    func hideAll() {
        for overlay in screens.values { overlay.hide(settings: settings) }
    }

    func settingsChanged() {
        disabled = !settings.enabled
        for overlay in screens.values { overlay.applySettings(settings) }
    }

    private func syncScreensIfNeeded() {
        let current = NSScreen.screens.compactMap {
            $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        }
        guard Set(current) != Set(screens.keys) else { return }
        rebuildScreens()
    }

    func rebuildScreens() {
        for overlay in screens.values { overlay.window.orderOut(nil) }
        screens = [:]
        for screen in NSScreen.screens {
            let overlay = ScreenOverlay(screen: screen)
            // 新建的层必须立刻套用当前设置：`dim.alphaValue` 默认是 1，不套用就是全黑，
            // 暗化滑块也失效。启动和插拔显示器都走这里。
            overlay.applySettings(settings)
            screens[overlay.displayID] = overlay
        }
    }
}
