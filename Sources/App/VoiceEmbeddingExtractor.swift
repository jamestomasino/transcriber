import AVFoundation
import CSherpa
import Darwin
import SoundAnalysis

#if canImport(TranscriberCore)
import TranscriberCore
#endif

/// Uses the speaker model already verified by SpeakerAssets. The C extractor
/// consumes bounded arrays of samples without creating more files.
final class VoiceEmbeddingExtractor {
    private typealias Create = @convention(c) (UnsafePointer<SherpaSpeakerEmbeddingConfig>) -> OpaquePointer?
    private typealias Destroy = @convention(c) (OpaquePointer) -> Void
    private typealias Query = @convention(c) (OpaquePointer) -> Int32
    private typealias OpenStream = @convention(c) (OpaquePointer) -> OpaquePointer?
    private typealias Feed = @convention(c) (OpaquePointer, Int32, UnsafePointer<Float>, Int32) -> Void
    private typealias Ready = @convention(c) (OpaquePointer, OpaquePointer) -> Int32
    private typealias Compute = @convention(c) (OpaquePointer, OpaquePointer) -> UnsafePointer<Float>?
    private typealias Release = @convention(c) (UnsafePointer<Float>) -> Void

    private let library: UnsafeMutableRawPointer
    private let extractor: OpaquePointer
    private let destroy: Destroy
    private let openStream: OpenStream
    private let closeStream: Destroy
    private let feed: Feed
    private let finish: Destroy
    private let ready: Ready
    private let compute: Compute
    private let release: Release

    init(libraryURL: URL, model: URL) throws {
        guard let library = dlopen(libraryURL.path, RTLD_NOW | RTLD_LOCAL) else {
            throw LocalInferenceError("Could not load voice recognition tools.")
        }
        var keep = false
        defer { if !keep { dlclose(library) } }
        func bind<T>(_ name: String, _: T.Type) throws -> T {
            guard let symbol = dlsym(library, name) else {
                throw LocalInferenceError("The voice recognition tools are missing an embedding function.")
            }
            return unsafeBitCast(symbol, to: T.self)
        }
        let create = try bind("SherpaOnnxCreateSpeakerEmbeddingExtractor", Create.self)
        let destroy = try bind("SherpaOnnxDestroySpeakerEmbeddingExtractor", Destroy.self)
        let dimension = try bind("SherpaOnnxSpeakerEmbeddingExtractorDim", Query.self)
        openStream = try bind("SherpaOnnxSpeakerEmbeddingExtractorCreateStream", OpenStream.self)
        closeStream = try bind("SherpaOnnxDestroyOnlineStream", Destroy.self)
        feed = try bind("SherpaOnnxOnlineStreamAcceptWaveform", Feed.self)
        finish = try bind("SherpaOnnxOnlineStreamInputFinished", Destroy.self)
        ready = try bind("SherpaOnnxSpeakerEmbeddingExtractorIsReady", Ready.self)
        compute = try bind("SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding", Compute.self)
        release = try bind("SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding", Release.self)
        guard let extractor = model.path.withCString({ modelPath in
            "cpu".withCString { provider in
                var config = SherpaSpeakerEmbeddingConfig(model: modelPath, num_threads: 2, debug: 0, provider: provider)
                return create(&config)
            }
        }) else { throw LocalInferenceError("Could not open the voice embedding model.") }
        guard dimension(extractor) == 192 else {
            destroy(extractor)
            throw LocalInferenceError("The voice embedding model returned an unexpected dimension.")
        }
        self.library = library
        self.extractor = extractor
        self.destroy = destroy
        keep = true
    }

    deinit {
        destroy(extractor)
        dlclose(library)
    }

    func embedding(for samples: [Float]) -> VoiceEmbedding? {
        guard !samples.isEmpty, let stream = openStream(extractor) else { return nil }
        defer { closeStream(stream) }
        samples.withUnsafeBufferPointer { buffer in
            if let start = buffer.baseAddress { feed(stream, 16_000, start, Int32(buffer.count)) }
        }
        finish(stream)
        guard ready(extractor, stream) != 0, let vector = compute(extractor, stream) else { return nil }
        defer { release(vector) }
        return VoiceEmbedding(model: SpeakerModelCatalog.embedding.id + "-" + (SpeakerModelCatalog.embedding.sha256 ?? ""),
                              values: Array(UnsafeBufferPointer(start: vector, count: 192)))
    }
}

enum MeetingVoiceEvidence {
    private static let sampleRate = 16_000
    private static let maximumSeconds: Double = 10

    static func extract(wave: URL, turns: [SpeakerTurn], segments: [TranscriptSegment], library: URL,
                        model: URL) throws -> [VoiceEvidence] {
        let file = try AVAudioFile(forReading: wave)
        let extractor = try VoiceEmbeddingExtractor(libraryURL: library, model: model)
        let byVoice = Dictionary(grouping: segments.filter {
            $0.speaker != SpeakerAlignment.unknownSpeaker && $0.endOffset > $0.startOffset && !$0.text.isEmpty
        }, by: \.speaker)

        // Match the index assignment used by SpeakerAlignment, which follows
        // the first turn for each native cluster.
        var ids: [Int: Int] = [:]
        for turn in turns.sorted(by: { $0.start == $1.start ? $0.speaker < $1.speaker : $0.start < $1.start })
            where ids[turn.speaker] == nil {
            ids[turn.speaker] = ids.count + 1
        }
        let byCluster = Dictionary(grouping: turns, by: \.speaker)
        var result: [VoiceEvidence] = []
        var remainingClips = 24
        for (cluster, number) in ids.sorted(by: { $0.value < $1.value }).prefix(12) {
            try Task.checkCancellation()
            let label = "Speaker \(number)"
            guard let speech = byVoice[label]?.sorted(by: { $0.startOffset < $1.startOffset }) else { continue }
            let choices = (byCluster[cluster] ?? []).filter { $0.end - $0.start >= 2 }
                .sorted { $0.end - $0.start > $1.end - $1.start }
            var clean: [VoiceEmbedding] = []
            var probe: VoiceEmbedding?
            var usedWindows: [Range<Double>] = []
            for turn in choices.prefix(5) {
                try Task.checkCancellation()
                let lower = max(0, turn.start)
                let upper = min(turn.end, lower + maximumSeconds, Double(file.length) / Double(sampleRate))
                guard remainingClips > 0 else { break }
                guard lower.isFinite, upper.isFinite, lower < upper, !usedWindows.contains(where: { $0.overlaps(lower..<upper) }) else { continue }
                let overlapsAnotherVoice = turns.contains {
                    $0.speaker != cluster && min(upper, $0.end) - max(lower, $0.start) > 0.10
                }
                // Transcript timing is corroborating evidence of speech. Merge
                // overlapping timestamps so duplicate ASR sections count once.
                var covered: Double = 0
                var previousEnd = lower
                for segment in speech {
                    let start = max(previousEnd, segment.startOffset)
                    let end = min(upper, segment.endOffset)
                    if end > start { covered += end - start; previousEnd = end }
                }
                guard covered >= 1.5 else { continue }
                remainingClips -= 1
                file.framePosition = min(file.length, AVAudioFramePosition(lower * Double(sampleRate)))
                let samples = try WhisperAudio.readSection(file, seconds: upper - lower)
                let eligible = !overlapsAnotherVoice && covered >= 5 && isClear(speech: samples)
                    && SpeechContentCheck.allowsLearning(samples)
                guard eligible || probe == nil else { continue }
                guard let embedding = extractor.embedding(for: samples) else { continue }
                usedWindows.append(lower..<upper)
                if eligible { clean.append(embedding) } else { probe = embedding }
                if clean.count == 3 { break }
            }
            if !clean.isEmpty || probe != nil {
                result.append(VoiceEvidence(speaker: label, clean: clean, tentative: probe))
            }
        }
        return result
    }

    /// Signal checks complement diarization, content classification and ASR timing.
    static func isClear(speech samples: [Float]) -> Bool {
        let window = sampleRate / 20
        guard samples.count >= 5 * sampleRate else { return false }
        var energies: [Float] = []
        var clipped = 0
        for offset in stride(from: 0, to: samples.count - window + 1, by: window) {
            var sum: Float = 0
            for value in samples[offset..<(offset + window)] {
                guard value.isFinite else { return false }
                if abs(value) >= 0.995 { clipped += 1 }
                sum += value * value
            }
            energies.append((sum / Float(window)).squareRoot())
        }
        energies.sort()
        let floor = energies[energies.count / 10]
        let signal = energies[energies.count * 3 / 4]
        let active = energies.count { $0 > max(0.005, floor * 2.5) }
        return clipped <= samples.count / 1_000 && signal >= max(0.01, floor * 4) && active >= 100
    }
}

/// A local speech check. Fail closed for learning if sound classification
/// fails, gives no reliable speech result, or detects music or singing.
private final class SpeechContentCheck: NSObject, SNResultsObserving, @unchecked Sendable {
    private let lock = NSLock()
    private let completed = DispatchSemaphore(value: 0)
    private var heardSpeech = false
    private var heardMusic = false
    private var failed = false

    static func allowsLearning(_ samples: [Float]) -> Bool {
        guard !Task.isCancelled,
              let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0],
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return false }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input in
            if let start = input.baseAddress { channel.update(from: start, count: input.count) }
        }
        let analyzer = SNAudioStreamAnalyzer(format: format)
        let observer = SpeechContentCheck()
        do { try analyzer.add(request, withObserver: observer) } catch { return false }
        analyzer.analyze(buffer, atAudioFramePosition: 0)
        analyzer.completeAnalysis()
        let deadline = DispatchTime.now() + .seconds(3)
        while !Task.isCancelled {
            if observer.completed.wait(timeout: min(deadline, .now() + .milliseconds(100))) == .success {
                return observer.result
            }
            if DispatchTime.now() >= deadline { break }
        }
        analyzer.removeAllRequests()
        return false
    }

    private var result: Bool {
        lock.lock()
        defer { lock.unlock() }
        return heardSpeech && !heardMusic && !failed
    }

    func request(_ request: any SNRequest, didProduce response: any SNResult) {
        guard let sounds = response as? SNClassificationResult else { return }
        lock.lock()
        defer { lock.unlock() }
        for sound in sounds.classifications {
            let name = sound.identifier
            if name == "speech" && sound.confidence >= 0.55 { heardSpeech = true }
            if (name.contains("music") || name.contains("singing") || name.contains("choir")) && sound.confidence >= 0.25 {
                heardMusic = true
            }
        }
    }

    func request(_ request: any SNRequest, didFailWithError error: any Error) {
        lock.lock()
        failed = true
        lock.unlock()
        completed.signal()
    }

    func requestDidComplete(_ request: any SNRequest) { completed.signal() }
}
