import AVFoundation
import FluidAudio
import Speech

/// Apple's on-device recognizer (the Speech framework's SpeechAnalyzer with a SpeechTranscriber, macOS 26+), one more
/// voice for the hypothesis pick (#164, experimental). It asks for no speech-recognition permission, also from a
/// command-line binary; the en-US model is a system asset. SpeechTranscriber takes `AnalysisContext.contextualStrings`
/// but they change nothing (only DictationTranscriber, a weaker model, follows them), so terms go through the CTC
/// boost like Parakeet's: the words' audio times stand in for token timings.
@available(macOS 26, *)
enum AppleSpeech {
    private static func module() -> SpeechTranscriber {
        SpeechTranscriber(locale: Locale(identifier: "en-US"), transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    /// Downloads and installs the model when it isn't there yet.
    static func prepare() async throws {
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module()]) { try await request.downloadAndInstall() }
    }

    /// - Parameter samples: 16 kHz mono Float32.
    /// - Returns: The text, and each word with its run's audio time and confidence as a word-boundary token for
    ///   FluidAudio's rescorer.
    static func hear(_ samples: [Float]) async throws -> (text: String, timings: [TokenTiming]) {
        let module = module()
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]),
              let mono = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let input = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(samples.count)),
              let converter = AVAudioConverter(from: mono, to: format),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Double(samples.count) * format.sampleRate / 16_000) + 1024)
        else { throw SayError(description: "Apple speech: no audio format") }
        guard !samples.isEmpty else { return ("", []) }
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        input.frameLength = AVAudioFrameCount(samples.count)
        nonisolated(unsafe) var fed = false  // the block runs inside convert(to:error:), on this thread
        var error: NSError?
        converter.convert(to: buffer, error: &error) { _, status in
            status.pointee = fed ? .endOfStream : .haveData
            defer { fed = true }
            return fed ? nil : input
        }
        if let error { throw error }

        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        async let heard = { () async throws -> (String, [TokenTiming]) in
            var text = "", timings: [TokenTiming] = []
            for try await result in module.results where result.isFinal {
                text += String(result.text.characters)
                for run in result.text.runs {
                    guard let time = run.audioTimeRange else { continue }
                    for word in String(result.text[run.range].characters).split(whereSeparator: \.isWhitespace) {
                        timings.append(TokenTiming(token: " " + word, tokenId: 0, startTime: time.start.seconds, endTime: time.end.seconds,
                                                   confidence: Float(run.transcriptionConfidence ?? 1)))
                    }
                }
            }
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), timings)
        }()
        let (stream, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        feed.yield(AnalyzerInput(buffer: buffer))
        feed.finish()
        try await analyzer.start(inputSequence: stream)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        return try await heard
    }
}
