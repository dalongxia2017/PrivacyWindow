import AppKit
import Carbon

/// 纯逻辑自检：`PrivacyWindow --selftest`。不弹任何窗口。
enum SelfTest {
    static func run() -> Bool {
        geometryRoundTrip()
        windowParsing()
        hitTest()
        desktopClear()
        focusImmediate()
        focusDebounce()
        focusFlapping()
        focusVanish()
        maskRenderer()
        fullscreenPause()
        pausePolicy()
        splitViewLayout()
        pinnedWindows()
        alwaysClearWindows()
        occludedFocus()
        hotKeyTitles()
        stageManagerReader()
        defaultsRoundTrip()
        idleTracker()
        print(failures == 0 ? "ALL PASSED (\(tests) tests)" : "FAILED: \(failures) assertion(s) in \(tests) tests")
        return failures == 0
    }

    private static var tests = 0
    private static var failures = 0

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        tests += 1
        if condition() {
            print("  ok   \(name)")
        } else {
            failures += 1
            print("  FAIL \(name)")
        }
    }

    private static func entry(_ id: CGWindowID, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat,
                              pid: pid_t = 100, layer: Int = 0, alpha: Double = 1) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
         kCGWindowAlpha as String: alpha,
         kCGWindowBounds as String: ["X": x, "Y": y, "Width": w, "Height": h] as [String: NSNumber]]
    }

    private static func expect(_ name: String, _ condition: Bool) {
        SelfTest.check(name, condition)
    }

    private static func geometryRoundTrip() {
        let h: CGFloat = 1169
        let r = CGRect(x: 300, y: 577, width: 400, height: 292)
        let back = Geometry.cgToNS(Geometry.nsToCG(r, mainHeight: h), mainHeight: h)
        expect("geometry round trip", back == r)
        // 实测：NS {{400,300},{320,232}} ↔ CG {{400,637},{320,232}}
        let cg = Geometry.nsToCG(CGRect(x: 400, y: 300, width: 320, height: 232), mainHeight: h)
        expect("ns→cg matches probe", cg == CGRect(x: 400, y: 637, width: 320, height: 232))
        expect("point flip", Geometry.nsToCG(CGPoint(x: 10, y: 0), mainHeight: h) == CGPoint(x: 10, y: h))
    }

    private static func windowParsing() {
        let list: [[String: Any]] = [
            entry(1, 0, 0, 1800, 39, pid: 172, layer: 24),                       // 菜单栏
            entry(2, 0, 39, 1800, 1130, pid: 10),                                // 普通窗口
            entry(3, 1800, 0, 40, 20, pid: 11),                                  // 太小
            entry(4, 1800, 0, 600, 400, pid: 12, alpha: 0),                      // 透明
            entry(5, 1800, 100, 600, 400, pid: 999),                             // 自己
            entry(6, 100, 100, 300, 300, pid: 13),                               // 白名单
            entry(7, 100, 100, 300, 300, pid: 14, layer: -2147483601),           // 通知中心小组件
            entry(8, 100, 400, 300, 300, pid: 15),
        ]
        let names: [pid_t: (String, String?)] = [
            10: ("A", "com.a"), 11: ("B", "com.b"), 12: ("C", "com.c"), 13: ("D", "com.d"),
            14: ("E", "com.e"), 15: ("F", nil),
        ]
        func processed(_ ws: [WindowInfo]) -> [CGWindowID] { ws.filter { !$0.ignored }.map(\.id) }
        // com.d 白名单（不处理 → ignored，永远清晰），com.a 黑名单（保留并钉住）；太小的 3 也留下，但 ignored
        let out = WindowSnapshot.parse(list, ownPID: 999, whitelist: ["com.d"], blacklist: ["com.a"]) { names[$0] ?? ("?", nil) }
        expect("keeps layer-0, ≥80pt, opaque, other apps, not whitelisted", processed(out) == [2, 8])
        expect("whitelisted and too-small windows stay in z-order as ignored", out.map(\.id) == [2, 3, 6, 8] && out.filter(\.ignored).map(\.id) == [3, 6])
        expect("bundle-less app is kept", out.last?.bundleID == nil)
        expect("blacklisted window is pinned", out.first?.pinned == true && out.last?.pinned == false)
        expect("ignored windows are never the focus", HitTest.candidate(windows: [out[2]], at: CGPoint(x: 150, y: 150)) == nil)
        // 白名单窗口永远清晰（不论有没有焦点）；它压住别的窗口时，那一块由白名单窗口自己占着，不算漏
        let whitelistHoles = ClearRegion.rects(windows: [out[2], out[3]], focus: 8)
        expect("whitelisted window is always clear",
               ClearRegion.covered(whitelistHoles, by: out[2].bounds) == 300 * 300)
        let behind = WindowInfo(id: 9, bounds: CGRect(x: 0, y: 0, width: 1800, height: 1169), pid: 16, ownerName: "G", bundleID: "com.g")
        // 没有焦点时，白名单后面的普通窗口照常盖住（遮罩是整层的，洞只有白名单那一块）
        let stacked = ClearRegion.rects(windows: [out[2], behind], focus: nil)
        expect("only the whitelist window is clear when nothing is focused",
               stacked == [out[2].bounds] && ClearRegion.covered(stacked, by: CGRect(x: 500, y: 500, width: 100, height: 100)) == 0)
        // 被别的窗口完全盖住的不处理窗口不需要洞（看不出来）
        let hidden = ClearRegion.rects(windows: [behind, out[2]], focus: nil)
        expect("ignored window hidden behind another window needs no hole", hidden.isEmpty)

        // 反转白名单：只处理 com.a（仍是黑名单 → 钉住）和 com.b（但它的窗口太小）；com.c、com.d 和没有 bundle id 的 F 都 ignored
        let only: Set<String> = ["com.a", "com.b"]
        let inverted = WindowSnapshot.parse(list, ownPID: 999, whitelist: [], blacklist: ["com.a"], only: only) { names[$0] ?? ("?", nil) }
        expect("inverted whitelist keeps only listed apps", processed(inverted) == [2])
        expect("inverted whitelist still pins blacklisted apps", inverted.first?.pinned == true)
        // 反转但列表为空 = 什么都不处理：所有窗口都 ignored
        let none = WindowSnapshot.parse(list, ownPID: 999, whitelist: [], blacklist: [], only: []) { names[$0] ?? ("?", nil) }
        expect("inverted whitelist with an empty list covers nothing", processed(none).isEmpty && !none.isEmpty)
        // 窗口 2 在最前面且铺满屏幕，后面的 6、8 被它盖住，所以清晰面积就是 2 加上屏幕外的 3
        let allClear = ClearRegion.covered(ClearRegion.rects(windows: none, focus: 2), by: CGRect(x: 0, y: 0, width: 1800, height: 1169))
        expect("nothing is covered when everything is ignored", allClear == 1800 * 1130)
        let some = WindowSnapshot.parse(list, ownPID: 999, whitelist: [], blacklist: [], only: ["com.d"]) { names[$0] ?? ("?", nil) }
        expect("listed app becomes a normal (focusable, covered) window when inverted", processed(some) == [6] && some.first?.pinned == false)
    }

    private static func area(_ rects: [CGRect]) -> CGFloat {
        rects.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
    }

    private static func alwaysClearWindows() {
        let big = WindowInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800), pid: 10, ownerName: "b", bundleID: "com.b")
        let other = WindowInfo(id: 3, bounds: CGRect(x: 400, y: 500, width: 400, height: 300), pid: 12, ownerName: "o", bundleID: "com.o")
        var settings = WindowInfo(id: 5, bounds: CGRect(x: 100, y: 100, width: 480, height: 600), pid: 999, ownerName: "me", bundleID: "me")
        settings.alwaysClear = true
        func clearArea(_ windows: [WindowInfo], focus: CGWindowID?, of rect: CGRect) -> CGFloat {
            ClearRegion.covered(ClearRegion.rects(windows: windows, focus: focus), by: rect)
        }
        let settingsArea = settings.bounds.width * settings.bounds.height
        // 没有焦点：只有设置窗口是洞，别的窗口全部盖住
        let none = ClearRegion.rects(windows: [settings, other, big], focus: nil)
        expect("with no focus only the always-clear window is a hole", none == [settings.bounds])
        expect("settings window is fully clear with no focus", clearArea([settings, other, big], focus: nil, of: settings.bounds) == settingsArea)
        // 设置窗口在别的窗口下面：照样是洞（一整层遮罩，不看 z 序）
        expect("settings window below another window is still fully clear",
               ClearRegion.rects(windows: [other, settings, big], focus: nil) == [settings.bounds])
        // 压在上面的窗口成为焦点：两个洞都在
        let front = ClearRegion.rects(windows: [other, settings, big], focus: 3)
        expect("focused window in front of the settings window: both are holes", front == [other.bounds, settings.bounds])
        expect("both are fully clear",
               clearArea([other, settings, big], focus: 3, of: other.bounds) == other.bounds.width * other.bounds.height
                && clearArea([other, settings, big], focus: 3, of: settings.bounds) == settingsArea)
        // 鼠标停在设置窗口上：它不是焦点，下面的窗口按“没有焦点”处理
        expect("settings window is never the focus", HitTest.candidate(windows: [settings, big], at: CGPoint(x: 200, y: 200))?.id == 1)
        expect("settings window under the mouse → nil when nothing else is there",
               HitTest.candidate(windows: [settings], at: CGPoint(x: 200, y: 200)) == nil)
        // 焦点是别的窗口时，设置窗口照样是洞
        let focused = ClearRegion.rects(windows: [settings, big], focus: 1)
        // big 被 settings 压住一块：big 当焦点时只挖露出来的部分，settings 整块清晰，两者加起来正好是整块 big
        expect("settings window stays clear when another window is focused",
               focused.contains(settings.bounds)
                && ClearRegion.covered(focused, by: settings.bounds) == settingsArea
                && area(focused) == big.bounds.width * big.bounds.height
                && ClearRegion.covered(focused, by: big.bounds) == area(focused))

        // covered() 的算法：重叠、部分相交、不相交
        let a = CGRect(x: 0, y: 0, width: 100, height: 100), b = CGRect(x: 50, y: 0, width: 100, height: 100)
        expect("overlapping holes are counted once", ClearRegion.covered([a, b], by: CGRect(x: 0, y: 0, width: 200, height: 100)) == 15000)
        expect("hole partly outside the window counts only the overlap",
               ClearRegion.covered([a], by: CGRect(x: 50, y: 50, width: 200, height: 200)) == 2500)
        expect("disjoint hole covers nothing", ClearRegion.covered([a], by: CGRect(x: 150, y: 150, width: 10, height: 10)) == 0)
        expect("no holes → nothing clear", ClearRegion.covered([], by: a) == 0)
        let stacked = [CGRect(x: 0, y: 0, width: 100, height: 60), CGRect(x: 0, y: 40, width: 100, height: 60)]
        expect("holes stacked vertically are merged", ClearRegion.covered(stacked, by: a) == 10000)
        // isSame：亚像素抖动不算变化
        expect("sub-pixel jitter is not a change", ClearRegion.isSame([a], [a.offsetBy(dx: 0.3, dy: -0.2)]))
        expect("real movement is a change", !ClearRegion.isSame([a], [a.offsetBy(dx: 1, dy: 0)]))
        expect("different hole count is a change", !ClearRegion.isSame([a], [a, b]))

        // 真实列表：本进程的窗口默认被丢掉，在 alwaysClearIDs 里的才留下
        let list: [[String: Any]] = [
            entry(5, 100, 100, 480, 600, pid: 999),      // 自己的设置窗口
            entry(9, 0, 0, 1800, 1100, pid: 20),         // 别人的窗口
        ]
        let names: [pid_t: (String, String?)] = [999: ("me", "me"), 20: ("T", "com.t")]
        let dropped = WindowSnapshot.parse(list, ownPID: 999, whitelist: [], blacklist: [], bundleIDForPID: { names[$0] ?? ("?", nil) })
        expect("own window is dropped unless listed as always clear", dropped.map(\.id) == [9])
        let kept = WindowSnapshot.parse(list, ownPID: 999, whitelist: [], blacklist: [], alwaysClearIDs: [5], bundleIDForPID: { names[$0] ?? ("?", nil) })
        expect("own window listed as always clear is kept in z-order", kept.map(\.id) == [5, 9])
        expect("kept own window is flagged alwaysClear and not pinned", kept.first?.alwaysClear == true && kept.first?.pinned == false)
        // 反转白名单时它也不受影响（反转只认 bundle id，本进程的窗口本来认不出）
        let inverted = WindowSnapshot.parse(list, ownPID: 999, whitelist: [], blacklist: [], only: ["com.t"], alwaysClearIDs: [5],
                                            bundleIDForPID: { names[$0] ?? ("?", nil) })
        expect("settings window survives whitelist inversion", inverted.map(\.id) == [5, 9])
        expect("real-list layout leaves the settings window clear",
               ClearRegion.rects(windows: kept, focus: nil) == [CGRect(x: 100, y: 100, width: 480, height: 600)])
    }

    private static func hitTest() {
        let a = WindowInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 500, height: 500), pid: 1, ownerName: "a", bundleID: nil)
        let b = WindowInfo(id: 2, bounds: CGRect(x: 300, y: 300, width: 500, height: 500), pid: 2, ownerName: "b", bundleID: nil)
        // b 在前（z 序更高）
        expect("topmost wins", HitTest.candidate(windows: [b, a], at: CGPoint(x: 400, y: 400))?.id == 2)
        expect("lower window when outside top", HitTest.candidate(windows: [b, a], at: CGPoint(x: 100, y: 100))?.id == 1)
        expect("desktop", HitTest.candidate(windows: [b, a], at: CGPoint(x: 900, y: 900)) == nil)
        var pinnedB = b
        pinnedB.pinned = true
        expect("pinned window is not a candidate", HitTest.candidate(windows: [pinnedB, a], at: CGPoint(x: 400, y: 400))?.id == 1)
        expect("only pinned under mouse → nil", HitTest.candidate(windows: [pinnedB], at: CGPoint(x: 400, y: 400)) == nil)
    }

    private static func desktopClear() {
        let main = CGRect(x: 0, y: 39, width: 1800, height: 1130)
        let side = CGRect(x: 1800, y: 0, width: 1920, height: 1080)
        func window(_ rect: CGRect, ignored: Bool = false) -> WindowInfo {
            WindowInfo(id: 1, bounds: rect, pid: 10, ownerName: "w", bundleID: nil, ignored: ignored)
        }
        let w = window(CGRect(x: 400, y: 400, width: 320, height: 260))
        let rects = ClearRegion.desktopRects(screens: [main, side], windows: [w])
        let mainArea = main.width * main.height
        expect("desktop gaps are clear",
               ClearRegion.covered(rects, by: main) == mainArea - w.bounds.width * w.bounds.height)
        expect("second display is all desktop",
               ClearRegion.covered(rects, by: side) == side.width * side.height)
        expect("window area itself is not a desktop hole",
               ClearRegion.covered(rects, by: w.bounds) == 0)
        // 白名单 / 太小的窗口虽然不处理，仍然占着桌面的一块，不能把桌面洞放大
        expect("an ignored window still occupies its area",
               ClearRegion.covered(ClearRegion.desktopRects(screens: [main], windows: [window(w.bounds, ignored: true)]),
                                   by: w.bounds) == 0)
        expect("a fullscreen window leaves no desktop",
               ClearRegion.desktopRects(screens: [main], windows: [window(main)]).isEmpty)
        let edge = window(CGRect(x: 1700, y: 1000, width: 400, height: 400))
        expect("only the on-screen part of a window is subtracted",
               ClearRegion.covered(ClearRegion.desktopRects(screens: [main], windows: [edge]), by: main) == mainArea - 100 * 169)
        expect("no windows → the whole visible area is desktop",
               ClearRegion.covered(ClearRegion.desktopRects(screens: [main], windows: []), by: main) == mainArea)
    }

    private static func pausePolicy() {
        let main = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let side = CGRect(x: 1800, y: 0, width: 1920, height: 1080)
        let screens: [(id: CGDirectDisplayID, rect: CGRect)] = [(1, main), (2, side)]
        func window(_ rect: CGRect) -> WindowInfo { WindowInfo(id: 1, bounds: rect, pid: 10, ownerName: "x", bundleID: nil) }
        expect("disabled screen is paused, others keep working",
               PausePolicy.pausedScreens(windows: [], screens: screens, pauseOnFullscreen: true, stageManagerActive: false,
                                         disabledScreens: [2]) == [2])
        expect("stage manager pauses every screen",
               PausePolicy.pausedScreens(windows: [], screens: screens, pauseOnFullscreen: true, stageManagerActive: true,
                                         disabledScreens: []) == [1, 2])
        expect("nothing to pause → nothing paused",
               PausePolicy.pausedScreens(windows: [window(CGRect(x: 50, y: 50, width: 800, height: 600))], screens: screens,
                                         pauseOnFullscreen: false, stageManagerActive: false, disabledScreens: []).isEmpty)
    }

    private static func splitViewLayout() {
        // 分屏：两个窗口各占半块屏，都没有与整块屏幕重合，所以不触发全屏暂停
        let screen = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let left = WindowInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 900, height: 1169), pid: 10, ownerName: "L", bundleID: nil)
        let right = WindowInfo(id: 2, bounds: CGRect(x: 900, y: 0, width: 900, height: 1169), pid: 11, ownerName: "R", bundleID: nil)
        expect("split view is not treated as fullscreen",
               PausePolicy.pausedScreens(windows: [left, right], screens: [(1, screen)], pauseOnFullscreen: true,
                                         stageManagerActive: false, disabledScreens: []).isEmpty)
        // 一整层铺满：清晰区域就是焦点窗口；另一侧那半自然被盖住
        expect("mouse on left → only left is clear", ClearRegion.rects(windows: [left, right], focus: 1) == [left.bounds])
        expect("mouse on right → only right is clear", ClearRegion.rects(windows: [left, right], focus: 2) == [right.bounds])
        expect("no focus yet → nothing clear", ClearRegion.rects(windows: [left, right], focus: nil).isEmpty)
    }

    private static func pinnedWindows() {
        let normal = WindowInfo(id: 1, bounds: CGRect(x: 0, y: 0, width: 500, height: 500), pid: 10, ownerName: "n", bundleID: "com.n")
        var pinned = WindowInfo(id: 2, bounds: CGRect(x: 200, y: 200, width: 500, height: 500), pid: 11, ownerName: "p", bundleID: "com.p")
        pinned.pinned = true
        // 鼠标在黑名单窗口上：它不是焦点，所以没有任何洞，全部盖住
        expect("mouse on a pinned window → nothing is clear", ClearRegion.rects(windows: [pinned, normal], focus: nil).isEmpty)
        // 就算误把黑名单窗口当成焦点，也不能让它清晰
        expect("pinned window never becomes the hole", ClearRegion.rects(windows: [pinned, normal], focus: 2).isEmpty)
        // normal 当焦点：被黑名单窗口压住的那块不挖，否则黑名单窗口会跟着清晰
        let under = ClearRegion.rects(windows: [pinned, normal], focus: 1)
        expect("focused window is clear only where it is not covered by a pinned window",
               area(under) == normal.bounds.width * normal.bounds.height - pinned.bounds.intersection(normal.bounds).width * pinned.bounds.intersection(normal.bounds).height)
        expect("the part under the pinned window is not a hole",
               ClearRegion.covered(under, by: pinned.bounds.intersection(normal.bounds)) == 0)
    }

    private static func occludedFocus() {
        // 真实场景：Firefox 几乎铺满屏幕，靶窗口压在它上面，鼠标在 Firefox 上
        let firefox = WindowInfo(id: 1, bounds: CGRect(x: 0, y: 39, width: 1800, height: 1130), pid: 10, ownerName: "F", bundleID: "f")
        let target = WindowInfo(id: 2, bounds: CGRect(x: 300, y: 577, width: 400, height: 292), pid: 11, ownerName: "T", bundleID: "t")
        let hole = ClearRegion.rects(windows: [target, firefox], focus: 1)
        expect("window stacked on the focused window stays covered",
               ClearRegion.covered(hole, by: target.bounds) == 0)
        expect("rest of the focused window is clear",
               area(hole) == firefox.bounds.width * firefox.bounds.height - target.bounds.width * target.bounds.height)
        // 鼠标移到靶窗口上：靶窗口整块清晰，后面的 Firefox 被盖住
        let onTarget = ClearRegion.rects(windows: [target, firefox], focus: 2)
        expect("target is clear when it is the focus", onTarget == [target.bounds])
        // 三个窗口叠着，焦点在中间那层：洞 = 中间那层减去最上面那层
        let settings2 = WindowInfo(id: 3, bounds: CGRect(x: 350, y: 600, width: 200, height: 200), pid: 12, ownerName: "S", bundleID: "s")
        let middle = ClearRegion.rects(windows: [settings2, target, firefox], focus: 2)
        expect("focused window under another window is clear only where it shows",
               middle.count == 4 && area(middle) == target.bounds.width * target.bounds.height - 200 * 200
                && ClearRegion.covered(middle, by: settings2.bounds.intersection(target.bounds)) == 0
                && ClearRegion.covered(middle, by: target.bounds) == area(middle))
        // 设置窗口压在焦点窗口上：设置窗口整块清晰
        var settings = WindowInfo(id: 3, bounds: CGRect(x: 60, y: 40, width: 240, height: 300), pid: 999, ownerName: "me", bundleID: "me")
        settings.alwaysClear = true
        let both = ClearRegion.rects(windows: [settings, target, firefox], focus: 1)
        expect("settings window on top of a focused window stays fully clear",
               ClearRegion.covered(both, by: settings.bounds) == settings.bounds.width * settings.bounds.height)
        // 洞之间不重叠：每个洞的面积之和 == 整块清晰面积（covered 只算一遍）
        expect("holes never overlap", area(both) == ClearRegion.covered(both, by: firefox.bounds))
        expect("target is still covered when the settings window is open",
               ClearRegion.covered(both, by: target.bounds) == 0)
    }

    private static func hotKeyTitles() {
        expect("default hotkey is ⌥⌘P", HotKey.default.title == "⌥⌘P" && HotKey.default.isValid)
        expect("order of modifiers", HotKey(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(Carbon.shiftKey | Carbon.controlKey | Carbon.cmdKey)).title == "⌃⇧⌘K")
        expect("plain letter is not a valid hotkey", !HotKey(keyCode: UInt32(kVK_ANSI_K), modifiers: 0).isValid)
        expect("function key alone is valid", HotKey(keyCode: UInt32(kVK_F19), modifiers: 0).isValid)
        expect("modifier only is not a hotkey", HotKey(keyCode: 55, modifiers: UInt32(Carbon.cmdKey)).title == "未设置")
        expect("flags → carbon", HotKey.carbonModifiers(from: [.command, .shift]) == UInt32(Carbon.cmdKey | Carbon.shiftKey))
    }

    private static func stageManagerReader() {
        var reads = 0
        StageManager.overrideReader(forTest: { domain in reads += 1; return domain == "on" ? true : domain == "off" ? false : nil })
        expect("stage manager on", StageManager.isEnabled(preferencesDomain: "on") == true)
        expect("stage manager off", StageManager.isEnabled(preferencesDomain: "off") == false)
        expect("stage manager unknown → nil", StageManager.isEnabled(preferencesDomain: "missing") == nil)
        let monitor = StageManager.Monitor(interval: 10)
        // Monitor 读的是真实的偏好域
        StageManager.overrideReader(forTest: { _ in reads += 1; return true })
        reads = 0
        expect("monitor caches", monitor.isEnabled(now: 0) && monitor.isEnabled(now: 1) && reads == 1)
        expect("monitor refreshes after interval", monitor.isEnabled(now: 11) && reads == 2)
        expect("stale cache until interval", monitor.isEnabled(now: 12) && reads == 2)
    }

    private static func focusImmediate() {
        var r = FocusResolver(debounce: 0)
        let existing: Set<CGWindowID> = [1, 2]
        r.update(candidate: 1, existing: existing, now: 0)
        expect("debounce 0 switches at once", r.current == 1)
        r.update(candidate: 2, existing: existing, now: 0.001)
        expect("debounce 0 switches again", r.current == 2)
    }

    private static func focusDebounce() {
        var r = FocusResolver(debounce: 0.04)
        let existing: Set<CGWindowID> = [1, 2]
        r.update(candidate: 1, existing: existing, now: 0)
        expect("first focus still needs debounce", r.current == nil)
        r.update(candidate: 1, existing: existing, now: 0.039)
        expect("not yet", r.current == nil)
        r.update(candidate: 1, existing: existing, now: 0.041)
        expect("switched after 40ms", r.current == 1)
    }

    private static func focusFlapping() {
        var r = FocusResolver(debounce: 0.05)
        let existing: Set<CGWindowID> = [1, 2]
        r.update(candidate: 1, existing: existing, now: 0)
        r.update(candidate: 1, existing: existing, now: 0.1)
        // 在两个窗口之间来回：每次换候选都重新计时
        r.update(candidate: 2, existing: existing, now: 0.2)
        r.update(candidate: 1, existing: existing, now: 0.24)
        r.update(candidate: 2, existing: existing, now: 0.26)
        r.update(candidate: 2, existing: existing, now: 0.30)
        expect("flapping keeps original focus", r.current == 1)
        r.update(candidate: 2, existing: existing, now: 0.311)
        expect("stable candidate takes over", r.current == 2)
    }

    private static func focusVanish() {
        var r = FocusResolver(debounce: 0.1)
        r.update(candidate: 1, existing: [1, 2], now: 0)
        r.update(candidate: 1, existing: [1, 2], now: 0.2)
        expect("focused", r.current == 1)
        let changed = r.update(candidate: nil, existing: [2], now: 0.3)
        expect("vanished focus clears immediately", changed && r.current == nil)
        r.update(candidate: 2, existing: [2], now: 0.4)
        r.update(candidate: 2, existing: [2], now: 0.52)
        expect("next focus", r.current == 2)
    }

    /// 遮罩位图：不透明 = 模糊，透明 = 清晰。读取 alpha 通道验证洞的位置和大小。
    private static func maskRenderer() {
        func alpha(_ image: CGImage, x: Int, y: Int) -> UInt8 {
            guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 255 }
            return bytes[y * image.bytesPerRow + x]
        }
        let size = CGSize(width: 400, height: 300)
        guard let full = MaskRenderer.image(screenSize: size, holes: [], feather: 0) else {
            expect("mask: image is produced", false); return
        }
        expect("mask covers the whole screen", full.width == 100 && full.height == 75)
        expect("mask with no holes is fully opaque", alpha(full, x: 50, y: 37) == 255)
        let hole = CGRect(x: 100, y: 100, width: 200, height: 100)
        guard let masked = MaskRenderer.image(screenSize: size, holes: [hole], feather: 0) else {
            expect("mask: image with hole is produced", false); return
        }
        expect("inside the hole is clear", alpha(masked, x: 50, y: 37) == 0)
        expect("outside the hole stays opaque", alpha(masked, x: 10, y: 70) == 255 && alpha(masked, x: 90, y: 5) == 255)
        // 边缘：洞的边界正好落在位图坐标 × scale 上
        expect("hole spans exactly its rect (left edge)", alpha(masked, x: 24, y: 37) == 255 && alpha(masked, x: 25, y: 37) == 0)
        guard let soft = MaskRenderer.image(screenSize: size, holes: [hole], feather: 16) else {
            expect("mask: feathered image is produced", false); return
        }
        let insideEdge = alpha(soft, x: 26, y: 37), outsideEdge = alpha(soft, x: 22, y: 37), farOutside = alpha(soft, x: 10, y: 70)
        expect("feathered edge is a gradient, not a step", insideEdge > 0 && outsideEdge < 255)
        expect("feather keeps the far side fully opaque", farOutside == 255)
        expect("feather keeps the middle of the hole fully clear", alpha(soft, x: 50, y: 37) == 0)
        // 图像边缘不能因为高斯模糊而变淡（否则整层四周会漏出一条清晰带）
        expect("feather does not erode the screen border", alpha(soft, x: 0, y: 0) == 255 && alpha(soft, x: 99, y: 74) == 255)
    }

    private static func fullscreenPause() {
        let main = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let side = CGRect(x: 1800, y: 0, width: 1920, height: 1080)
        let screens: [(id: CGDirectDisplayID, rect: CGRect)] = [(1, main), (2, side)]
        func pause(_ windows: [CGRect], fullscreen: Bool = true) -> Set<CGDirectDisplayID> {
            PausePolicy.pausedScreens(windows: windows.map { WindowInfo(id: 1, bounds: $0, pid: 10, ownerName: "x", bundleID: nil) },
                                      screens: screens, pauseOnFullscreen: fullscreen, stageManagerActive: false, disabledScreens: [])
        }
        expect("no fullscreen → nothing paused", pause([CGRect(x: 50, y: 50, width: 800, height: 600)]).isEmpty)
        expect("fullscreen on side display pauses only it", pause([side]) == [2])
        // 贴着菜单栏下沿的最大化窗口不算全屏（菜单栏还露着）
        let maximized = CGRect(x: 0, y: 39, width: 1800, height: 1130)
        expect("maximized under menu bar is not fullscreen", pause([maximized]).isEmpty)
        expect("fullscreen with 1pt rounding", pause([CGRect(x: 0, y: 0, width: 1800, height: 1170)]) == [1])
        expect("fullscreen pause can be turned off", pause([side], fullscreen: false).isEmpty)
    }

    private static func idleTracker() {
        let p = CGPoint(x: 100, y: 100)
        var off = IdleTracker(timeout: 0)
        expect("idle watch off → never idle", !off.update(mouse: p, keyboardIdle: nil, now: 0)
               && !off.update(mouse: p, keyboardIdle: nil, now: 10_000))

        var t = IdleTracker(timeout: 10)
        expect("first frame only records a baseline", !t.update(mouse: p, keyboardIdle: 1000, now: 0))
        expect("still moving → not idle", !t.update(mouse: CGPoint(x: 101, y: 100), keyboardIdle: 1000, now: 5))
        expect("not yet → not idle", !t.update(mouse: CGPoint(x: 101, y: 100), keyboardIdle: 1000, now: 14.9))
        expect("mouse still for the timeout → idle", t.update(mouse: CGPoint(x: 101, y: 100), keyboardIdle: 1000, now: 15))
        expect("stays idle", t.update(mouse: CGPoint(x: 101, y: 100), keyboardIdle: 1000, now: 40))
        expect("one pixel of movement → active again", !t.update(mouse: CGPoint(x: 102, y: 100), keyboardIdle: 1000, now: 40.1))
        expect("timer restarts from that movement", !t.update(mouse: CGPoint(x: 102, y: 100), keyboardIdle: 1000, now: 49)
               && t.update(mouse: CGPoint(x: 102, y: 100), keyboardIdle: 1000, now: 50.2))

        // 打字时鼠标不动：敲键算操作，正在编辑的窗口不能被糊掉
        var k = IdleTracker(timeout: 10)
        _ = k.update(mouse: p, keyboardIdle: 1000, now: 0)
        expect("typing keeps it active", !k.update(mouse: p, keyboardIdle: 0.1, now: 9.9)
               && !k.update(mouse: p, keyboardIdle: 0.2, now: 15) && !k.update(mouse: p, keyboardIdle: 0.3, now: 30))
        expect("hands off the keyboard → idle after the timeout from the last key",
               !k.update(mouse: p, keyboardIdle: 0.9, now: 30.6) && k.update(mouse: p, keyboardIdle: 9.9, now: 40.3))

        // 拿不到键盘状态（nil）时只看鼠标
        var n = IdleTracker(timeout: 10)
        _ = n.update(mouse: p, keyboardIdle: nil, now: 0)
        expect("keyboard state unavailable → mouse only", n.update(mouse: p, keyboardIdle: nil, now: 10))

        // 设置改了：从 10 秒改成关闭、或改成 30 秒
        var c = IdleTracker(timeout: 10)
        _ = c.update(mouse: p, keyboardIdle: 1000, now: 0)
        c.timeout = 0
        expect("turning it off clears idle", !c.update(mouse: p, keyboardIdle: 1000, now: 20) && !c.isIdle)
        c.timeout = 30
        _ = c.update(mouse: p, keyboardIdle: 1000, now: 20)
        expect("turned back on → timing starts from now", !c.update(mouse: p, keyboardIdle: 1000, now: 49)
               && c.update(mouse: p, keyboardIdle: 1000, now: 50.1))

        expect("idle timeout titles", IdleTimeout.title(for: 0) == "关闭" && IdleTimeout.title(for: 20) == "20 秒"
               && IdleTimeout.title(for: 60) == "1 分钟" && IdleTimeout.title(for: 300) == "5 分钟"
               && IdleTimeout.title(for: 3600) == "1 小时")
        expect("idle timeout is rounded and clamped, not snapped to the presets",
               IdleTimeout.normalized(0) == 0 && IdleTimeout.normalized(45) == 45 && IdleTimeout.normalized(5) == 5
               && IdleTimeout.normalized(0.2) == 1 && IdleTimeout.normalized(99999) == IdleTimeout.customMax
               && IdleTimeout.normalized(-3) == 0)
        expect("idle timeout: presets vs custom value",
               !IdleTimeout.isCustom(0) && !IdleTimeout.isCustom(10) && IdleTimeout.isCustom(45) && IdleTimeout.isCustom(3600))
        expect("idle timeout: manual input is parsed as whole seconds",
               IdleTimeout.parse(" 90 ") == 90 && IdleTimeout.parse("1") == 1 && IdleTimeout.parse("100000") == IdleTimeout.customMax
               && IdleTimeout.parse("0") == nil && IdleTimeout.parse("-5") == nil && IdleTimeout.parse("1.5") == nil
               && IdleTimeout.parse("abc") == nil && IdleTimeout.parse("") == nil)
    }

    private static func defaultsRoundTrip() {
        let name = "PrivacyWindow.SelfTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let a = SettingsStore(defaults: defaults)
        expect("defaults", a.enabled && a.material == .hudWindow && a.desktopBehavior == .keepLast
            && a.animationMS == 150 && a.debounceMS == 40 && a.pauseOnFullscreen && a.pauseOnStageManager
            && !a.lowPower && a.hotkeyEnabled && a.hotkey == .default && a.overlayDimAlpha == 0.25 && a.idleTimeout == 0)
        a.enabled = false
        a.material = .popover
        a.dimAlpha = 0.5
        a.animationMS = 250
        a.debounceMS = 0
        a.add("com.x", to: .whitelist)
        a.add("com.x", to: .whitelist)
        a.add("com.p", to: .blacklist)
        a.desktopBehavior = .blurAll
        a.pauseOnFullscreen = false
        a.lowPower = true
        a.invertWhitelist = true
        a.disabledScreens = [3]
        a.hotkeyEnabled = false
        a.hotkey = HotKey(keyCode: UInt32(kVK_F19), modifiers: 0)
        a.idleTimeout = 60
        let b = SettingsStore(defaults: defaults)
        expect("persisted", !b.enabled && b.material == .popover && b.dimAlpha == 0.5
            && b.animationMS == 250 && b.debounceMS == 0 && b.whitelist == ["com.x"] && b.blacklist == ["com.p"]
            && b.desktopBehavior == .blurAll && !b.pauseOnFullscreen && b.lowPower && b.invertWhitelist
            && b.disabledScreens == [3] && !b.hotkeyEnabled && b.hotkey.keyCode == UInt32(kVK_F19) && b.idleTimeout == 60)
        expect("low power forces dim ≥ 50%", b.overlayDimAlpha == 0.5)
        b.dimAlpha = 0.1
        expect("low power raises a too-light dim", b.overlayDimAlpha == SettingsStore.lowPowerMinDim)
        b.lowPower = false
        expect("normal mode uses the dim as set", b.overlayDimAlpha == 0.1)
        expect("disabled screen lookup", !b.isScreenEnabled(3) && b.isScreenEnabled(1))
        expect("hotkey off → no active hotkey", b.activeHotKey == nil)
        b.hotkeyEnabled = true
        expect("hotkey on → active hotkey", b.activeHotKey == b.hotkey)
        // 同一个 App 不能同时出现在两个名单里
        b.add("com.x", to: .blacklist)
        expect("moving to blacklist removes from whitelist", b.whitelist.isEmpty && b.blacklist == ["com.p", "com.x"])
        b.remove("com.x", from: .blacklist)
        b.remove("com.missing", from: .whitelist)
        expect("remove from list", b.blacklist == ["com.p"] && b.whitelist.isEmpty)
        defaults.removePersistentDomain(forName: name)

        // 旧版本只有“排除 App”一个名单：升级后应当成为白名单
        let legacy = "PrivacyWindow.SelfTest.legacy.\(UUID().uuidString)"
        let legacyDefaults = UserDefaults(suiteName: legacy)!
        legacyDefaults.set(["com.old"], forKey: "pw.excludedBundleIDs")
        let c = SettingsStore(defaults: legacyDefaults)
        expect("old exclusion list becomes the whitelist", c.whitelist == ["com.old"] && c.blacklist.isEmpty)
        legacyDefaults.removePersistentDomain(forName: legacy)
    }
}
