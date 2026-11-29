import AppKit
import ApplicationServices
import Carbon
import XCTest
@testable import RimeAIInputMethod

/// 上屏后自动纠错观察器的隐私边界：通过辅助功能读取光标周边文本必须
/// 显式 opt-in（默认关闭），且仍受授权与安全输入约束。
@MainActor
final class VoicePostCommitEditTrackerTests: XCTestCase {
    private var suites: [String] = []
    private var trackedTrackers: [VoicePostCommitEditTracker] = []

    override func tearDown() {
        for tracker in trackedTrackers {
            tracker.clearEphemeralData()
        }
        trackedTrackers = []
        for suite in suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        suites = []
        super.tearDown()
    }

    private func makeStore() -> RimeAISettingsStore {
        let suite = "fun.wwcn.inputmethod.RimeAI.tests.ax.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return RimeAISettingsStore(defaults: defaults)
    }

    private func makeTracker(
        settings: RimeAISettingsStore,
        phraseRecorder: @escaping VoicePostCommitEditTracker.PhraseRecorder = { _, _, _ in },
        keyboardPreferenceRecorder: @escaping VoicePostCommitEditTracker.PhraseRecorder = { _, _, _ in },
        secureInputProvider: @escaping () -> Bool = { false }
    ) -> VoicePostCommitEditTracker {
        let tracker = VoicePostCommitEditTracker(
            settings: settings,
            phraseRecorder: phraseRecorder,
            keyboardPreferenceRecorder: keyboardPreferenceRecorder,
            secureInputProvider: secureInputProvider
        )
        trackedTrackers.append(tracker)
        return tracker
    }

    private func triggerVoiceCorrection(
        on tracker: VoicePostCommitEditTracker,
        committedText: String = "打开会话",
        backspaces: Int = 2,
        replacementText: String = "绘画",
        pinyin: String = "huihua",
        bundle: String = "com.test.Editor",
        sessionID: String,
        anchorRect: NSRect = .zero,
        settleReason: VoicePostCommitEditTracker.SettleReason = .returnKey
    ) {
        tracker.arm(
            anchor: VoicePostCommitAnchor(
                committedText: committedText,
                bundleIdentifier: bundle,
                appSessionID: sessionID
            ),
            client: nil,
            anchorRect: anchorRect
        )
        for _ in 0 ..< backspaces {
            tracker.noteUncomposedBackspace(client: nil, bundleIdentifier: bundle)
        }
        tracker.noteKeyboardCommit(
            text: replacementText,
            pinyin: pinyin,
            client: nil,
            bundleIdentifier: bundle
        )
        tracker.settleNowIfMatching(
            client: nil,
            reason: settleReason,
            bundleIdentifier: bundle
        )
    }

    // MARK: - Pure Gate

    func testAXFallbackRequiresOptInTrustAndNoSecureInput() {
        // 唯一放行的组合。
        XCTAssertTrue(VoicePostCommitEditTracker.axFallbackReadIsAllowed(
            optIn: true, isProcessTrusted: true, isSecureInput: false
        ))
        for optIn in [false, true] {
            for trusted in [false, true] {
                for secure in [false, true] {
                    let allowed = VoicePostCommitEditTracker.axFallbackReadIsAllowed(
                        optIn: optIn, isProcessTrusted: trusted, isSecureInput: secure
                    )
                    XCTAssertEqual(
                        allowed,
                        optIn && trusted && !secure,
                        "optIn=\(optIn) trusted=\(trusted) secure=\(secure)"
                    )
                }
            }
        }
    }

    // MARK: - Settings Defaults (contract shared with RimeAIInputCore)

    func testAXFallbackReadAndCloudHotwordsAreOptInAndDefaultOff() {
        let store = makeStore()

        XCTAssertFalse(store.voiceAXFallbackReadEnabled, "读取光标周边文本默认必须关闭")
        XCTAssertFalse(store.voiceCloudHotwordsEnabled, "向云端发送热词默认必须关闭")

        store.setVoiceAXFallbackReadEnabled(true)
        store.setVoiceCloudHotwordsEnabled(true)
        XCTAssertTrue(store.voiceAXFallbackReadEnabled)
        XCTAssertTrue(store.voiceCloudHotwordsEnabled)

        store.setVoiceAXFallbackReadEnabled(false)
        store.setVoiceCloudHotwordsEnabled(false)
        XCTAssertFalse(store.voiceAXFallbackReadEnabled)
        XCTAssertFalse(store.voiceCloudHotwordsEnabled)
    }

    // MARK: - Tracker Instance

    func testTrackerNeverUsesAXFallbackWhileOptedOut() {
        let tracker = VoicePostCommitEditTracker(settings: makeStore())

        XCTAssertFalse(tracker.isAXFallbackReadEnabled)
    }

    func testTrackerOptInStillRequiresAccessibilityTrust() {
        let store = makeStore()
        store.setVoiceAXFallbackReadEnabled(true)
        let tracker = VoicePostCommitEditTracker(settings: store)

        // 测试进程通常未被授予辅助功能权限：仅 opt-in 不足以放行。
        let trusted = AXIsProcessTrusted()
        XCTAssertEqual(
            tracker.isAXFallbackReadEnabled,
            trusted && !IsSecureEventInputEnabled()
        )
        if !trusted {
            XCTAssertFalse(tracker.isAXFallbackReadEnabled)
        }
    }

    func testTurningOptInOffImmediatelyClosesTheGate() {
        let store = makeStore()
        store.setVoiceAXFallbackReadEnabled(true)
        let tracker = VoicePostCommitEditTracker(settings: store)

        store.setVoiceAXFallbackReadEnabled(false)

        XCTAssertFalse(tracker.isAXFallbackReadEnabled)
    }

    func testClearEphemeralDataIsSafeWithoutAnActiveSession() {
        let tracker = VoicePostCommitEditTracker(settings: makeStore())

        tracker.clearEphemeralData()
        tracker.cancelForSecureInput()

        XCTAssertFalse(tracker.isAXFallbackReadEnabled)
    }

    // MARK: - Bidirectional Learning & Unified L1 Vocabulary

    func testKeyboardTrackingNeedsVoiceEnabledAndNeverTouchesVoiceDictionaries() {
        let store = makeStore()
        store.voiceEnabled = false
        let tracker = VoicePostCommitEditTracker(
            settings: store,
            phraseRecorder: { _, _, _ in
                XCTFail("keyboard tracking must not record voice phrases")
            },
            keyboardPreferenceRecorder: { _, _, _ in
                XCTFail("keyboard tracking must stay off while voice is disabled")
            }
        )

        // 语音未开启：不建锚点（调用方因此不会做任何客户端访问），也不学习。
        XCTAssertNil(
            tracker.makeKeyboardCommitAnchor(
                committedText: "时间",
                bundleIdentifier: "com.test.Editor",
                appSessionID: "sess-1"
            )
        )
        XCTAssertFalse(tracker.canLearn(for: "com.test.Editor"))
    }

    func testKeyboardReselectionOnlyRecordsAKeyboardPreference() {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        var voicePhrases: [(String, String, String)] = []
        var keyboardPreferences: [(String, String, String)] = []
        let tracker = makeTracker(
            settings: store,
            phraseRecorder: { text, pinyin, bundle in
                voicePhrases.append((text, pinyin, bundle))
            },
            keyboardPreferenceRecorder: { text, pinyin, bundle in
                keyboardPreferences.append((text, pinyin, bundle))
            }
        )
        var proposedCount = 0
        tracker.onCorrectionsProposed = { _ in
            proposedCount += 1
        }
        let bundle = "com.test.Editor"

        // 上屏首选 → 退格 → 改选同音词。
        tracker.armKeyboardCommit(
            anchor: VoicePostCommitAnchor(
                committedText: "时间",
                bundleIdentifier: bundle,
                appSessionID: "sess-1"
            )
        )
        // 其他应用里的退格与本会话无关。
        tracker.noteUncomposedBackspace(client: nil, bundleIdentifier: "com.other.App")
        XCTAssertFalse(tracker.hasPendingUserEdits)

        tracker.noteUncomposedBackspace(client: nil, bundleIdentifier: bundle)
        tracker.noteUncomposedBackspace(client: nil, bundleIdentifier: bundle)
        XCTAssertTrue(tracker.hasPendingUserEdits)

        tracker.noteKeyboardCommit(
            text: "事件",
            pinyin: "shijian",
            client: nil,
            bundleIdentifier: bundle
        )
        tracker.settleNowIfMatching(
            client: nil,
            reason: .returnKey,
            bundleIdentifier: bundle
        )

        // 偏好只进键盘短语库；语音纠错映射与热词列表保持原样。
        XCTAssertEqual(keyboardPreferences.count, 1)
        XCTAssertEqual(keyboardPreferences.first?.0, "事件")
        XCTAssertEqual(keyboardPreferences.first?.1, "shijian")
        XCTAssertEqual(keyboardPreferences.first?.2, bundle)
        XCTAssertTrue(voicePhrases.isEmpty)
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty)
        XCTAssertTrue(store.voiceCustomHotwords.isEmpty)
        XCTAssertFalse(tracker.hasPendingUserEdits)
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(proposedCount, 0)
    }

    func testContinuedTypingAfterKeyboardCommitLearnsNothing() {
        let store = makeStore()
        store.voiceEnabled = true
        var keyboardPreferences: [(String, String, String)] = []
        let tracker = VoicePostCommitEditTracker(
            settings: store,
            phraseRecorder: { _, _, _ in },
            keyboardPreferenceRecorder: { text, pinyin, bundle in
                keyboardPreferences.append((text, pinyin, bundle))
            }
        )
        let bundle = "com.test.Editor"

        // 上屏后继续正常输入（没有退格）：只换锚点，不产生任何学习。
        for committed in ["时间", "安排", "好了"] {
            tracker.armKeyboardCommit(
                anchor: VoicePostCommitAnchor(
                    committedText: committed,
                    bundleIdentifier: bundle,
                    appSessionID: "sess-1"
                )
            )
        }
        tracker.settleNowIfMatching(
            client: nil,
            reason: .returnKey,
            bundleIdentifier: bundle
        )

        XCTAssertTrue(keyboardPreferences.isEmpty)
    }

    func testUserCuratedHotwordsJoinTheReadModelWithoutDatabaseRows() {
        let entries = RimeAIPhraseBookService.makeHotwordEntries(
            ["雾凇拼音", "RimeAI", "Go语言", "x", " a "]
        )

        // 只在内存里参与候选与混输词表；不合规的词条被丢弃。
        XCTAssertEqual(entries.map(\.text), ["雾凇拼音", "RimeAI", "Go语言"])
        XCTAssertEqual(
            entries.map(\.pinyinKeys),
            ["wusongpinyin", "rimeai", "goyuyan"]
        )
        XCTAssertTrue(entries.allSatisfy { $0.domain == PhraseBookDomain.global })
        XCTAssertTrue(entries.allSatisfy(\.isProtected))

        let vocab = RimeAIPhraseBookService.buildEnglishVocabulary(
            entries: [],
            hotwordEntries: entries,
            lexiconEntries: [],
            limit: 64
        )
        XCTAssertEqual(vocab.orderedTokens, ["rimeai"])
        XCTAssertEqual(vocab.casedTokens["rimeai"], "RimeAI")
    }

    func testBuildEnglishVocabularyPreservesCasingAndEmbeddedTokens() {
        let entries = [
            PhraseBookEntry(
                id: "1",
                domain: "global",
                text: "rimeai",
                pinyinKeys: "rimeai",
                count: 10,
                firstSeenAt: Date(timeIntervalSince1970: 10),
                lastUsedAt: Date(timeIntervalSince1970: 10),
                source: .auto,
                isProtected: false
            ),
            PhraseBookEntry(
                id: "2",
                domain: "global",
                text: "RimeAI",
                pinyinKeys: "rimeai",
                count: 1,
                firstSeenAt: Date(timeIntervalSince1970: 20),
                lastUsedAt: Date(timeIntervalSince1970: 20),
                source: .user,
                isProtected: true
            ),
            PhraseBookEntry(
                id: "3",
                domain: "coding",
                text: "FastAPI接口",
                pinyinKeys: "fastapijiekou",
                count: 3,
                firstSeenAt: Date(timeIntervalSince1970: 30),
                lastUsedAt: Date(timeIntervalSince1970: 30),
                source: .auto,
                isProtected: false
            ),
        ]
        let lexiconEntries = [
            PhraseBookEntry(
                id: "4",
                domain: "coding",
                text: "GraphQL",
                pinyinKeys: "graphql",
                count: 5,
                firstSeenAt: Date(timeIntervalSince1970: 5),
                lastUsedAt: Date(timeIntervalSince1970: 5),
                source: .lexicon,
                isProtected: false
            ),
        ]

        let vocab = RimeAIPhraseBookService.buildEnglishVocabulary(
            entries: entries,
            lexiconEntries: lexiconEntries,
            limit: 64
        )

        XCTAssertEqual(Set(vocab.orderedTokens), ["rimeai", "fastapi", "graphql"])
        XCTAssertEqual(vocab.casedTokens["rimeai"], "RimeAI")
        XCTAssertEqual(vocab.casedTokens["fastapi"], "FastAPI")
        XCTAssertEqual(vocab.casedTokens["graphql"], "GraphQL")
    }

    func testVoiceCloudHotwordPolicyPrioritizesTranscriptMatchesWhenTruncating() {
        var hotwords = (1 ... 40).map { "无关词条\($0)" }
        hotwords.append("雾凇拼音")
        hotwords.append("FastAPI")

        let selected = VoiceCloudHotwordPolicy.cloudHotwords(
            isEnabled: true,
            activeHotwords: hotwords,
            transcript: "测试无松拼音和 fast api"
        )

        XCTAssertEqual(selected.count, 32)
        XCTAssertTrue(selected.contains("雾凇拼音"))
        XCTAssertTrue(selected.contains("FastAPI"))
    }

    // MARK: - Manual Confirmation Proposal Flow

    func testVoiceCorrectionDefersPersistenceUntilConfirmed() throws {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        var voicePhrases: [(String, String, String)] = []
        let tracker = makeTracker(
            settings: store,
            phraseRecorder: { text, pinyin, bundle in
                voicePhrases.append((text, pinyin, bundle))
            },
            keyboardPreferenceRecorder: { _, _, _ in
                XCTFail("voice correction should not write keyboard preference")
            }
        )
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        tracker.onCorrectionsProposed = { proposals.append($0) }

        let bundle = "com.test.Editor"
        let anchorRect = NSRect(x: 240, y: 360, width: 2, height: 20)
        triggerVoiceCorrection(
            on: tracker,
            bundle: bundle,
            sessionID: "sess-voice-1",
            anchorRect: anchorRect
        )

        // 结算后仅发出待确认提议，不得自动写入词典、热词或短语库。
        XCTAssertEqual(proposals.count, 1)
        let firstProposal = try XCTUnwrap(proposals.first)
        XCTAssertEqual(firstProposal.corrections.count, 1)
        XCTAssertEqual(firstProposal.corrections.first?.wrongText, "会话")
        XCTAssertEqual(firstProposal.corrections.first?.correctedText, "绘画")
        XCTAssertEqual(firstProposal.anchorRect, anchorRect)
        XCTAssertEqual(tracker.pendingProposal, firstProposal)
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty)
        XCTAssertTrue(store.voiceCustomHotwords.isEmpty)
        XCTAssertTrue(voicePhrases.isEmpty)

        // 后续继续输入产生新的观察会话，不得误清空尚未确认的提示。
        tracker.armKeyboardCommit(
            anchor: VoicePostCommitAnchor(
                committedText: "继续打字",
                bundleIdentifier: bundle,
                appSessionID: "sess-voice-1"
            )
        )
        XCTAssertEqual(tracker.pendingProposal, firstProposal)

        // 用户点击悬浮提示主体确认后才正式收录。
        let confirmed = tracker.confirmPendingProposal(firstProposal)
        XCTAssertEqual(confirmed.count, 1)
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(store.voiceLearnedCorrections["会话"], "绘画")
        XCTAssertEqual(store.voiceCustomHotwords.first, "绘画")
        XCTAssertEqual(voicePhrases.count, 1)
        XCTAssertEqual(voicePhrases.first?.0, "绘画")
        XCTAssertEqual(voicePhrases.first?.1, "huihua")
        XCTAssertEqual(voicePhrases.first?.2, bundle)
    }

    func testDebounceSettleProposesCorrectionAndUneditedWindowExpiryProposesNothing() throws {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        let tracker = makeTracker(settings: store)
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        tracker.onCorrectionsProposed = { proposals.append($0) }

        let bundle = "com.test.Editor"
        // 无编辑 + 窗口过期：不得凭空产生提议。
        tracker.arm(
            anchor: VoicePostCommitAnchor(
                committedText: "打开会话",
                bundleIdentifier: bundle,
                appSessionID: "sess-expiry-noop"
            ),
            client: nil,
            anchorRect: .zero
        )
        tracker.settleNowIfMatching(
            client: nil,
            reason: .windowExpired,
            bundleIdentifier: bundle
        )
        XCTAssertTrue(proposals.isEmpty)
        XCTAssertNil(tracker.pendingProposal)

        // 退格 + 改选后走 .debounce 结算：同样应生成待确认提议。
        triggerVoiceCorrection(
            on: tracker,
            bundle: bundle,
            sessionID: "sess-debounce-1",
            settleReason: .debounce
        )
        XCTAssertEqual(proposals.count, 1)
        let proposal = try XCTUnwrap(proposals.first)
        XCTAssertEqual(tracker.pendingProposal, proposal)
        XCTAssertEqual(proposal.corrections.first?.wrongText, "会话")
        XCTAssertEqual(proposal.corrections.first?.correctedText, "绘画")
    }

    func testCancelingVoiceCorrectionProposalLeavesDictionaryUntouched() throws {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        var voicePhrases: [(String, String, String)] = []
        let tracker = makeTracker(
            settings: store,
            phraseRecorder: { text, pinyin, bundle in
                voicePhrases.append((text, pinyin, bundle))
            }
        )
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        tracker.onCorrectionsProposed = { proposals.append($0) }

        triggerVoiceCorrection(on: tracker, sessionID: "sess-voice-2")

        let proposal = try XCTUnwrap(proposals.first)
        XCTAssertEqual(proposals.count, 1)
        tracker.cancelPendingProposal(proposal)

        XCTAssertNil(tracker.pendingProposal)
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty)
        XCTAssertTrue(store.voiceCustomHotwords.isEmpty)
        XCTAssertTrue(voicePhrases.isEmpty)
    }

    func testAlreadyRecordedCorrectionDoesNotRePromptAndSecureInputClearsPendingProposal() {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        let tracker = makeTracker(settings: store)
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        var clearedCount = 0
        tracker.onCorrectionsProposed = { proposals.append($0) }
        tracker.onPendingProposalCleared = { clearedCount += 1 }

        triggerVoiceCorrection(on: tracker, sessionID: "sess-voice-3")
        XCTAssertEqual(proposals.count, 1)

        // 进入安全输入必须 fail-closed 清空待确认提示。
        tracker.cancelForSecureInput()
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(clearedCount, 1)

        // 若该映射和热词已经存在，不应重复弹窗打扰用户。
        store.recordVoiceLearnedCorrection(
            wrong: "会话",
            corrected: "绘画",
            hotword: "绘画"
        )
        triggerVoiceCorrection(on: tracker, sessionID: "sess-voice-4")
        XCTAssertEqual(proposals.count, 1)
    }

    func testConfirmPendingProposalFailsClosedAndNotifiesClearedWhenSecureInputOrSettingsDisallow() throws {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        var secureInput = false
        let tracker = makeTracker(
            settings: store,
            secureInputProvider: { secureInput }
        )
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        var clearedCount = 0
        tracker.onCorrectionsProposed = { proposals.append($0) }
        tracker.onPendingProposalCleared = { clearedCount += 1 }

        // 1. 提议后切入安全输入：确认必须 fail-closed 返回空、不写入并触发 onPendingProposalCleared。
        triggerVoiceCorrection(on: tracker, sessionID: "sess-sec-confirm")
        let first = try XCTUnwrap(proposals.first)
        secureInput = true
        XCTAssertTrue(tracker.confirmPendingProposal(first).isEmpty)
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(clearedCount, 1)
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty)

        // 2. 提议后设置关闭（未走 revalidate 直接确认）：同样 fail-closed 并触发 onPendingProposalCleared。
        secureInput = false
        triggerVoiceCorrection(on: tracker, sessionID: "sess-disable-confirm")
        let second = try XCTUnwrap(proposals.last)
        store.voiceEnabled = false
        XCTAssertTrue(tracker.confirmPendingProposal(second).isEmpty)
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(clearedCount, 2)
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty)
    }

    func testRepeatedVoiceCorrectionRefreshesRecencyAndPhraseBookWithoutRePrompting() {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        store.recordVoiceLearnedCorrection(
            wrong: "会话",
            corrected: "绘画",
            hotword: "绘画"
        )
        store.recordVoiceLearnedCorrection(
            wrong: "法子",
            corrected: "筏子",
            hotword: "筏子"
        )
        XCTAssertEqual(store.voiceLearnedCorrectionsOrder, ["会话", "法子"])
        XCTAssertEqual(store.voiceCustomHotwords.first, "筏子")

        var voicePhrases: [(String, String, String)] = []
        let tracker = makeTracker(
            settings: store,
            phraseRecorder: { text, pinyin, bundle in
                voicePhrases.append((text, pinyin, bundle))
            }
        )
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        tracker.onCorrectionsProposed = { proposals.append($0) }

        let bundle = "com.test.Editor"
        triggerVoiceCorrection(on: tracker, bundle: bundle, sessionID: "sess-repeat-1")

        // 不重复弹窗，但仍静默刷新 LRU、热词置顶与短语库频次。
        XCTAssertTrue(proposals.isEmpty)
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(store.voiceLearnedCorrectionsOrder, ["法子", "会话"])
        XCTAssertEqual(store.voiceCustomHotwords.first, "绘画")
        XCTAssertEqual(voicePhrases.count, 1)
        XCTAssertEqual(voicePhrases.first?.0, "绘画")
        XCTAssertEqual(voicePhrases.first?.1, "huihua")
        XCTAssertEqual(voicePhrases.first?.2, bundle)
    }

    func testStaleProposalConfirmIsIgnoredAndCancelNotifiesCleared() throws {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        var voicePhrases: [(String, String, String)] = []
        let tracker = makeTracker(
            settings: store,
            phraseRecorder: { text, pinyin, bundle in
                voicePhrases.append((text, pinyin, bundle))
            }
        )
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        var clearedCount = 0
        tracker.onCorrectionsProposed = { proposals.append($0) }
        tracker.onPendingProposalCleared = { clearedCount += 1 }

        triggerVoiceCorrection(on: tracker, sessionID: "sess-stale-1")
        let first = try XCTUnwrap(proposals.first)
        XCTAssertEqual(proposals.count, 1)
        tracker.clearEphemeralData()
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(clearedCount, 1)

        // 清空后的过期提议不得再写入词典或短语库。
        let staleConfirmed = tracker.confirmPendingProposal(first)
        XCTAssertTrue(staleConfirmed.isEmpty)
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty)
        XCTAssertTrue(store.voiceCustomHotwords.isEmpty)
        XCTAssertTrue(voicePhrases.isEmpty)

        // 无参取消必须同步通知 UI 隐藏，且随后的过期确认不得落库。
        triggerVoiceCorrection(on: tracker, sessionID: "sess-stale-2")
        XCTAssertEqual(proposals.count, 2)
        let second = try XCTUnwrap(proposals.last)
        tracker.cancelPendingProposal()
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(clearedCount, 2)
        XCTAssertTrue(tracker.confirmPendingProposal(second).isEmpty)
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty)
        XCTAssertTrue(voicePhrases.isEmpty)
    }

    func testRevalidateLearningEligibilityClearsPendingProposalWhenSettingsDisallowLearning() throws {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        let tracker = makeTracker(settings: store)
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        var clearedCount = 0
        tracker.onCorrectionsProposed = { proposals.append($0) }
        tracker.onPendingProposalCleared = { clearedCount += 1 }

        triggerVoiceCorrection(on: tracker, sessionID: "sess-reval-1")
        let first = try XCTUnwrap(proposals.first)
        XCTAssertNotNil(tracker.pendingProposal)

        // 关闭语音总开关时复核应立即清空待确认提议并通知 UI 撤下。
        store.voiceEnabled = false
        tracker.revalidateLearningEligibility()
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(clearedCount, 1)
        XCTAssertTrue(tracker.confirmPendingProposal(first).isEmpty)

        // 重新打开后切到 strict 策略同样应清空。
        store.voiceEnabled = true
        triggerVoiceCorrection(on: tracker, sessionID: "sess-reval-2")
        let second = try XCTUnwrap(proposals.last)
        XCTAssertNotNil(tracker.pendingProposal)

        store.contextPolicy = .strict
        tracker.revalidateLearningEligibility()
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(clearedCount, 2)
        XCTAssertTrue(tracker.confirmPendingProposal(second).isEmpty)
    }

    func testSameBundleNewProposalMergesDeduplicatesAndUpdatesReCorrectedTarget() throws {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        var voicePhrases: [(String, String, String)] = []
        let tracker = makeTracker(
            settings: store,
            phraseRecorder: { text, pinyin, bundle in
                voicePhrases.append((text, pinyin, bundle))
            }
        )
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        tracker.onCorrectionsProposed = { proposals.append($0) }

        let bundle = "com.test.Editor"
        let anchor1 = NSRect(x: 200, y: 300, width: 2, height: 20)

        // 第一条纠错：会话 → 绘画。
        triggerVoiceCorrection(
            on: tracker,
            committedText: "打开会话",
            replacementText: "绘画",
            pinyin: "huihua",
            bundle: bundle,
            sessionID: "sess-merge-1",
            anchorRect: anchor1
        )
        XCTAssertEqual(proposals.count, 1)
        let firstProposal = try XCTUnwrap(proposals.first)

        // 5 秒内同应用产生第二条纠错：法子 → 筏子（锚点为 .zero 时保留原屏幕锚点）。
        triggerVoiceCorrection(
            on: tracker,
            committedText: "想法子",
            replacementText: "筏子",
            pinyin: "fazi",
            bundle: bundle,
            sessionID: "sess-merge-2"
        )

        XCTAssertEqual(proposals.count, 2)
        let merged = try XCTUnwrap(proposals.last)
        XCTAssertEqual(tracker.pendingProposal, merged)
        XCTAssertEqual(merged.anchorRect, anchor1)
        XCTAssertEqual(merged.corrections.map(\.wrongText), ["会话", "法子"])
        XCTAssertEqual(merged.corrections.map(\.correctedText), ["绘画", "筏子"])

        // 再次修正同一错词为新目标（会话 → 汇话）：按 wrongText 原位更新而不是堆叠。
        triggerVoiceCorrection(
            on: tracker,
            committedText: "打开会话",
            replacementText: "汇话",
            pinyin: "huihua",
            bundle: bundle,
            sessionID: "sess-merge-3"
        )
        XCTAssertEqual(proposals.count, 3)
        let updated = try XCTUnwrap(proposals.last)
        XCTAssertEqual(updated.corrections.map(\.wrongText), ["会话", "法子"])
        XCTAssertEqual(updated.corrections.map(\.correctedText), ["汇话", "筏子"])

        // 合并前的旧提议已过期，确认应被忽略。
        XCTAssertTrue(tracker.confirmPendingProposal(firstProposal).isEmpty)
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty)

        // 确认合并后的提议应同时写入两条纠错、热词与短语库。
        let confirmed = tracker.confirmPendingProposal(updated)
        XCTAssertEqual(confirmed.count, 2)
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(store.voiceLearnedCorrections["会话"], "汇话")
        XCTAssertEqual(store.voiceLearnedCorrections["法子"], "筏子")
        XCTAssertEqual(voicePhrases.count, 2)
    }

    func testCrossBundleNewProposalQueuesWithoutTruncatingPreviousConsentWindow() throws {
        let store = makeStore()
        store.voiceEnabled = true
        store.voiceAutoLearnCorrectionsEnabled = true
        var voicePhrases: [(String, String, String)] = []
        let tracker = makeTracker(
            settings: store,
            phraseRecorder: { text, pinyin, bundle in
                voicePhrases.append((text, pinyin, bundle))
            }
        )
        var proposals: [VoicePostCommitEditTracker.PendingCorrectionProposal] = []
        var clearedCount = 0
        tracker.onCorrectionsProposed = { proposals.append($0) }
        tracker.onPendingProposalCleared = { clearedCount += 1 }

        let appA = "com.test.AppA"
        let appB = "com.test.AppB"

        // App A 产生待确认提议：会话 → 绘画。
        triggerVoiceCorrection(
            on: tracker,
            committedText: "打开会话",
            replacementText: "绘画",
            pinyin: "huihua",
            bundle: appA,
            sessionID: "sess-cross-1"
        )
        XCTAssertEqual(proposals.count, 1)
        let proposalA = try XCTUnwrap(proposals.first)
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty)

        // App B 在 App A 的 5 秒窗口内产生新纠错：法子 → 筏子。
        // 不得提前落盘 App A，而是保留 App A 窗口并将 App B 排队。
        triggerVoiceCorrection(
            on: tracker,
            committedText: "想法子",
            replacementText: "筏子",
            pinyin: "fazi",
            bundle: appB,
            sessionID: "sess-cross-2"
        )
        XCTAssertTrue(store.voiceLearnedCorrections.isEmpty, "跨应用新提议不得压缩旧提议的 5 秒可取消窗口")
        XCTAssertEqual(tracker.pendingProposal, proposalA)
        XCTAssertEqual(proposals.count, 1)

        // 此时再切回 App A 并修正与队列中 App B 相同的词条，确认 App A 后自动晋升 App B。
        let confirmedA = tracker.confirmPendingProposal(proposalA)
        XCTAssertEqual(confirmedA.count, 1)
        XCTAssertEqual(store.voiceLearnedCorrections["会话"], "绘画")
        XCTAssertEqual(voicePhrases.count, 1)
        XCTAssertEqual(voicePhrases.first?.2, appA)
        XCTAssertEqual(proposals.count, 2)
        let proposalB = try XCTUnwrap(proposals.last)
        XCTAssertEqual(tracker.pendingProposal, proposalB)
        XCTAssertEqual(proposalB.bundleIdentifier, appB)
        XCTAssertEqual(proposalB.corrections.map(\.wrongText), ["法子"])

        // 在 App B 仍待确认时，App A 再次产生相同词条（法子 → 筏子）入队；
        // 确认 App B 后，队中重复的 App A 提议在晋升时被过滤为静默刷新，不二次弹窗。
        triggerVoiceCorrection(
            on: tracker,
            committedText: "想法子",
            replacementText: "筏子",
            pinyin: "fazi",
            bundle: appA,
            sessionID: "sess-cross-3"
        )
        let confirmedB = tracker.confirmPendingProposal(proposalB)
        XCTAssertEqual(confirmedB.count, 1)
        XCTAssertEqual(store.voiceLearnedCorrections["法子"], "筏子")
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(proposals.count, 2)
        XCTAssertEqual(clearedCount, 0)
        XCTAssertEqual(voicePhrases.count, 3)
        XCTAssertEqual(voicePhrases[1].2, appB)
        XCTAssertEqual(voicePhrases[2].2, appA)

        // 若用户点击 × 取消当前提议，排队中的跨应用提议应立即接续展示且不写入被取消项。
        triggerVoiceCorrection(
            on: tracker,
            committedText: "看时间",
            replacementText: "事件",
            pinyin: "shijian",
            bundle: appA,
            sessionID: "sess-cross-cancel-1"
        )
        let pendingCancelA = try XCTUnwrap(tracker.pendingProposal)
        triggerVoiceCorrection(
            on: tracker,
            committedText: "做实验",
            replacementText: "试验",
            pinyin: "shiyan",
            bundle: appB,
            sessionID: "sess-cross-cancel-2"
        )
        tracker.cancelPendingProposal(pendingCancelA)
        XCTAssertNil(store.voiceLearnedCorrections["时间"])
        XCTAssertEqual(tracker.pendingProposal?.bundleIdentifier, appB)
        XCTAssertEqual(tracker.pendingProposal?.corrections.map(\.wrongText), ["实验"])
        XCTAssertEqual(clearedCount, 0)

        // 取消最后一条排队提议后才通知 UI 隐藏。
        let pendingCancelB = try XCTUnwrap(tracker.pendingProposal)
        tracker.cancelPendingProposal(pendingCancelB)
        XCTAssertNil(tracker.pendingProposal)
        XCTAssertEqual(clearedCount, 1)
    }
}
