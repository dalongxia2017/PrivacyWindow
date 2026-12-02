import AppKit

/// 帧时钟：优先用和显示刷新同步的 `CADisplayLink`（macOS 14 起可从 `NSScreen` 取），
/// 拿不到时退回 `Timer`。只负责「什么时候该跑一帧」，不关心 tick 里做什么。
///
/// 为什么不用 `Timer(timeInterval: 1/60)`：实测间隔 P50 16.67 ms、P95 17.56 ms、最大 19.85 ms，
/// 和 120 Hz 屏幕的刷新不同步，覆盖层改 frame 的时刻会落在两帧之间，观感就是「跟不上手」。
/// 同一个探针里 `CADisplayLink` 的间隔是 P50 8.31 ms、P95 8.71 ms、最大 9.34 ms。
final class FrameClock {
    enum Kind: String {
        case displayLink
        case timer
    }

    /// `--set clock=timer` 强制退回 Timer，用来 A/B 对比两种时钟。
    static var allowDisplayLink = true

    private(set) var kind: Kind = .timer
    private(set) var isRunning = false
    /// 期望的最小回调间隔（秒）。displayLink 模式按显示刷新回调，比这更快时跳帧。
    private(set) var interval: TimeInterval = 1.0 / 60

    private var link: CADisplayLink?
    private var timer: Timer?
    private var handler: ((TimeInterval) -> Void)?
    private var lastFire: TimeInterval = 0

    deinit {
        stop()
    }

    /// `interval` 是期望的最小回调间隔。>= 0.1 秒（关闭状态）用 Timer 省电。
    func start(interval: TimeInterval, handler: @escaping (TimeInterval) -> Void) {
        stop()
        self.handler = handler
        self.interval = interval
        if interval >= 0.1 || !Self.allowDisplayLink || !startDisplayLink() {
            startTimer(interval: interval)
        }
        isRunning = true
    }

    func stop() {
        link?.invalidate()
        link = nil
        timer?.invalidate()
        timer = nil
        handler = nil
        isRunning = false
        lastFire = 0
    }

    /// 屏幕参数变化后 `NSScreen` 给的 display link 可能失效，按原参数重建一次。
    func restart() {
        guard let handler else { return }
        start(interval: interval, handler: handler)
    }

    // MARK: - 两种实现

    private func startDisplayLink() -> Bool {
        guard let screen = NSScreen.screens.first else { return false }
        let link = screen.displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        kind = .displayLink
        return true
    }

    /// Timer 回退路径：1/120 秒的 Timer 没有意义（分辨率是 1 ms，抖动比刷新周期还大），统一按 60 Hz 起。
    private func startTimer(interval: TimeInterval) {
        let period = max(interval, 1.0 / 60)
        let timer = Timer(timeInterval: period, repeats: true) { [weak self] _ in self?.timerFired() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        kind = .timer
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        // 显示比目标更快时跳帧（例如 120 Hz 屏上目标 60 Hz）
        if lastFire != 0, now - lastFire < interval * 0.8 { return }
        lastFire = now
        handler?(now)
    }

    private func timerFired() {
        let now = CACurrentMediaTime()
        lastFire = now
        handler?(now)
    }
}