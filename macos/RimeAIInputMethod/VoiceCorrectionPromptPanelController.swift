import AppKit

/// 顶部居中的纠错收录悬浮提示：
/// - 默认停留 5 秒：超时无操作自动确认收录并消失；期间点击提示主体立即确认并消失，
///   点击 `×` 取消收录并消失。
/// - 使用无激活浮窗，不会抢占当前输入框焦点，也不干扰用户继续打字。
private final class VoiceCorrectionFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 深浅色切换时同步刷新描边与柔和叠层颜色。
private final class VoiceCorrectionBackgroundView: NSVisualEffectView {
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

/// 支持非激活态首击即触发、带悬停与按压反馈的轻量按钮区域。
private final class VoiceCorrectionActionButton: NSButton {
    var fillCornerRadius: CGFloat = 0
    var fillInset: CGFloat = 0
    /// 为 true 时整个矩形内（包含标签等子视图）都直接命中本按钮。
    var capturesSubviewHits = false

    private var isHovering = false
    private var didPushPointingHandCursor = false
    private let highlightLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        title = ""
        setButtonType(.momentaryChange)
        wantsLayer = true
        highlightLayer.actions = [
            "backgroundColor": NSNull(),
            "frame": NSNull(),
            "cornerRadius": NSNull(),
        ]
        layer?.insertSublayer(highlightLayer, at: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0 else {
            return nil
        }
        if capturesSubviewHits {
            let local = convert(point, from: superview)
            return bounds.contains(local) ? self : nil
        }
        return super.hitTest(point)
    }

    override func layout() {
        super.layout()
        highlightLayer.frame = bounds.insetBy(dx: fillInset, dy: fillInset)
        highlightLayer.cornerRadius = fillCornerRadius
        highlightLayer.cornerCurve = .continuous
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self {
            removeTrackingArea(area)
        }
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [
                .mouseEnteredAndExited,
                .activeAlways,
                .inVisibleRect,
            ],
            owner: self,
            userInfo: nil
        ))
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            resetHoverState()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override var isHighlighted: Bool {
        didSet {
            refreshHighlight()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovering = true
        refreshHighlight()
        if !didPushPointingHandCursor {
            NSCursor.pointingHand.push()
            didPushPointingHandCursor = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovering = false
        refreshHighlight()
        popCursorIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshHighlight()
    }

    func resetHoverState() {
        isHovering = false
        isHighlighted = false
        popCursorIfNeeded()
        refreshHighlight()
    }

    private func popCursorIfNeeded() {
        guard didPushPointingHandCursor else {
            return
        }
        didPushPointingHandCursor = false
        NSCursor.pop()
    }

    func refreshHighlight() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color: NSColor
            if isHighlighted {
                color = NSColor.labelColor.withAlphaComponent(0.11)
            } else if isHovering {
                color = NSColor.labelColor.withAlphaComponent(0.06)
            } else {
                color = .clear
            }
            highlightLayer.backgroundColor = color.cgColor
        }
    }
}

@MainActor
final class VoiceCorrectionPromptPanelController: NSObject, NSWindowDelegate {
    private enum Layout {
        static let horizontalPadding: CGFloat = 14
        static let verticalPadding: CGFloat = 10
        static let dotSize: CGFloat = 7
        static let dotSpacing: CGFloat = 7
        static let titleHeight: CGFloat = 15
        static let titleMessageSpacing: CGFloat = 3
        static let messageHeight: CGFloat = 20
        static let dividerWidth: CGFloat = 1
        static let dividerVerticalInset: CGFloat = 10
        static let closeAreaWidth: CGFloat = 38
        static let minPanelWidth: CGFloat = 228
        static let maxPanelWidth: CGFloat = 440
        static let cornerRadius: CGFloat = 14
        static let screenEdgeMargin: CGFloat = 12
        static let topInset: CGFloat = 18
        static let overlapAvoidanceSpacing: CGFloat = 10
    }

    nonisolated static let defaultTitle = "收录热词 · 点击确认"
    nonisolated static let defaultAutoConfirmSeconds: TimeInterval = 5.0
    nonisolated private static let maxAutoConfirmSeconds: TimeInterval = 86_400

    private let panel: VoiceCorrectionFloatingPanel
    private let backgroundView: VoiceCorrectionBackgroundView
    private let surfaceTintView = NSView()
    private let confirmButton = VoiceCorrectionActionButton()
    private let statusDotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let messageLabel = NSTextField(labelWithString: "")
    private let dividerView = NSView()
    private let closeButton = VoiceCorrectionActionButton()

    private let isVoiceOverEnabled: () -> Bool
    private var confirmHandler: (() -> Void)?
    private var cancelHandler: (() -> Void)?
    private var autoConfirmWorkItem: DispatchWorkItem?
    private var countdownTimer: DispatchSourceTimer?
    private var autoConfirmDeadline: Date?
    private var currentTitle: String = ""
    private var currentMessage: String = ""
    private var currentAnchorRect: NSRect = .zero

    var isVisible: Bool {
        panel.isVisible
    }

    override convenience init() {
        self.init(isVoiceOverEnabled: { NSWorkspace.shared.isVoiceOverEnabled })
    }

    init(isVoiceOverEnabled: @escaping () -> Bool) {
        self.isVoiceOverEnabled = isVoiceOverEnabled
        panel = VoiceCorrectionFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 260, height: 58),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        backgroundView = VoiceCorrectionBackgroundView(
            frame: NSRect(x: 0, y: 0, width: 260, height: 58)
        )
        super.init()

        panel.delegate = self
        panel.title = "RimeAI 热词收录提示"
        panel.isFloatingPanel = true
        // isFloatingPanel 会重置窗口层级：level 必须在其后设置才能保持置顶。
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .transient,
        ]
        panel.backgroundColor = .clear
        panel.isOpaque = false

        backgroundView.material = .menu
        backgroundView.state = .active
        backgroundView.blendingMode = .behindWindow
        backgroundView.wantsLayer = true
        backgroundView.layer?.cornerRadius = Layout.cornerRadius
        backgroundView.layer?.cornerCurve = .continuous
        backgroundView.layer?.masksToBounds = true
        backgroundView.layer?.borderWidth = 0.5
        backgroundView.autoresizingMask = [.width, .height]
        backgroundView.onAppearanceChange = { [weak self] in
            self?.refreshDynamicColors()
        }
        panel.contentView = backgroundView

        surfaceTintView.wantsLayer = true
        surfaceTintView.autoresizingMask = [.width, .height]

        confirmButton.capturesSubviewHits = true
        confirmButton.target = self
        confirmButton.action = #selector(handleConfirm(_:))
        confirmButton.toolTip = "点击立即收录并关闭提示"
        confirmButton.setAccessibilityLabel("确认收录热词")

        statusDotView.wantsLayer = true
        statusDotView.layer?.cornerRadius = Layout.dotSize / 2
        statusDotView.setAccessibilityElement(false)

        titleLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setAccessibilityElement(false)

        messageLabel.font = .systemFont(ofSize: 14, weight: .medium)
        messageLabel.textColor = .labelColor
        messageLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.setAccessibilityElement(false)

        confirmButton.addSubview(statusDotView)
        confirmButton.addSubview(titleLabel)
        confirmButton.addSubview(messageLabel)

        dividerView.wantsLayer = true

        closeButton.target = self
        closeButton.action = #selector(handleCancel(_:))
        closeButton.fillInset = 7
        closeButton.fillCornerRadius = 8
        closeButton.toolTip = "取消（不收录）"
        closeButton.setAccessibilityLabel("取消收录热词")
        if let symbol = NSImage(
            systemSymbolName: "xmark",
            accessibilityDescription: "取消收录热词"
        )?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        ) {
            closeButton.image = symbol
            closeButton.imagePosition = .imageOnly
            closeButton.contentTintColor = .secondaryLabelColor
        } else {
            closeButton.title = "×"
            closeButton.font = .systemFont(ofSize: 14, weight: .medium)
            closeButton.contentTintColor = .secondaryLabelColor
        }

        for view in [
            surfaceTintView,
            confirmButton,
            dividerView,
            closeButton,
        ] {
            backgroundView.addSubview(view)
        }

        refreshDynamicColors()
    }

    deinit {
        autoConfirmWorkItem?.cancel()
        countdownTimer?.cancel()
    }

    static func formattedSummary(
        for corrections: [VoiceLearnedCorrection]
    ) -> String {
        let head = corrections
            .prefix(2)
            .map { "\($0.wrongText) → \($0.correctedText)" }
            .joined(separator: "、")
        if corrections.count > 2 {
            return "\(head) 等 \(corrections.count) 项"
        }
        return head
    }

    /// 水平居中并贴近屏幕顶部可见区域（避开菜单栏与底部输入框）；
    /// 若与可见听写浮窗相交，则自动下移到其下方，避免遮挡或截获听写按钮点击。
    static func resolvedOrigin(
        for size: NSSize,
        in visibleFrame: NSRect,
        avoiding avoidedRect: NSRect? = nil
    ) -> NSPoint {
        let centeredX = round(visibleFrame.midX - size.width / 2)
        let clampedX = min(
            max(centeredX, visibleFrame.minX + Layout.screenEdgeMargin),
            visibleFrame.maxX - size.width - Layout.screenEdgeMargin
        )
        let preferredY = visibleFrame.maxY - size.height - Layout.topInset
        let clampedY = min(
            max(preferredY, visibleFrame.minY + Layout.screenEdgeMargin),
            visibleFrame.maxY - size.height - Layout.screenEdgeMargin
        )
        var candidate = NSRect(origin: NSPoint(x: clampedX, y: clampedY), size: size)
        if let avoidedRect, !avoidedRect.isEmpty, candidate.intersects(avoidedRect) {
            let belowAvoidedY = avoidedRect.minY - size.height - Layout.overlapAvoidanceSpacing
            let minY = visibleFrame.minY + Layout.screenEdgeMargin
            if belowAvoidedY >= minY {
                candidate.origin.y = belowAvoidedY
            } else {
                let aboveAvoidedY = avoidedRect.maxY + Layout.overlapAvoidanceSpacing
                let maxY = visibleFrame.maxY - size.height - Layout.screenEdgeMargin
                if aboveAvoidedY <= maxY {
                    candidate.origin.y = aboveAvoidedY
                } else {
                    candidate.origin.y = minY
                }
            }
        }
        return candidate.origin
    }

    static func countdownTitle(remainingSeconds: Int) -> String {
        "收录热词 · \(max(1, remainingSeconds))s 后自动收录"
    }

    /// 展示居中悬浮提示：
    /// - 默认停留 5 秒，超时无操作自动触发 `onConfirm` 并消失；
    /// - 期间点击提示主体立即触发 `onConfirm` 并消失；
    /// - 点击 `×` 立即触发 `onCancel` 并消失。
    func show(
        title: String? = nil,
        message: String,
        anchorRect: NSRect = .zero,
        avoidingRect: NSRect? = nil,
        autoConfirmAfterSeconds: TimeInterval? = VoiceCorrectionPromptPanelController.defaultAutoConfirmSeconds,
        onConfirm: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        cancelAutoConfirmTimers()

        let effectiveDuration: TimeInterval? = if !isVoiceOverEnabled(),
            let autoConfirmAfterSeconds,
            autoConfirmAfterSeconds.isFinite,
            autoConfirmAfterSeconds > 0
        {
            min(autoConfirmAfterSeconds, Self.maxAutoConfirmSeconds)
        } else {
            nil
        }
        let resolvedTitle: String
        if let title, !title.isEmpty {
            resolvedTitle = title
        } else if let effectiveDuration {
            resolvedTitle = Self.countdownTitle(
                remainingSeconds: max(1, Int(ceil(effectiveDuration)))
            )
        } else {
            resolvedTitle = Self.defaultTitle
        }

        currentTitle = resolvedTitle
        currentMessage = message
        currentAnchorRect = anchorRect
        confirmHandler = onConfirm
        cancelHandler = onCancel

        titleLabel.stringValue = resolvedTitle
        messageLabel.stringValue = message
        confirmButton.setAccessibilityLabel("确认收录：\(message)")
        confirmButton.setAccessibilityValue(resolvedTitle)
        confirmButton.resetHoverState()
        closeButton.resetHoverState()

        layoutAndPosition(anchorRect: anchorRect, avoidingRect: avoidingRect)
        panel.orderFrontRegardless()
        announce("\(resolvedTitle)，\(message)")

        if let effectiveDuration {
            scheduleAutoConfirm(
                after: effectiveDuration,
                updatesTitleCountdown: title == nil || title?.isEmpty == true
            )
        }
    }

    /// 若当前纠错提示正在显示，随听写浮窗的位置变化或隐藏实时避让与回弹。
    func repositionIfVisible(avoiding avoidedRect: NSRect?) {
        guard panel.isVisible else {
            return
        }
        let targetSize = panel.frame.size
        let visibleFrame = targetScreenVisibleFrame(for: currentAnchorRect)
        let targetOrigin = Self.resolvedOrigin(
            for: targetSize,
            in: visibleFrame,
            avoiding: avoidedRect
        )
        guard targetOrigin != panel.frame.origin else {
            return
        }
        panel.setFrameOrigin(targetOrigin)
    }

    func hide() {
        cancelAutoConfirmTimers()
        confirmHandler = nil
        cancelHandler = nil
        currentTitle = ""
        currentMessage = ""
        currentAnchorRect = .zero
        titleLabel.stringValue = ""
        messageLabel.stringValue = ""
        confirmButton.setAccessibilityValue("")
        confirmButton.resetHoverState()
        closeButton.resetHoverState()
        panel.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        hide()
    }

    private func scheduleAutoConfirm(
        after duration: TimeInterval,
        updatesTitleCountdown: Bool
    ) {
        let deadline = Date().addingTimeInterval(duration)
        autoConfirmDeadline = deadline

        weak var weakWork: DispatchWorkItem?
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let work = weakWork else {
                    return
                }
                self.performAutoConfirmIfStillPending(for: work)
            }
        }
        weakWork = work
        autoConfirmWorkItem = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + duration,
            execute: work
        )

        guard updatesTitleCountdown, duration >= 1.0 else {
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + 1.0,
            repeating: 1.0,
            leeway: .milliseconds(50)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshCountdownTitle()
            }
        }
        countdownTimer = timer
        timer.resume()
    }

    private func performAutoConfirmIfStillPending(for work: DispatchWorkItem) {
        guard !work.isCancelled,
              autoConfirmWorkItem === work
        else {
            return
        }
        // 用户正在按住确认或取消按钮时，避免在 NSCell 跟踪循环内关闭窗口；推迟一个极短间隔让点击完成。
        if confirmButton.isHighlighted || closeButton.isHighlighted {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                MainActor.assumeIsolated {
                    self?.performAutoConfirmIfStillPending(for: work)
                }
            }
            return
        }
        handleConfirm(nil)
    }

    private func refreshCountdownTitle() {
        guard let deadline = autoConfirmDeadline, panel.isVisible else {
            return
        }
        let remaining = max(1, Int(ceil(deadline.timeIntervalSinceNow)))
        let updated = Self.countdownTitle(remainingSeconds: remaining)
        guard updated != currentTitle else {
            return
        }
        currentTitle = updated
        titleLabel.stringValue = updated
        confirmButton.setAccessibilityValue(updated)
    }

    private func cancelAutoConfirmTimers() {
        autoConfirmWorkItem?.cancel()
        autoConfirmWorkItem = nil
        countdownTimer?.cancel()
        countdownTimer = nil
        autoConfirmDeadline = nil
    }

    @objc private func handleConfirm(_ sender: Any?) {
        let handler = confirmHandler
        hide()
        handler?()
    }

    @objc private func handleCancel(_ sender: Any?) {
        let handler = cancelHandler
        hide()
        handler?()
    }

    private func layoutAndPosition(
        anchorRect: NSRect,
        avoidingRect: NSRect? = nil
    ) {
        let titleWidth = ceil(titleLabel.fittingSize.width)
        let messageWidth = ceil(messageLabel.fittingSize.width)
        let contentTextWidth = max(
            Layout.dotSize + Layout.dotSpacing + titleWidth,
            messageWidth
        )
        let leftDesiredWidth = Layout.horizontalPadding
            + contentTextWidth
            + Layout.horizontalPadding
        let desiredPanelWidth = leftDesiredWidth
            + Layout.dividerWidth
            + Layout.closeAreaWidth
        let panelWidth = min(
            Layout.maxPanelWidth,
            max(Layout.minPanelWidth, desiredPanelWidth)
        )
        let panelHeight = Layout.verticalPadding * 2
            + Layout.titleHeight
            + Layout.titleMessageSpacing
            + Layout.messageHeight
        let targetSize = NSSize(width: panelWidth, height: panelHeight)
        let visibleFrame = targetScreenVisibleFrame(for: anchorRect)
        let origin = Self.resolvedOrigin(
            for: targetSize,
            in: visibleFrame,
            avoiding: avoidingRect
        )

        panel.setFrame(NSRect(origin: origin, size: targetSize), display: true)
        backgroundView.frame = NSRect(origin: .zero, size: targetSize)
        surfaceTintView.frame = backgroundView.bounds

        let leftWidth = panelWidth - Layout.closeAreaWidth - Layout.dividerWidth
        confirmButton.frame = NSRect(
            x: 0,
            y: 0,
            width: leftWidth,
            height: panelHeight
        )

        let titleY = panelHeight - Layout.verticalPadding - Layout.titleHeight
        let dotY = round(titleY + (Layout.titleHeight - Layout.dotSize) / 2)
        statusDotView.frame = NSRect(
            x: Layout.horizontalPadding,
            y: dotY,
            width: Layout.dotSize,
            height: Layout.dotSize
        )
        let titleX = Layout.horizontalPadding + Layout.dotSize + Layout.dotSpacing
        titleLabel.frame = NSRect(
            x: titleX,
            y: titleY,
            width: max(0, leftWidth - titleX - Layout.horizontalPadding),
            height: Layout.titleHeight
        )

        let messageY = Layout.verticalPadding
        messageLabel.frame = NSRect(
            x: Layout.horizontalPadding,
            y: messageY,
            width: max(0, leftWidth - Layout.horizontalPadding * 2),
            height: Layout.messageHeight
        )

        dividerView.frame = NSRect(
            x: leftWidth,
            y: Layout.dividerVerticalInset,
            width: Layout.dividerWidth,
            height: max(0, panelHeight - Layout.dividerVerticalInset * 2)
        )

        closeButton.frame = NSRect(
            x: leftWidth + Layout.dividerWidth,
            y: 0,
            width: Layout.closeAreaWidth,
            height: panelHeight
        )

        refreshDynamicColors()
    }

    private func targetScreenVisibleFrame(for anchorRect: NSRect) -> NSRect {
        let screen: NSScreen?
        if !anchorRect.isEmpty {
            let point = NSPoint(x: anchorRect.midX, y: anchorRect.midY)
            screen = NSScreen.screens.first { $0.frame.contains(point) }
                ?? NSScreen.main
                ?? NSScreen.screens.first
        } else {
            let mouse = NSEvent.mouseLocation
            screen = NSScreen.screens.first { $0.frame.contains(mouse) }
                ?? NSScreen.main
                ?? NSScreen.screens.first
        }
        return screen?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1_920, height: 1_080)
    }

    private func refreshDynamicColors() {
        let appearance = backgroundView.effectiveAppearance
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        appearance.performAsCurrentDrawingAppearance {
            surfaceTintView.layer?.backgroundColor = (
                isDark
                    ? NSColor.white.withAlphaComponent(0.03)
                    : NSColor.white.withAlphaComponent(0.42)
            ).cgColor
            backgroundView.layer?.borderColor = (
                isDark
                    ? NSColor.white.withAlphaComponent(0.16)
                    : NSColor.black.withAlphaComponent(0.10)
            ).cgColor
            statusDotView.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            dividerView.layer?.backgroundColor = NSColor.separatorColor
                .withAlphaComponent(isDark ? 0.45 : 0.35)
                .cgColor
        }
        confirmButton.refreshHighlight()
        closeButton.refreshHighlight()
    }

    private func announce(_ message: String) {
        let target: Any = NSApp ?? panel
        NSAccessibility.post(
            element: target,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ]
        )
    }

#if DEBUG
    struct TestingSnapshot: Equatable {
        let isVisible: Bool
        let title: String
        let message: String
        let panelFrame: NSRect
        let confirmFrame: NSRect
        let closeFrame: NSRect
        let hasConfirmHandler: Bool
        let hasCancelHandler: Bool
        let autoConfirmScheduled: Bool
        let countdownTimerActive: Bool
        let confirmAcceptsFirstMouse: Bool
        let closeAcceptsFirstMouse: Bool
    }

    var testingSnapshot: TestingSnapshot {
        TestingSnapshot(
            isVisible: panel.isVisible,
            title: currentTitle,
            message: currentMessage,
            panelFrame: panel.frame,
            confirmFrame: confirmButton.frame,
            closeFrame: closeButton.frame,
            hasConfirmHandler: confirmHandler != nil,
            hasCancelHandler: cancelHandler != nil,
            autoConfirmScheduled: autoConfirmWorkItem.map { !$0.isCancelled } ?? false,
            countdownTimerActive: countdownTimer != nil,
            confirmAcceptsFirstMouse: confirmButton.acceptsFirstMouse(for: nil),
            closeAcceptsFirstMouse: closeButton.acceptsFirstMouse(for: nil)
        )
    }

    func confirmTitleMidpointHitsConfirmButton() -> Bool {
        let titleMidInConfirm = NSPoint(x: titleLabel.frame.midX, y: titleLabel.frame.midY)
        let pointInBackground = confirmButton.convert(titleMidInConfirm, to: backgroundView)
        return backgroundView.hitTest(pointInBackground) === confirmButton
    }

    func simulateConfirmClick() {
        confirmButton.performClick(nil)
    }

    func simulateCloseClick() {
        closeButton.performClick(nil)
    }
#endif
}
