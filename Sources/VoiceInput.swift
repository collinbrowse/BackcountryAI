@preconcurrency import AVFoundation
import Foundation
import Observation
import Speech

/// Asks a question by voice: one tap, speak, and it sends when they stop talking. For gloved hands, or hands busy
/// with someone who's hurt.
///
/// It runs on the phone with Apple's on-device dictation model, so it works with no signal once that model is
/// downloaded. `prepare()` gets it while there is a connection; without it, voice input says so and the keyboard's
/// own microphone still works.
@MainActor @Observable
final class VoiceInput {
    enum State: Equatable {
        case idle
        /// Asking for the microphone, or downloading the dictation model.
        case starting(String)
        case listening
        /// Writing out the last words after they stopped talking.
        case finishing
        case unavailable(String)
    }

    static let shared = VoiceInput()

    private(set) var state: State = .idle
    /// What they've said so far, as it will be sent.
    var text: String { transcript.text }
    var isActive: Bool {
        switch state {
        case .starting, .listening, .finishing: true
        case .idle, .unavailable: false
        }
    }

    /// How long a pause ends the question.
    static let pause: Duration = .seconds(1.8)
    /// Nothing heard this long after starting: give up quietly.
    static let nothingHeard: Duration = .seconds(8)
    /// The longest question, so a forgotten microphone doesn't run on.
    static let longest: Duration = .seconds(45)

    private var transcript = Transcript()
    private var engine: AVAudioEngine?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var started = ContinuousClock.now
    private var onFinish: ((String) -> Void)?

    // MARK: - The dictation model

    private static func transcriber(for locale: Locale) -> DictationTranscriber {
        DictationTranscriber(locale: locale, contentHints: [.shortForm], transcriptionOptions: [.punctuation],
                             reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [])
    }

    private static func locale() async -> Locale? {
        await DictationTranscriber.supportedLocale(equivalentTo: .current)
    }

    /// Downloads the dictation model for this phone's language if it isn't here yet, so voice works offline later.
    /// Quietly does nothing offline or when the language isn't supported.
    static func prepare() async {
        guard NetworkMonitor.shared.isOnline, let locale = await locale() else { return }
        let modules = [transcriber(for: locale)]
        guard await AssetInventory.status(forModules: modules) != .installed else { return }
        try? await AssetInventory.assetInstallationRequest(supporting: modules)?.downloadAndInstall()
    }

    // MARK: - Listening

    /// Starts listening. `onFinish` gets what they said once they pause, or tap to stop; it isn't called if
    /// nothing was heard or they cancel.
    func start(onFinish: @escaping (String) -> Void) {
        guard !isActive else { return }
        self.onFinish = onFinish
        transcript = Transcript()
        state = .starting("Starting…")
        Task {
            do {
                try await begin()
            } catch let problem as Problem {
                teardown()
                state = .unavailable(problem.message)
            } catch {
                teardown()
                state = .unavailable("Voice input stopped (\(error.localizedDescription)). The keyboard's microphone still works.")
            }
        }
    }

    /// Stops listening and sends what was said.
    func stop() {
        guard state == .listening else { return }
        state = .finishing
        timer?.cancel()
        Task { await finish(send: true) }
    }

    /// Stops listening and sends nothing.
    func cancel() {
        guard isActive else { return }
        Task { await finish(send: false) }
    }

    func dismissProblem() {
        if case .unavailable = state { state = .idle }
    }

    private struct Problem: Error {
        let message: String
    }

    private func begin() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw Problem(message: "Microphone access is off. Turn it on in Settings › Apps › BackcountryAI.")
        }
        guard let locale = await Self.locale() else {
            throw Problem(message: "Voice input doesn't support this phone's language yet. The keyboard's microphone may.")
        }
        let transcriber = Self.transcriber(for: locale)
        if await AssetInventory.status(forModules: [transcriber]) != .installed {
            guard NetworkMonitor.shared.isOnline else {
                throw Problem(message: "Voice input needs a one-time download. Connect to the internet once, or use the keyboard's microphone.")
            }
            state = .starting("Downloading voice input…")
            try await AssetInventory.assetInstallationRequest(supporting: [transcriber])?.downloadAndInstall()
        }
        guard state != .idle else { return }  // cancelled while downloading

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let context = AnalysisContext()
        context.contextualStrings[.general] = Vocabulary.words
        try await analyzer.setContext(context)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw Problem(message: "Voice input couldn't start the microphone. The keyboard's microphone still works.")
        }
        try await analyzer.prepareToAnalyze(in: format)
        try await analyzer.start(inputSequence: stream)

        let engine = AVAudioEngine()
        let mic = engine.inputNode
        let micFormat = mic.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: micFormat, to: format) else {
            throw Problem(message: "Voice input couldn't start the microphone. The keyboard's microphone still works.")
        }
        mic.installTap(onBus: 0, bufferSize: 4096, format: micFormat,
                       block: Self.tap(converter: converter, to: format, into: input))
        engine.prepare()
        try engine.start()

        self.engine = engine
        self.analyzer = analyzer
        self.input = input
        results = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { return }
                    transcript.add(String(result.text.characters), final: result.isFinal)
                    if state == .listening { listenFor(Self.pause) }
                }
            } catch {}
        }
        started = .now
        state = .listening
        listenFor(Self.nothingHeard)
    }

    /// Ends the question after `wait` with nothing new, or at the longest a question may run.
    private func listenFor(_ wait: Duration) {
        timer?.cancel()
        let deadline = min(ContinuousClock.now + wait, started + Self.longest)
        timer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self, state == .listening else { return }
            if transcript.isEmpty { cancel() } else { stop() }
        }
    }

    private func finish(send: Bool) async {
        timer?.cancel()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        input?.finish()
        if send {
            // The last words are still being written out: let the model settle them.
            try? await analyzer?.finalizeAndFinishThroughEndOfInput()
            await results?.value
        } else {
            await analyzer?.cancelAndFinishNow()
        }
        let said = text
        teardown()
        state = .idle
        if send, !said.isEmpty { onFinish?(said) }
        onFinish = nil
    }

    private func teardown() {
        timer?.cancel()
        results?.cancel()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        input?.finish()
        engine = nil
        analyzer = nil
        input = nil
        results = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Runs on the audio thread, so it's built outside the main actor and touches nothing on it.
    /// Converts the microphone's audio to the format the dictation model reads (usually 16 kHz mono).
    private nonisolated static func tap(converter: AVAudioConverter, to format: AVAudioFormat,
                                        into input: AsyncStream<AnalyzerInput>.Continuation) -> AVAudioNodeTapBlock {
        { buffer, _ in
            let ratio = format.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
            guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
            nonisolated(unsafe) var given = false
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                if given {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                given = true
                inputStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, out.frameLength > 0 else { return }
            input.yield(AnalyzerInput(buffer: out))
        }
    }
}

/// The words heard so far. The dictation model sends a guess at the latest words, replaced as it hears more, and
/// then settles them; settled words never change.
struct Transcript: Equatable {
    private var settled = ""
    private var guess = ""

    mutating func add(_ words: String, final: Bool) {
        if final {
            settled = Self.join(settled, words)
            guess = ""
        } else {
            guess = words
        }
    }

    var text: String { Self.join(settled, guess).trimmingCharacters(in: .whitespacesAndNewlines) }
    var isEmpty: Bool { text.isEmpty }

    private static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespaces), b = b.trimmingCharacters(in: .whitespaces)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }
}

/// Words the dictation model should expect: field card topics and gear people name by brand, which it otherwise
/// hears as everyday words ("Kathryn be free" for a Katadyn BeFree).
enum Vocabulary {
    static let gear = [
        "Katadyn", "BeFree", "Sawyer Squeeze", "LifeStraw", "Platypus", "Steripen", "Aquamira", "Jetboil", "MSR",
        "PocketRocket", "WhisperLite", "isobutane", "Garmin inReach", "SPOT", "Zoleo", "PLB", "SAM splint",
        "QuikClot", "tourniquet", "CAT tourniquet", "moleskin", "Leukotape", "ibuprofen", "acetaminophen",
        "diphenhydramine", "Benadryl", "EpiPen", "epinephrine", "giardia", "hypothermia", "hyponatremia",
        "HAPE", "HACE", "Diamox", "acetazolamide", "avalanche beacon", "probe", "crampons", "ice axe",
        "Mylar", "bivy", "Gore-Tex", "Duraflame", "ferro rod", "paracord", "Prusik",
    ]

    static let words: [String] = {
        var seen = Set<String>()
        return (FieldCard.all.map(\.title) + gear).filter { seen.insert($0.lowercased()).inserted }
    }()
}
