@preconcurrency import AVFoundation
import Foundation
import Observation
import UIKit

/// Reads Scout's answers aloud, for hands busy with gloves or someone who's hurt. It uses the phone's own voices, so
/// it works with no signal.
///
/// A question asked by voice is answered aloud, step by step as the answer is written: each step is read as soon as
/// the next one starts, so the first step is heard while the rest are still being written, instead of after a
/// silence as long as the whole answer. Any finished answer can be read again from its speaker button.
@MainActor @Observable
final class SpeechOutput: NSObject {
    static let shared = SpeechOutput()

    /// The answer being read, or waiting for more of it to be written.
    private(set) var reading: UUID?

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    /// How many of the answer's parts have been queued to speak.
    @ObservationIgnored private var queued = 0
    /// The last part queued; nil once it has been spoken.
    @ObservationIgnored private var lastPart: AVSpeechUtterance?
    /// The answer is still being written, so more may come after the last part.
    @ObservationIgnored private var waiting = false
    @ObservationIgnored private var audioActive = false

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func isReading(_ id: UUID) -> Bool { reading == id }

    /// The speaker button: reads a finished answer from the start, or stops it.
    func toggle(_ message: ChatMessage) {
        if reading == message.id { stop() } else { read(message) }
    }

    /// Reads a finished answer from the start.
    func read(_ message: ChatMessage) {
        stop()
        // The microphone has the audio session while they're asking.
        guard !VoiceInput.shared.isActive else { return }
        reading = message.id
        update(message, finished: true)
    }

    /// Reads the answer with this id aloud as it's written. Feed it each change with `update`.
    func follow(_ id: UUID) {
        stop()
        // VoiceOver already reads the screen; two voices at once would talk over each other.
        guard !UIAccessibility.isVoiceOverRunning else { return }
        reading = id
        waiting = true
    }

    /// The answer being read has more text, or has finished. Speaks the parts that are complete and not yet spoken.
    func update(_ message: ChatMessage, finished: Bool) {
        guard message.id == reading else { return }
        // The larger model gave up and Apple's model starts the answer over: so does reading.
        if message.text.isEmpty && queued > 0 {
            synthesizer.stopSpeaking(at: .immediate)
            queued = 0
            lastPart = nil
        }
        let parts = SpokenAnswer.parts(message.text, finished: finished)
        for part in parts.dropFirst(queued) { speak(part) }
        queued = max(queued, parts.count)
        waiting = !finished
        if finished && lastPart == nil { done() }
    }

    /// Stops reading right away: they tapped the mic or Stop, asked something else, or left the app.
    func stop() {
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        done()
    }

    // MARK: - Speaking

    private func speak(_ text: String) {
        startAudio()
        let part = AVSpeechUtterance(string: text)
        part.voice = Self.voice
        // A voice or speed chosen in Settings › Accessibility › Spoken Content wins.
        part.prefersAssistiveTechnologySettings = true
        part.postUtteranceDelay = 0.3  // a breath between steps
        lastPart = part
        synthesizer.speak(part)
    }

    /// The best voice on the phone for its language: an Enhanced or Premium one if it was downloaded in Settings,
    /// otherwise the built-in one. All of them run offline.
    private static let voice: AVSpeechSynthesisVoice? = {
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        let voices = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language == language && !$0.voiceTraits.contains(.isNoveltyVoice) }
        return voices.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: language)
    }()

    /// Voice input records with `.record`; reading needs playback. Each takes the session when it starts and lets
    /// it go when it ends, and reading is stopped before the microphone starts (ChatView.listen).
    private func startAudio() {
        guard !audioActive else { return }
        let session = AVAudioSession.sharedInstance()
        // Playback plays with the ring switch on silent: someone who asked by voice wants to hear the answer.
        try? session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? session.setActive(true)
        // Keep the screen from locking mid-answer, which would stop the reading.
        UIApplication.shared.isIdleTimerDisabled = true
        audioActive = true
    }

    private func done() {
        reading = nil
        waiting = false
        queued = 0
        lastPart = nil
        guard audioActive else { return }
        audioActive = false
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func spoke(_ part: ObjectIdentifier) {
        guard let lastPart, ObjectIdentifier(lastPart) == part else { return }
        self.lastPart = nil
        if !waiting { done() }
    }
}

extension SpeechOutput: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let part = ObjectIdentifier(utterance)
        Task { @MainActor in self.spoke(part) }
    }
}

/// An answer as it should sound: numbered steps read as "Step 1…", without citation markers, markdown, or the
/// options of a closing "Ask: … [A | B]" line (they're the chips on screen; the question itself is read).
enum SpokenAnswer {
    /// The parts to read, one per step, bullet, heading or paragraph. While the answer is still being written
    /// (`finished` false) the last part may be cut off mid-sentence, so it's left out until the next one starts.
    static func parts(_ text: String, finished: Bool) -> [String] {
        var blocks = AnswerBlock.parse(Clarify.split(text).text)
        if !finished, !blocks.isEmpty { blocks.removeLast() }
        return blocks.compactMap { block in
            let spoken = switch block {
            case let .step(n, t): "Step \(n). " + sentence(t)
            case let .bullet(t), let .heading(t), let .paragraph(t): sentence(t)
            }
            return spoken.isEmpty || spoken.hasSuffix(". ") ? nil : spoken
        }
    }

    /// The whole answer as one passage.
    static func text(_ text: String) -> String {
        parts(text, finished: true).joined(separator: " ")
    }

    /// Plain words, ending in punctuation so the voice pauses before the next part.
    static func sentence(_ s: String) -> String {
        var s = s
            .replacing(/\s*\[\d{1,2}(?:\s*,\s*\d{1,2})*\]/, with: "")      // citations: [1], [2, 3]
            .replacing(/\[([^\]]+)\]\([^)]*\)/) { String($0.1) }           // links: keep the words
            .replacing(/[*`#]/, with: "")                                  // bold, italics, code, headings
            .replacing(/(^|\s)_+|_+($|\s|[.,;:!?])/) { ($0.1 ?? "") + ($0.2 ?? "") }  // _italics_, but not snake_case
            .replacing(/\s+/, with: " ")
            .trimmingCharacters(in: .whitespaces)
        if let last = s.last, !".!?:;".contains(last) { s += "." }
        return s
    }
}
