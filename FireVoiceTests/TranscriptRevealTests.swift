import AppKit
import Testing

@testable import FireVoice

struct TranscriptRevealTests {
    @Test func newWordsFadeInWhileVisibleWordsStayVisible() {
        var reveal = TranscriptReveal()
        reveal.update("Пишем Swift", at: 0)
        reveal.update("Пишем Swift и тесты", at: 1)
        let opacity = reveal.words.map { $0.opacity(at: 1) }
        #expect(opacity == [1, 1, 0, 0])
        #expect(reveal.words[2].opacity(at: 1.08) > reveal.words[3].opacity(at: 1.08))
        #expect(reveal.words.allSatisfy { $0.opacity(at: 1.4) == 1 })
    }

    @Test func correctionsKeepTheTimingOfUnchangedAndGrowingWords() {
        var reveal = TranscriptReveal()
        reveal.update("Use Swif in коде", at: 0)
        let initialStart = reveal.words[1].start
        reveal.update("Use SwiftUI in коде", at: 0.05)
        #expect(reveal.words[1].start == initialStart)
        #expect(reveal.words[1].opacity(at: 0.1) > 0)
        let suffix = reveal.words.suffix(2).map(\.start)
        reveal.update("Use React Native in коде", at: 1)
        #expect(reveal.words.suffix(2).map(\.start) == suffix)
        #expect(reveal.words[1].opacity(at: 1) == 0)
        reveal.update("Use React", at: 2)
        #expect(reveal.words.map(\.text) == ["Use", "React"])
        #expect(reveal.words.allSatisfy { $0.opacity(at: 2) == 1 })
    }

    @Test func separateCorrectionsPreserveTheWordsBetweenThem() {
        var reveal = TranscriptReveal()
        reveal.update("На старте мы проверим один модуль", at: 0)
        reveal.update("На новом этапе мы проверим каждый модуль", at: 1)
        #expect(reveal.words[3].text == "мы")
        #expect(reveal.words[3].opacity(at: 1) == 1)
        #expect(reveal.words[4].opacity(at: 1) == 1)
    }

    @Test func wordRangesRespectOriginalWhitespaceUnicodeAndTechnicalTerms() {
        let text = "  👩🏽‍💻\tCI/CD\n  useEffect() Привет!"
        var reveal = TranscriptReveal()
        reveal.update(text, at: 0)
        #expect(
            reveal.words.map { (text as NSString).substring(with: $0.range) }
                == ["👩🏽‍💻", "CI/CD", "useEffect()", "Привет!"])
        reveal.update(" \n\t", at: 1)
        #expect(reveal.words.isEmpty)
    }

    @Test func longInterimResultsNeverBuildUpAPlaybackQueue() {
        var reveal = TranscriptReveal()
        reveal.update(Array(repeating: "слово", count: 300).joined(separator: " "), at: 8)
        #expect(reveal.words.count == 300)
        #expect(reveal.words.allSatisfy { $0.opacity(at: 8.4) == 1 })
    }

    @MainActor @Test func surfaceRevealsTextAndClearsAnimationForReducedMotion()
        async throws
    {
        let surface = TranscriptSurface(frame: .zero)
        let scroll = try #require(surface.subviews.compactMap { $0 as? NSScrollView }.first)
        let editor = try #require(scroll.documentView as? NSTextView)
        let layout = try #require(editor.layoutManager)
        func opacity(at index: Int) -> CGFloat {
            (layout.temporaryAttribute(
                .foregroundColor, atCharacterIndex: index,
                effectiveRange: nil) as? NSColor)?.alphaComponent ?? 1
        }
        surface.update(.livePreview("Swift"), limit: 280, reduceMotion: false)
        #expect(opacity(at: 0) == 0)
        let deadline = ContinuousClock.now + .seconds(2)
        while opacity(at: 0) < 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(16))
        }
        #expect(opacity(at: 0) == 1)
        surface.update(.livePreview("Swift и API"), limit: 280, reduceMotion: false)
        #expect(opacity(at: 0) == 1)
        #expect(opacity(at: 8) == 0)
        surface.update(.livePreview("Swift и API"), limit: 280, reduceMotion: true)
        #expect(opacity(at: 8) == 1)
        surface.clear()
        surface.update(.livePreview("Swift"), limit: 280, reduceMotion: false)
        #expect(opacity(at: 0) == 0)
        surface.clear()
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func capsuleTracksVoiceAndStopsMovingAfterRelease() async throws {
        let surface = TranscriptSurface(frame: .zero)
        defer { surface.clear() }
        let meter = MicrophoneMeter()
        let content = DictationContent.recording(meter)
        let size = surface.update(content, limit: 360, reduceMotion: false)
        #expect(size == NSSize(width: 62, height: 26))
        let indicator = try #require(
            surface.subviews.compactMap { $0 as? RecordingIndicator }.first)
        let scroll = try #require(surface.subviews.compactMap { $0 as? NSScrollView }.first)
        #expect(!indicator.isHidden && scroll.isHidden)
        let lastBar = try #require(indicator.layer?.sublayers?.last)
        let restingHeight = lastBar.bounds.height
        let observation = try #require(indicator.observation)
        meter.publish(meanSquare: 0.1)
        meter.finish()
        await observation.value
        #expect(lastBar.bounds.height > restingHeight)

        let processing = surface.update(.processing, limit: 360, reduceMotion: false)
        #expect(processing == size)
        #expect(scroll.isHidden && !indicator.isHidden)
        #expect(lastBar.bounds.height == restingHeight)
    }

    @MainActor @Test func previewUsesReadableTextWithReducedTransparency() throws {
        let surface = TranscriptSurface(frame: .zero)
        defer { surface.clear() }
        let reduced = surface.update(
            .livePreview("Swift"), limit: 360,
            reduceMotion: true, reduceTransparency: true)
        #expect(reduced.width < 62)
        let scroll = try #require(surface.subviews.compactMap { $0 as? NSScrollView }.first)
        #expect(!scroll.isHidden)
        let editor = try #require(scroll.documentView as? NSTextView)
        let font = try #require(
            editor.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(font.pointSize == 13)
        let backdrop = try #require(
            surface.layer?.sublayers?.compactMap { $0 as? CAGradientLayer }.first)
        let colors = try #require(backdrop.colors as? [CGColor])
        #expect(!colors.isEmpty && colors.allSatisfy { $0.alpha == 1 })
    }

    @Test func meterBoundsSilenceAndLoudSpeechAndKeepsOnlyTheLatestLevel() async {
        let meter = MicrophoneMeter()
        var iterator = meter.levels.makeAsyncIterator()
        meter.publish(meanSquare: 0)
        #expect(await iterator.next() == 0)
        meter.publish(meanSquare: 0.001)
        let speech = await iterator.next() ?? 0
        #expect(speech > 0 && speech < 1)
        meter.publish(meanSquare: 0)
        meter.publish(meanSquare: 1)
        #expect(await iterator.next() == 1)
        meter.finish()
        #expect(await iterator.next() == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func meterHearsTheFirstSoundAfterDigitalSilence() async {
        let meter = MicrophoneMeter()
        meter.publish(meanSquare: 0)
        #expect(!meter.hasSound)
        meter.publish(meanSquare: 0.000_001)
        #expect(meter.hasSound)
        // A late waiter still learns about sound that arrived before it started waiting.
        await meter.waitForSound()
    }

    @Test(.timeLimit(.minutes(1)))
    func waitingForSoundEndsWhenCaptureStopsInSilence() async {
        let meter = MicrophoneMeter()
        meter.publish(meanSquare: 0)
        meter.finish()
        await meter.waitForSound()
        #expect(!meter.hasSound)
    }

    @MainActor @Test func longTranscriptsWrapAndKeepTheLastLineVisible() throws {
        let surface = TranscriptSurface(frame: .zero)
        let short = surface.update(.livePreview("Привет"), limit: 280, reduceMotion: true)
        let phrase = Array(repeating: "Привет, SwiftUI и WebSocket.", count: 40).joined(
            separator: "\n")
        let long = surface.update(.livePreview(phrase), limit: 280, reduceMotion: true)
        let scroll = try #require(surface.subviews.compactMap { $0 as? NSScrollView }.first)
        let editor = try #require(scroll.documentView as? NSTextView)
        #expect(short.width < 100)
        #expect(short.height <= 27)
        #expect(long.width > short.width)
        #expect(long.height > short.height)
        #expect(editor.string == phrase)
        #expect(editor.bounds.height > scroll.contentView.bounds.height)
        #expect(abs(scroll.contentView.bounds.maxY - editor.bounds.maxY) <= 1)
        #expect(
            editor.layoutManager?.temporaryAttribute(
                .foregroundColor, atCharacterIndex: 0,
                effectiveRange: nil) == nil)
        surface.clear()
        #expect(editor.string.isEmpty)
    }
}
