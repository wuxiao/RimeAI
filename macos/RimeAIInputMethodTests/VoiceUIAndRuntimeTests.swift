import AppKit
import XCTest
@testable import RimeAIInputMethod

/// 运行时核心修复与听写浮窗：润色中直接上屏原文、云端热词 opt-in、
/// 润色截断回退、收紧后的超时，以及浮窗的 HIG 按钮次序、key window
/// 按键处理、状态可视化、降级/失败卡片与键帽式快捷键录制器。
/// 纯策略见 `VoiceRuntimePolicyTests`，设置页展示见
/// `VoiceSettingsPresentationTests`。
@MainActor
final class VoiceUIAndRuntimeTests: XCTestCase {
    private let anchor = NSRect(x: 300, y: 400, width: 2, height: 20)

    // MARK: - 润色/翻译中直接上屏原文（P0）

    func testPlainSpaceReturnAndEnterCommitRawTextWhileTransforming() {
        func decide(
            keyCode: UInt16,
            transforming: Bool,
            plain: Bool = true,
            pending: Bool = false
        ) -> VoiceDictationKeyDecision {
            VoiceDictationKeyRouter.decision(
                keyCode: keyCode,
                isExactVoiceShortcut: false,
                shortcutRegistered: false,
                hasActiveSession: true,
                pendingConfirmation: pending,
                isTransforming: transforming,
                isPlainConfirmationKey: plain
            )
        }

        // 空格 49 / 回车 36 / 小键盘 Enter 76：转换中一律“直接上屏原文”。
        for keyCode in [UInt16(49), 36, 76] {
            XCTAssertEqual(
                decide(keyCode: keyCode, transforming: true),
                .commitRawDuringTransform,
                "keyCode=\(keyCode)"
            )
        }
        // 不在转换中时保持既有语义：待确认才上屏，否则取消并透传按键。
        XCTAssertEqual(decide(keyCode: 49, transforming: false), .cancelAndContinue)
        XCTAssertEqual(decide(keyCode: 36, transforming: false, pending: true), .confirm)
        // 带修饰键的空格/回车（⌘空格等）不属于“直接上屏”。
        XCTAssertEqual(decide(keyCode: 49, transforming: true, plain: false), .cancelAndContinue)
        // Esc 仍然是取消；其他按键不劫持。
        XCTAssertEqual(decide(keyCode: 53, transforming: true), .cancelAndConsume)
        XCTAssertEqual(decide(keyCode: 0, transforming: true), .cancelAndContinue)
    }

    func testRawCommitNeverRecordsASkippedTranslationAsTranslated() {
        XCTAssertEqual(VoiceTransformRawCommit.plan(for: .dictation).actionKind, .dictation)
        let translated = VoiceTransformRawCommit.plan(for: .translate(.autoEnZh))
        XCTAssertEqual(translated.actionKind, .dictation, "原文未经翻译，不得记作一次翻译")
        XCTAssertNil(translated.targetLanguage)
        XCTAssertFalse(translated.polishApplied)
    }

    // MARK: - 云端热词 opt-in

    func testCloudHotwordsAreSentOnlyWhenOptedIn() {
        XCTAssertEqual(
            VoiceCloudHotwordPolicy.cloudHotwords(isEnabled: false, activeHotwords: ["张三", "RimeAI"]),
            [],
            "未显式开启时热词上下文绝不能离开本机"
        )
        XCTAssertEqual(
            VoiceCloudHotwordPolicy.cloudHotwords(isEnabled: true, activeHotwords: ["张三", "RimeAI"]),
            ["张三", "RimeAI"]
        )
    }

    // MARK: - 云端润色截断守卫

    func testPolishTruncationGuardFallsBackForLongInputs() {
        let input = String(repeating: "这是一段足够长的听写内容。", count: 10)
        XCTAssertGreaterThanOrEqual(input.count, VoiceCloudPolishTruncationGuard.minimumInputCharacters)

        XCTAssertTrue(
            VoiceCloudPolishTruncationGuard.looksTruncated(
                input: input,
                output: String(input.prefix(input.count / 2))
            ),
            "长输入只返回一半：判为截断，回退本地润色"
        )
        XCTAssertFalse(
            VoiceCloudPolishTruncationGuard.looksTruncated(
                input: input,
                output: String(input.prefix(Int(Double(input.count) * 0.75)))
            )
        )
        // 短输入本就容易有大幅删减，不触发。
        XCTAssertFalse(
            VoiceCloudPolishTruncationGuard.looksTruncated(input: "嗯那个你好", output: "你好")
        )
        XCTAssertFalse(
            VoiceCloudPolishTruncationGuard.fallbackStatus.isEmpty,
            "回退时必须给出清晰的状态说明"
        )
    }

    // MARK: - 超时口径

    func testSessionTimingIsTightened() {
        XCTAssertEqual(VoiceSessionTiming.finalizationDeadlineMilliseconds, 10_000)
        XCTAssertLessThan(
            VoiceSessionTiming.finalizationDeadlineMilliseconds,
            VoiceDictationConstants.maximumDeadlineMilliseconds,
            "不再沿用 30s 协议上限"
        )
        XCTAssertEqual(VoiceSessionTiming.cloudTransformDeadline(for: .polish), 6_000)
        XCTAssertEqual(VoiceSessionTiming.cloudTransformDeadline(for: .translate), 10_000)
        XCTAssertLessThan(
            VoiceSessionTiming.cloudTransformDeadline(for: .polish),
            VoiceSessionTiming.cloudTransformDeadline(for: .translate)
        )
    }

    // MARK: - 浮窗：HIG 次序与主按钮

    func testPendingConfirmationUsesHIGOrderWithASinglePrimaryAction() {
        let panel = VoiceDictationPanelController()

        panel.updatePreview(
            stable: "今天下午三点开会",
            partial: "",
            pendingConfirm: true,
            polishApplied: true,
            anchorRect: anchor,
            onConfirm: {},
            onCopy: {},
            onCancel: {}
        )

        let snapshot = panel.testingSnapshot
        XCTAssertEqual(snapshot.visibleButtonTitlesLeftToRight, ["关闭", "复制", "上屏"])
        XCTAssertEqual(snapshot.hint, "空格/回车上屏 · Esc 关闭")
        XCTAssertTrue(snapshot.confirmIsPrimary)
        // 实际落位：关闭在最左，上屏在最右。
        let cancelX = snapshot.buttonFrames["关闭"]?.minX
        let copyX = snapshot.buttonFrames["复制"]?.minX
        let confirmX = snapshot.buttonFrames["上屏"]?.minX
        XCTAssertNotNil(cancelX)
        XCTAssertNotNil(copyX)
        XCTAssertNotNil(confirmX)
        XCTAssertLessThan(cancelX!, copyX!)
        XCTAssertLessThan(copyX!, confirmX!)
        XCTAssertEqual(snapshot.status, "已润色")
        panel.hide()
    }

    func testPanelHandlesSpaceReturnCommandCAndEscapeWhenItIsTheKeyWindow() {
        let panel = VoiceDictationPanelController()
        var confirmed = 0
        var copied = 0
        var cancelled = 0
        panel.updatePreview(
            stable: "你好世界",
            partial: "",
            pendingConfirm: true,
            polishApplied: false,
            anchorRect: anchor,
            onConfirm: { confirmed += 1 },
            onCopy: { copied += 1 },
            onCancel: { cancelled += 1 }
        )

        // 用户点选了浮窗里的文字后面板成为 key window：空格/回车必须仍是“上屏”。
        XCTAssertTrue(panel.simulateKeyEquivalent(keyCode: 49))
        XCTAssertTrue(panel.simulateKeyEquivalent(keyCode: 36))
        XCTAssertEqual(confirmed, 2)
        // ⌘C：没有选中范围时复制完整文本。
        XCTAssertTrue(panel.simulateKeyEquivalent(keyCode: 8, modifiers: .command))
        XCTAssertEqual(copied, 1)
        XCTAssertTrue(panel.simulateKeyEquivalent(keyCode: 53))
        XCTAssertEqual(cancelled, 1)
        panel.hide()
    }

    func testPanelSwallowsSpaceWhileListeningInsteadOfBeeping() {
        let panel = VoiceDictationPanelController()
        panel.showListening(anchorRect: anchor, onCancel: {})

        XCTAssertTrue(panel.simulateKeyEquivalent(keyCode: 49), "聆听中没有可确认内容：吞掉空格")

        panel.hide()
    }

    // MARK: - 浮窗：状态可视化

    func testConnectingAndTransformingShowSpinnerWhileListeningShowsTimer() {
        let panel = VoiceDictationPanelController()

        panel.showConnecting(anchorRect: anchor, onCancel: {})
        var snapshot = panel.testingSnapshot
        XCTAssertTrue(snapshot.showsSpinner)
        XCTAssertFalse(snapshot.dotIsVisible)
        XCTAssertNil(snapshot.recordingTimer)

        panel.showListening(anchorRect: anchor, onCancel: {})
        snapshot = panel.testingSnapshot
        XCTAssertFalse(snapshot.showsSpinner)
        XCTAssertTrue(snapshot.dotIsVisible)
        XCTAssertEqual(snapshot.recordingTimer, "0:00", "聆听中显示实时录音计时")

        panel.showTransforming(
            statusText: "润色中…",
            sourcePreview: "原文",
            anchorRect: anchor,
            onCancel: {}
        )
        snapshot = panel.testingSnapshot
        XCTAssertTrue(snapshot.showsSpinner)
        XCTAssertEqual(snapshot.hint, "空格/回车直接上屏原文 · Esc 取消")
        XCTAssertNil(snapshot.recordingTimer)
        panel.hide()
    }

    func testListeningTimerCountsFromTheRequestedStartInstant() {
        let panel = VoiceDictationPanelController()
        panel.showListening(
            anchorRect: anchor,
            recordingStartedAt: Date(timeIntervalSinceNow: -12.4),
            onCancel: {}
        )

        XCTAssertEqual(panel.testingSnapshot.recordingTimer, "0:12")
        XCTAssertEqual(panel.testingSnapshot.status, "", "计时独立于状态徽标，不改变既有状态文本")
        panel.hide()
    }

    func testRecordingTimerFormatting() {
        XCTAssertEqual(VoicePanelFormatting.recordingTimer(seconds: 0), "0:00")
        XCTAssertEqual(VoicePanelFormatting.recordingTimer(seconds: 12), "0:12")
        XCTAssertEqual(VoicePanelFormatting.recordingTimer(seconds: 65), "1:05")
        XCTAssertEqual(VoicePanelFormatting.recordingTimer(seconds: 3_723), "1:02:03")
        XCTAssertEqual(VoicePanelFormatting.recordingTimer(seconds: -5), "0:00")
        XCTAssertEqual(
            VoicePanelFormatting.elapsedSeconds(
                since: Date(timeIntervalSinceNow: -12.9),
                now: Date(timeIntervalSinceNow: -3.2)
            ),
            9
        )
    }

    // MARK: - 浮窗：降级复制卡片

    func testPersistentCopyExplainsAccessibilityFallbackAndOffersAuthorization() {
        let panel = VoiceDictationPanelController()

        panel.showPersistentCopy(
            text: "已复制的内容",
            reason: .accessibilityNeeded,
            anchorRect: anchor,
            onCopied: {},
            onClose: {}
        )

        var snapshot = panel.testingSnapshot
        XCTAssertEqual(snapshot.persistentCopyReason, .accessibilityNeeded)
        XCTAssertEqual(
            snapshot.hint,
            "已复制到剪贴板，请按 ⌘V 粘贴（开启辅助功能权限可自动粘贴）",
            "真实原因是缺少辅助功能权限时不得显示“未检测到光标”"
        )
        XCTAssertFalse(snapshot.accessibilityIsHidden)
        XCTAssertEqual(snapshot.visibleButtonTitlesLeftToRight, ["关闭", "复制 ⌘C", "授权辅助功能"])
        XCTAssertTrue(snapshot.hasCopyHandler)
        XCTAssertTrue(snapshot.confirmIsHidden)
        XCTAssertFalse(snapshot.hasConfirmHandler)

        panel.showPersistentCopy(
            text: "焦点切换后的内容",
            reason: .focusSwitched,
            anchorRect: anchor,
            onCopied: {},
            onClose: {}
        )
        snapshot = panel.testingSnapshot
        XCTAssertEqual(snapshot.hint, "焦点已切换，内容已保留在浮窗")
        XCTAssertTrue(snapshot.accessibilityIsHidden)
        panel.hide()
    }

    // MARK: - 浮窗：失败卡片

    func testFailureCardOffersRetryAndContextualSystemSettings() {
        let panel = VoiceDictationPanelController()
        var retries = 0

        panel.showFailure(
            "麦克风或语音识别权限已被拒绝。",
            presentation: .microphonePermission,
            anchorRect: anchor,
            onRetry: { retries += 1 },
            onCancel: {}
        )
        var snapshot = panel.testingSnapshot
        XCTAssertFalse(snapshot.retryIsHidden)
        XCTAssertFalse(snapshot.settingsIsHidden, "权限类失败必须给出系统设置入口")
        XCTAssertFalse(snapshot.showsSpinner)
        XCTAssertTrue(snapshot.dotIsVisible)

        panel.showFailure(
            "识别超时。",
            presentation: .transient,
            anchorRect: anchor,
            onRetry: { retries += 1 },
            onCancel: {}
        )
        snapshot = panel.testingSnapshot
        XCTAssertFalse(snapshot.retryIsHidden)
        XCTAssertTrue(snapshot.settingsIsHidden, "非权限类失败不需要系统设置按钮")
        panel.hide()
        XCTAssertEqual(retries, 0)
    }

    // MARK: - 浮窗：会话内宽度单调

    func testPanelWidthIsMonotonicWithinASessionAndResetsBetweenSessions() {
        let panel = VoiceDictationPanelController()
        panel.showConnecting(anchorRect: anchor, onCancel: {})
        let connectingWidth = panel.testingSnapshot.panelSize.width

        let longText = String(repeating: "这是一段需要自动换行并动态调整弹窗高度的语音转写测试内容。", count: 4)
        panel.updatePreview(
            stable: longText,
            partial: "",
            pendingConfirm: false,
            polishApplied: false,
            anchorRect: anchor,
            onConfirm: {},
            onCancel: {}
        )
        let longWidth = panel.testingSnapshot.panelSize.width
        panel.updatePreview(
            stable: "短",
            partial: "",
            pendingConfirm: false,
            polishApplied: false,
            anchorRect: anchor,
            onConfirm: {},
            onCancel: {}
        )
        let revisedWidth = panel.testingSnapshot.panelSize.width

        XCTAssertGreaterThanOrEqual(longWidth, connectingWidth)
        XCTAssertEqual(revisedWidth, longWidth, "ASR 片段由长改短时宽度不得回缩（避免左右呼吸）")
        XCTAssertLessThanOrEqual(longWidth, 380)

        panel.hide()
        panel.showConnecting(anchorRect: anchor, onCancel: {})
        XCTAssertLessThanOrEqual(panel.testingSnapshot.panelSize.width, connectingWidth, "新会话重置宽度")
        panel.hide()
    }

    // MARK: - 快捷键录制器

    func testKeycapCaptureButtonKeepsAFixedWidthInEveryState() {
        let button = SettingsShortcutCaptureButton()
        let width = button.intrinsicContentSize.width
        XCTAssertEqual(width, SettingsShortcutCaptureButton.keycapWidth)

        button.showShortcut("⌃⇧V")
        button.beginCapture()
        XCTAssertEqual(button.intrinsicContentSize.width, width)
        button.showValidationFailure()
        XCTAssertEqual(button.intrinsicContentSize.width, width, "出错抖动时相邻控件不得跳动")
        button.cancelCapture()
        XCTAssertEqual(button.intrinsicContentSize.width, width)
        XCTAssertEqual(button.title, "更改…（当前 ⌃⇧V）")
        XCTAssertEqual(button.accessibilityValue() as? String, "⌃⇧V")
    }

    // MARK: - 纠错收录居中悬浮提示

    func testCorrectionPromptCentersHorizontallyNearTopOfScreen() {
        let visibleFrame = NSRect(x: 100, y: 40, width: 1440, height: 860)
        let size = NSSize(width: 280, height: 58)

        let origin = VoiceCorrectionPromptPanelController.resolvedOrigin(
            for: size,
            in: visibleFrame
        )

        // 水平居中：visibleFrame.midX = 820, 820 - 140 = 680。
        XCTAssertEqual(origin.x, 680)
        // 顶部留白 18pt：visibleFrame.maxY (900) - 58 - 18 = 824。
        XCTAssertEqual(origin.y, 824)
    }

    func testCorrectionPromptClickConfirmsAndDismissesWhileCloseCancelsAndDismisses() {
        let prompt = VoiceCorrectionPromptPanelController(isVoiceOverEnabled: { false })
        defer { prompt.hide() }
        var confirmed = 0
        var cancelled = 0

        prompt.show(
            message: "会话 → 绘画",
            anchorRect: anchor,
            onConfirm: { confirmed += 1 },
            onCancel: { cancelled += 1 }
        )
        var snapshot = prompt.testingSnapshot
        XCTAssertTrue(snapshot.isVisible)
        XCTAssertEqual(
            snapshot.title,
            VoiceCorrectionPromptPanelController.countdownTitle(remainingSeconds: 5)
        )
        XCTAssertEqual(snapshot.message, "会话 → 绘画")
        XCTAssertTrue(snapshot.hasConfirmHandler)
        XCTAssertTrue(snapshot.hasCancelHandler)
        XCTAssertTrue(snapshot.autoConfirmScheduled)
        XCTAssertTrue(snapshot.countdownTimerActive)
        XCTAssertTrue(snapshot.confirmAcceptsFirstMouse)
        XCTAssertTrue(snapshot.closeAcceptsFirstMouse)
        XCTAssertTrue(prompt.confirmTitleMidpointHitsConfirmButton())
        XCTAssertLessThan(snapshot.confirmFrame.maxX, snapshot.closeFrame.minX)

        // 点击主体：确认并立即消失，同时取消自动确认与倒计时计时器。
        prompt.simulateConfirmClick()
        snapshot = prompt.testingSnapshot
        XCTAssertEqual(confirmed, 1)
        XCTAssertEqual(cancelled, 0)
        XCTAssertFalse(snapshot.isVisible)
        XCTAssertFalse(snapshot.hasConfirmHandler)
        XCTAssertFalse(snapshot.hasCancelHandler)
        XCTAssertFalse(snapshot.autoConfirmScheduled)
        XCTAssertFalse(snapshot.countdownTimerActive)

        // 再次展示后点击 ×：取消并立即消失，且自动确认计时器已确定性取消。
        prompt.show(
            message: "会话 → 绘画",
            anchorRect: anchor,
            autoConfirmAfterSeconds: 0.05,
            onConfirm: { confirmed += 1 },
            onCancel: { cancelled += 1 }
        )
        XCTAssertTrue(prompt.testingSnapshot.isVisible)
        XCTAssertTrue(prompt.testingSnapshot.autoConfirmScheduled)

        prompt.simulateCloseClick()
        snapshot = prompt.testingSnapshot
        XCTAssertEqual(confirmed, 1)
        XCTAssertEqual(cancelled, 1)
        XCTAssertFalse(snapshot.isVisible)
        XCTAssertFalse(snapshot.hasConfirmHandler)
        XCTAssertFalse(snapshot.hasCancelHandler)
        XCTAssertFalse(snapshot.autoConfirmScheduled)
        XCTAssertFalse(snapshot.countdownTimerActive)
    }

    func testCorrectionPromptAutoConfirmsAfterTimeoutWhenUserDoesNotAct() {
        let prompt = VoiceCorrectionPromptPanelController(isVoiceOverEnabled: { false })
        defer { prompt.hide() }
        let autoConfirmed = expectation(description: "auto-confirm after timeout")
        var confirmed = 0
        var cancelled = 0

        XCTAssertEqual(VoiceCorrectionPromptPanelController.defaultAutoConfirmSeconds, 5.0)
        prompt.show(
            message: "会话 → 绘画",
            anchorRect: anchor,
            autoConfirmAfterSeconds: 0.08,
            onConfirm: {
                confirmed += 1
                autoConfirmed.fulfill()
            },
            onCancel: { cancelled += 1 }
        )
        XCTAssertTrue(prompt.testingSnapshot.isVisible)
        XCTAssertTrue(prompt.testingSnapshot.autoConfirmScheduled)

        wait(for: [autoConfirmed], timeout: 3.0)
        XCTAssertEqual(confirmed, 1)
        XCTAssertEqual(cancelled, 0)
        XCTAssertFalse(prompt.testingSnapshot.isVisible)
        XCTAssertFalse(prompt.testingSnapshot.autoConfirmScheduled)
    }

    func testCorrectionPromptSummaryAndCountdownTitleCoverBoundaries() {
        let one = [VoiceLearnedCorrection(wrongText: "会话", correctedText: "绘画", hotword: "绘画")]
        let two = one + [VoiceLearnedCorrection(wrongText: "法子", correctedText: "筏子", hotword: "筏子")]
        let three = two + [VoiceLearnedCorrection(wrongText: "时间", correctedText: "事件", hotword: "事件")]

        XCTAssertEqual(VoiceCorrectionPromptPanelController.formattedSummary(for: []), "")
        XCTAssertEqual(
            VoiceCorrectionPromptPanelController.formattedSummary(for: one),
            "会话 → 绘画"
        )
        XCTAssertEqual(
            VoiceCorrectionPromptPanelController.formattedSummary(for: two),
            "会话 → 绘画、法子 → 筏子"
        )
        XCTAssertEqual(
            VoiceCorrectionPromptPanelController.formattedSummary(for: three),
            "会话 → 绘画、法子 → 筏子 等 3 项"
        )

        XCTAssertEqual(
            VoiceCorrectionPromptPanelController.countdownTitle(remainingSeconds: 0),
            "收录热词 · 1s 后自动收录"
        )
        XCTAssertEqual(
            VoiceCorrectionPromptPanelController.countdownTitle(remainingSeconds: -3),
            "收录热词 · 1s 后自动收录"
        )
        XCTAssertEqual(
            VoiceCorrectionPromptPanelController.countdownTitle(remainingSeconds: 7),
            "收录热词 · 7s 后自动收录"
        )
    }

    func testCorrectionPromptHandlesNilNonPositiveAndInfiniteDurationsWithoutAutoConfirm() {
        let prompt = VoiceCorrectionPromptPanelController(isVoiceOverEnabled: { false })
        defer { prompt.hide() }
        var confirmed = 0

        // 每次 show() 都必须先取消上一轮计时器；NaN / ∞ / 非正数与 nil 均不得调度自动确认。
        for duration in [nil, 0.0, -2.0, Double.infinity, Double.nan] as [TimeInterval?] {
            prompt.show(
                message: "会话 → 绘画",
                anchorRect: anchor,
                autoConfirmAfterSeconds: duration,
                onConfirm: { confirmed += 1 },
                onCancel: {}
            )
            let snapshot = prompt.testingSnapshot
            XCTAssertTrue(snapshot.isVisible)
            XCTAssertFalse(snapshot.autoConfirmScheduled)
            XCTAssertFalse(snapshot.countdownTimerActive)
            XCTAssertEqual(
                snapshot.title,
                VoiceCorrectionPromptPanelController.defaultTitle
            )
        }
        XCTAssertEqual(confirmed, 0)
        prompt.hide()
        XCTAssertFalse(prompt.testingSnapshot.isVisible)
    }

    func testCorrectionPromptDisablesAutoConfirmWhenVoiceOverIsEnabled() {
        let prompt = VoiceCorrectionPromptPanelController(isVoiceOverEnabled: { true })
        defer { prompt.hide() }
        var confirmed = 0

        prompt.show(
            message: "会话 → 绘画",
            anchorRect: anchor,
            autoConfirmAfterSeconds: 5.0,
            onConfirm: { confirmed += 1 },
            onCancel: {}
        )
        let snapshot = prompt.testingSnapshot
        XCTAssertTrue(snapshot.isVisible)
        XCTAssertEqual(snapshot.title, VoiceCorrectionPromptPanelController.defaultTitle)
        XCTAssertFalse(snapshot.autoConfirmScheduled)
        XCTAssertFalse(snapshot.countdownTimerActive)
        XCTAssertEqual(confirmed, 0)
    }

    func testCorrectionPromptCustomTitleAndHideCancelPendingAutoConfirm() {
        let prompt = VoiceCorrectionPromptPanelController(isVoiceOverEnabled: { false })
        defer { prompt.hide() }
        var confirmed = 0

        prompt.show(
            title: "自定义标题",
            message: "会话 → 绘画",
            anchorRect: anchor,
            autoConfirmAfterSeconds: 0.05,
            onConfirm: { confirmed += 1 },
            onCancel: {}
        )
        XCTAssertEqual(prompt.testingSnapshot.title, "自定义标题")
        XCTAssertTrue(prompt.testingSnapshot.isVisible)
        XCTAssertTrue(prompt.testingSnapshot.autoConfirmScheduled)
        XCTAssertFalse(prompt.testingSnapshot.countdownTimerActive)

        prompt.hide()
        XCTAssertFalse(prompt.testingSnapshot.isVisible)
        XCTAssertFalse(prompt.testingSnapshot.hasConfirmHandler)
        XCTAssertFalse(prompt.testingSnapshot.autoConfirmScheduled)
        XCTAssertEqual(confirmed, 0)
    }

    func testCorrectionPromptOffsetsAndSnapsBackAcrossOverlapAndEdgeFallbacks() {
        let visibleFrame = NSRect(x: 100, y: 40, width: 1440, height: 860)
        let size = NSSize(width: 280, height: 58)
        let normalOrigin = VoiceCorrectionPromptPanelController.resolvedOrigin(
            for: size,
            in: visibleFrame
        )
        XCTAssertEqual(normalOrigin, NSPoint(x: 680, y: 824))

        // 听写浮窗位于屏幕底部（不重叠）：保持默认顶部居中。
        let nonIntersectingDictation = NSRect(x: 600, y: 120, width: 320, height: 64)
        XCTAssertEqual(
            VoiceCorrectionPromptPanelController.resolvedOrigin(
                for: size,
                in: visibleFrame,
                avoiding: nonIntersectingDictation
            ),
            normalOrigin
        )

        // 听写浮窗位于屏幕顶部（与 680..960 × 824..882 重叠）：自动下移到听写浮窗下方 10pt。
        let topDictation = NSRect(x: 620, y: 810, width: 320, height: 64)
        let avoidedOrigin = VoiceCorrectionPromptPanelController.resolvedOrigin(
            for: size,
            in: visibleFrame,
            avoiding: topDictation
        )
        XCTAssertEqual(avoidedOrigin.x, 680)
        XCTAssertEqual(avoidedOrigin.y, topDictation.minY - size.height - 10)
        XCTAssertFalse(NSRect(origin: avoidedOrigin, size: size).intersects(topDictation))

        // 极矮可视区且避让区域占满垂直空间：下方与上方都放不下时兜底贴近 minY。
        let shortFrame = NSRect(x: 0, y: 0, width: 600, height: 180)
        let fullHeightBlockingRect = NSRect(x: 150, y: 10, width: 300, height: 160)
        let fallbackOrigin = VoiceCorrectionPromptPanelController.resolvedOrigin(
            for: size,
            in: shortFrame,
            avoiding: fullHeightBlockingRect
        )
        XCTAssertEqual(fallbackOrigin.y, shortFrame.minY + 12)

        // 已展示的纠错提示遇到相交的听写浮窗时应实时下移，待听写浮窗消失后应自动回弹回顶部居中。
        let prompt = VoiceCorrectionPromptPanelController(isVoiceOverEnabled: { false })
        defer { prompt.hide() }
        prompt.show(
            message: "会话 → 绘画",
            anchorRect: anchor,
            autoConfirmAfterSeconds: nil,
            onConfirm: {},
            onCancel: {}
        )
        let initialFrame = prompt.testingSnapshot.panelFrame
        let farRect = NSRect(
            x: initialFrame.minX,
            y: initialFrame.minY - 300,
            width: 260,
            height: 50
        )
        prompt.repositionIfVisible(avoiding: farRect)
        XCTAssertEqual(prompt.testingSnapshot.panelFrame, initialFrame)

        let overlappingRect = NSRect(
            x: initialFrame.minX - 20,
            y: initialFrame.minY - 12,
            width: initialFrame.width + 40,
            height: 60
        )
        prompt.repositionIfVisible(avoiding: overlappingRect)
        let movedFrame = prompt.testingSnapshot.panelFrame
        XCTAssertLessThan(movedFrame.maxY, overlappingRect.minY)
        XCTAssertFalse(movedFrame.intersects(overlappingRect))

        // 听写浮窗隐藏（avoiding: nil）后应回弹到原顶部居中位置。
        prompt.repositionIfVisible(avoiding: nil)
        XCTAssertEqual(prompt.testingSnapshot.panelFrame, initialFrame)
    }

    func testRuntimeCorrectionPromptBindingHandlesConfirmCancelSecureInputAndHudHideSnapBack() {
        let suite = "fun.wwcn.inputmethod.RimeAI.tests.runtime-binding.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = RimeAISettingsStore(defaults: defaults)
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true

        var secureInput = false
        let tracker = VoicePostCommitEditTracker(
            settings: store,
            phraseRecorder: { _, _, _ in },
            keyboardPreferenceRecorder: { _, _, _ in },
            secureInputProvider: { secureInput }
        )
        defer { tracker.clearEphemeralData() }

        let promptPanel = VoiceCorrectionPromptPanelController(isVoiceOverEnabled: { false })
        let dictationPanel = VoiceDictationPanelController()
        defer {
            promptPanel.hide()
            dictationPanel.hide()
        }

        VoiceDictationRuntime.bindCorrectionPrompt(
            tracker: tracker,
            promptPanel: promptPanel,
            dictationPanel: dictationPanel,
            isSecureInput: { secureInput }
        )

        let bundle = "com.test.RuntimeBinding"
        func trigger(committed: String, replacement: String, pinyin: String, sessionID: String) {
            tracker.arm(
                anchor: VoicePostCommitAnchor(
                    committedText: committed,
                    bundleIdentifier: bundle,
                    appSessionID: sessionID
                ),
                client: nil,
                anchorRect: anchor
            )
            tracker.noteUncomposedBackspace(client: nil, bundleIdentifier: bundle)
            tracker.noteUncomposedBackspace(client: nil, bundleIdentifier: bundle)
            tracker.noteKeyboardCommit(
                text: replacement,
                pinyin: pinyin,
                client: nil,
                bundleIdentifier: bundle
            )
            tracker.settleNowIfMatching(
                client: nil,
                reason: .returnKey,
                bundleIdentifier: bundle
            )
        }

        // 1. 正常提议 → 展示悬浮提示；点击确认后写入词典并隐藏。
        trigger(committed: "打开会话", replacement: "绘画", pinyin: "huihua", sessionID: "bind-1")
        XCTAssertTrue(promptPanel.testingSnapshot.isVisible)
        XCTAssertEqual(promptPanel.testingSnapshot.message, "会话 → 绘画")

        // 显示听写浮窗后若位置与提示相交，隐藏听写浮窗应通过 onVisibleFrameChanged 触发回弹。
        let topFrameBeforeHud = promptPanel.testingSnapshot.panelFrame
        dictationPanel.updatePreview(
            stable: "听写中",
            partial: "",
            pendingConfirm: false,
            polishApplied: false,
            anchorRect: NSRect(
                x: topFrameBeforeHud.midX,
                y: topFrameBeforeHud.midY,
                width: 2,
                height: 20
            ),
            onConfirm: {},
            onCopy: {},
            onCancel: {}
        )
        dictationPanel.hide()
        XCTAssertEqual(promptPanel.testingSnapshot.panelFrame, topFrameBeforeHud)

        promptPanel.simulateConfirmClick()
        XCTAssertFalse(promptPanel.testingSnapshot.isVisible)
        XCTAssertEqual(store.voiceLearnedCorrections["会话"], "绘画")

        // 2. 再次提议后关闭学习资格 → revalidateLearningEligibility 自动撤下浮窗。
        trigger(committed: "想法子", replacement: "筏子", pinyin: "fazi", sessionID: "bind-2")
        XCTAssertTrue(promptPanel.testingSnapshot.isVisible)
        store.voiceAutoLearnCorrectionsEnabled = false
        tracker.revalidateLearningEligibility()
        XCTAssertFalse(promptPanel.testingSnapshot.isVisible)
        XCTAssertNil(store.voiceLearnedCorrections["法子"])

        // 3. 重新开启后，若展示瞬间处于安全输入 → fail-closed 不显示且清空提议。
        store.voiceAutoLearnCorrectionsEnabled = true
        let proposal = VoicePostCommitEditTracker.PendingCorrectionProposal(
            corrections: [VoiceLearnedCorrection(wrongText: "时间", correctedText: "事件", hotword: "事件")],
            bundleIdentifier: bundle,
            anchorRect: anchor
        )
        secureInput = true
        tracker.onCorrectionsProposed?(proposal)
        XCTAssertFalse(promptPanel.testingSnapshot.isVisible)
        XCTAssertNil(tracker.pendingProposal)
    }
}
