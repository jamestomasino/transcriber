import Foundation

#if canImport(TranscriberCore)
import TranscriberCore
#endif

// Lightweight assertion harness. Compiles the Core sources + this file into a
// single executable (no XCTest runner needed), so `swiftc ... && ./tests` works
// without SwiftPM or Xcode.
//
// NOTE: top-level code is a single scope, so every local must be uniquely
// named across the whole file (same convention as the base repo's tests).

private var passed = 0
private var failed = 0
private var currentSection = ""

private func section(_ name: String) {
    currentSection = name
    print("\n\(name)")
}

private func check(_ cond: Bool, _ label: String, _ file: String = #file, _ line: Int = #line) {
    if cond {
        passed += 1
        print("  ✓ \(label)")
    } else {
        failed += 1
        print("  ✗ FAIL: \(label)  (\(file.split(separator: "/").last!.description):\(line))")
    }
}

// Every view-model test gets an isolated recordings root, including tests
// that reset an override. A nil override would sweep the user's real files.
let suiteRoot = FileManager.default.temporaryDirectory.appendingPathComponent("transcriber-suite-\(UUID().uuidString)")
let suiteRecordings = suiteRoot.appendingPathComponent("recordings")
RecordingsDirectory.baseDirectory = { suiteRecordings }

// A clock we can advance by hand so assertions are exact (no sleeps).
// Thread-safe (lock-guarded) so it satisfies `Clock: Sendable`.
final class ManualClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var instant: Date
    init(instant: Date) { self.instant = instant }
    func now() -> Date { lock.withLock { self.instant } }
    func advance(_ s: TimeInterval) { lock.withLock { self.instant = self.instant.addingTimeInterval(s) } }
}

let t0 = Date(timeIntervalSince1970: 0)
var clock = ManualClock(instant: t0)
var engine = MeetingEngine(clock: clock)

func reset() {
    clock = ManualClock(instant: t0)
    engine = MeetingEngine(clock: clock)
}

// A `MeetingProcessor` for tests: returns a fixed result and (optionally) lets
// the test observe that the pipeline ran. Lets us assert the VM drives the
// pipeline + retention without any real transcription.
final class FakeProcessor: MeetingProcessor, @unchecked Sendable {
    let result: ProcessedResult
    var shouldThrow: Error?
    let onRun: ((Meeting) -> Void)?
    private let lock = NSLock()
    private var _runs = 0
    var runs: Int { lock.lock(); defer { lock.unlock() }; return _runs }

    init(
        result: ProcessedResult = ProcessedResult(
            segments: [
                TranscriptSegment(speaker: "Speaker 1", text: "hello", startOffset: 0, endOffset: 1),
                TranscriptSegment(speaker: "Speaker 2", text: "world", startOffset: 2, endOffset: 3),
            ],
            summary: MeetingSummary(overall: "A test summary.", keyPoints: ["kp1"])
        ),
        shouldThrow: Error? = nil,
        onRun: ((Meeting) -> Void)? = nil
    ) {
        self.result = result
        self.shouldThrow = shouldThrow
        self.onRun = onRun
    }

    func process(meeting: Meeting, audio: CapturedAudio, report: @Sendable (ProcessingProgress) -> Void) async throws -> ProcessedResult {
        lock.lock(); _runs += 1; lock.unlock()
        onRun?(meeting)
        if let e = shouldThrow { throw e }
        report(ProcessingProgress(stage: .summarizing, fraction: 1))
        return result
    }
}

// MARK: - Start / stop
section("start/stop")
reset()
let startMeet = engine.start(title: "All Hands")
check(engine.all.count == 1, "start creates one meeting")
check(startMeet.status == .recording, "new meeting is recording")
check(engine.active?.id == startMeet.id, "active points at the new meeting")

clock.advance(120)
engine.stop(id: startMeet.id)
let afterStop = engine.meeting(id: startMeet.id)!
check(afterStop.status == .processing, "stop moves meeting to processing")
check(afterStop.stoppedAt == clock.now(), "stoppedAt set to the clock")
check(afterStop.duration == 120, "duration is 120s")
check(engine.active == nil, "no active meeting after stop")

// MARK: - Only one active
section("single-active invariant")
reset()
let firstMeet = engine.start(title: "A")
clock.advance(10)
let secondMeet = engine.start(title: "B")
check(engine.all.count == 2, "two meetings exist")
check(engine.active?.id == secondMeet.id, "second start is the active one")
check(engine.meeting(id: firstMeet.id)!.status == .processing, "first meeting was stopped")
check(engine.meeting(id: firstMeet.id)!.duration == 10, "first meeting recorded 10s")

// MARK: - Title defaulting
section("title defaulting")
reset()
let blankTitle = engine.start(title: "   ")
check(!blankTitle.title.isEmpty, "blank title is replaced")
let nilTitle = engine.start(title: nil)
check(!nilTitle.title.isEmpty, "nil title is replaced")

// MARK: - Summarize clears transcript
section("summarize")
reset()
let sumMeet = engine.start(title: "1:1")
clock.advance(300)
engine.stop(id: sumMeet.id)
engine.markSummarized(
    id: sumMeet.id,
    summary: MeetingSummary(overall: "Discussed roadmap.", keyPoints: ["Ship v1"], decisions: ["Go"], actionItems: ["Write docs"]),
    speakerCount: 2
)
let sumResult = engine.meeting(id: sumMeet.id)!
check(sumResult.status == .summarized, "meeting is summarized")
check(sumResult.summary?.overall == "Discussed roadmap.", "summary stored")
check(sumResult.transcript.isEmpty, "transcript cleared after summary")
check(sumResult.speakerCount == 2, "speaker count recorded")

// MARK: - Fail + retry
section("fail/retry")
reset()
let failMeet = engine.start(title: "Sync")
engine.stop(id: failMeet.id)
engine.fail(id: failMeet.id)
check(engine.meeting(id: failMeet.id)!.status == .failed, "failed")
engine.retry(id: failMeet.id)
check(engine.meeting(id: failMeet.id)!.status == .processing, "retry back to processing")

// MARK: - Search
section("search")
reset()
let searchA = engine.start(title: "Design Review")
let searchB = engine.start(title: "Q3 Planning")
clock.advance(60)
engine.stop(id: searchB.id)
engine.markSummarized(id: searchB.id, summary: MeetingSummary(overall: "Planned the quarter."), speakerCount: 1)
check(engine.search("design").map { $0.id } == [searchA.id], "search by title")
check(engine.search("quarter").map { $0.id } == [searchB.id], "search by summary text")
check(engine.search("zzz").isEmpty, "no match returns empty")
check(engine.search("").count == 2, "empty query returns all")

// MARK: - Recent ordering
section("recent ordering")
reset()
let recentOld = engine.start(title: "Old")
clock.advance(60)
engine.stop(id: recentOld.id)
let recentNew = engine.start(title: "New")
check(engine.recent.first?.id == recentNew.id, "active pinned to top")
clock.advance(30)
engine.stop(id: recentNew.id)
check(engine.recent.first?.id == recentNew.id, "most recent first when none active")

// MARK: - Delete
section("delete")
reset()
let delMeet = engine.start(title: "Toss")
check(engine.delete(id: delMeet.id) == true, "delete returns true")
check(engine.all.isEmpty, "meeting removed")
check(engine.delete(id: delMeet.id) == false, "delete of missing returns false")

// MARK: - Codable round-trip (forward-compatible decoding)
section("codable")
reset()
let codeMeet = engine.start(title: "Encode me")
engine.stop(id: codeMeet.id)
let codeData = try! JSONEncoder().encode(engine.meeting(id: codeMeet.id)!)
let codeBack = try! JSONDecoder().decode(Meeting.self, from: codeData)
check(codeBack == engine.meeting(id: codeMeet.id), "meeting round-trips through Codable")

// MARK: - Phase 1: fake capture writes valid audio
section("capture: fake writes readable audio")
import AVFoundation
let capDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("transcriber-test-\(UUID().uuidString)", isDirectory: true)
do {
    try FileManager.default.createDirectory(at: capDir, withIntermediateDirectories: true)
    let cap = RecordingAudioCapture(directory: capDir)
    let session = try await cap.start(sources: [.mic, .system], directory: capDir)
    let captured = try await session.stop()
    check(captured.fileURLs.count == 2, "fake produced two files (mic + system)")
    for source in [AudioSource.mic, AudioSource.system] {
        guard let url = captured.fileURLs[source] else {
            check(false, "file exists for \(source)")
            continue
        }
        check(FileManager.default.fileExists(atPath: url.path), "file on disk: \(url.lastPathComponent)")
        do {
            let af = try AVAudioFile(forReading: url)
            check(af.length > 0, "\(url.lastPathComponent) is readable (\(af.length) frames)")
            check(af.processingFormat.channelCount >= 1, "\(url.lastPathComponent) has channels")
        } catch {
            check(false, "\(url.lastPathComponent) readable: \(error)")
        }
    }
} catch {
    check(false, "fake capture start/stop: \(error)")
}
try? FileManager.default.removeItem(at: capDir)

// MARK: - Phase 1: view model drives capture
section("view model: start/stop drives capture")
RecordingsDirectory.baseDirectory = {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-vm-\(UUID().uuidString)", isDirectory: true)
}
do {
    let vmCapDir = RecordingsDirectory.base()
    let vmEngine = MeetingEngine(clock: clock)
    let vmCap = RecordingAudioCapture(directory: vmCapDir)
    let vmFake = FakeProcessor()
    let vm = TranscriberViewModel(engine: vmEngine, capture: vmCap, processor: vmFake)

    let m = await vm.startAsync(title: "VM Meeting")
    check(vm.isRecording, "VM reports recording after start")
    check(vmEngine.active?.id == m.id, "engine has the active meeting")

    await vm.stopAsync()
    check(vmEngine.meeting(id: m.id)!.status == .summarized, "meeting is summarized after stop (pipeline ran)")
    check(vmFake.runs == 1, "process pipeline was invoked")
    check(vmEngine.meeting(id: m.id)!.summary?.overall == "A test summary.", "summary recorded on the meeting")
    check(vmEngine.meeting(id: m.id)!.speakerCount == 2, "speaker count recorded (2)")
    // Retention (default: keep only the summary): transcript cleared + audio files deleted.
    check(vmEngine.meeting(id: m.id)!.transcript.isEmpty, "transcript cleared by retention (default)")
    check(vmEngine.meeting(id: m.id)!.audioFileURLs.isEmpty, "audio file URLs cleared by retention (default)")
} catch {
    check(false, "VM start/stop: \(error)")
}
RecordingsDirectory.baseDirectory = { suiteRecordings }
try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory
    .appendingPathComponent("transcriber-vm-\(UUID().uuidString)", isDirectory: true))

// MARK: - Phase 5: persistence (the summary is the durable artifact)
section("persistence: engine.load hydrates + reconciles mid-flight")
do {
    let rec = Meeting(title: "Was recording", status: .recording,
        startedAt: t0, createdAt: t0, lastActivityAt: t0)
    let proc = Meeting(title: "Was processing", status: .processing,
        startedAt: t0, createdAt: t0, lastActivityAt: t0)
    let summ = Meeting(title: "Done", status: .summarized,
        startedAt: t0, createdAt: t0, lastActivityAt: t0,
        summary: MeetingSummary(overall: "Kept."))
    let faild = Meeting(title: "Broke", status: .failed,
        startedAt: t0, createdAt: t0, lastActivityAt: t0)

    let e = MeetingEngine(clock: clock)
    e.load([rec, proc, summ, faild])
    check(e.meeting(id: rec.id)!.status == .failed, "recording reconciled to failed (retryable)")
    check(e.meeting(id: proc.id)!.status == .failed, "processing reconciled to failed (retryable)")
    check(e.meeting(id: summ.id)!.status == .summarized, "summarized loads untouched")
    check(e.meeting(id: summ.id)!.summary?.overall == "Kept.", "summary survives hydration")
    check(e.meeting(id: faild.id)!.status == .failed, "failed loads untouched")
    check(e.stored.count == 4, "all four hydrated")
}

section("persistence: MeetingStore round-trips to a real file")
do {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("meetings.json")
    defer { try? FileManager.default.removeItem(at: dir) }

    let m1 = Meeting(title: "Alpha", status: .summarized,
        startedAt: t0, createdAt: t0, lastActivityAt: t0,
        summary: MeetingSummary(overall: "One", keyPoints: ["a"]))
    let m2 = Meeting(title: "Beta", status: .summarized,
        startedAt: t0, createdAt: t0, lastActivityAt: t0,
        summary: MeetingSummary(overall: "Two"))

    let store = MeetingStore(url: file)
    store.save([m1, m2])
    check(FileManager.default.fileExists(atPath: file.path), "save wrote meetings.json")

    let fresh = MeetingStore(url: file)
    let loaded = fresh.load()
    check(loaded.count == 2, "load returns two meetings")
    check(loaded[0].id == m1.id && loaded[1].id == m2.id, "order preserved")
    check(loaded[0].summary?.overall == "One", "summary content survives")
    check(loaded[1].summary?.keyPoints.isEmpty == true, "empty keyPoints survive (not dropped)")

    // Backup rotation: saving a second version keeps the first in .bak, so an
    // irreplaceable summary is recoverable even if the live file is lost.
    let m1v2 = Meeting(title: "Alpha v2", status: .summarized,
        startedAt: t0, createdAt: t0, lastActivityAt: t0,
        summary: MeetingSummary(overall: "One, revised."))
    store.save([m1v2])
    let bak = file.appendingPathExtension("bak")
    check(FileManager.default.fileExists(atPath: bak.path), "save rotated the previous file to .bak")
    let bakMeetings = MeetingStore(url: bak).load()
    check(bakMeetings.count == 2 && bakMeetings[0].summary?.overall == "One",
        ".bak holds the prior generation (recoverable)")
    check(MeetingStore(url: file).load()[0].summary?.overall == "One, revised.",
        "live file has the newest generation")
}

section("persistence: MeetingStore is lenient on missing/corrupt files")
do {
    let missing = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-missing-\(UUID().uuidString).json")
    check(!FileManager.default.fileExists(atPath: missing.path), "precondition: file absent")
    check(MeetingStore(url: missing).load().isEmpty, "missing file loads as empty (fresh app)")

    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-corrupt-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("meetings.json")
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data("this is not valid json {".utf8).write(to: file)
    check(MeetingStore(url: file).load().isEmpty, "corrupt file loads as empty (no crash)")
}

section("persistence: a summarized meeting survives a relaunch (end-to-end)")
do {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-e2e-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("meetings.json")
    defer { try? FileManager.default.removeItem(at: dir) }

    // Session 1: run a meeting through the pipeline and persist it.
    let e1 = MeetingEngine(clock: clock)
    let store1 = MeetingStore(url: file)
    let vm1 = TranscriberViewModel(
        engine: e1,
        capture: RecordingAudioCapture(directory: dir),
        processor: FakeProcessor(),
        meetingStore: store1
    )
    let m = await vm1.startAsync(title: "Durable")
    await vm1.stopAsync()
    check(e1.meeting(id: m.id)!.status == .summarized, "session 1: meeting summarized")
    check(FileManager.default.fileExists(atPath: file.path), "session 1: meetings.json written")

    // Session 2: a brand-new engine + VM hydrates from the same file.
    let e2 = MeetingEngine(clock: clock)
    let vm2 = TranscriberViewModel(
        engine: e2,
        capture: RecordingAudioCapture(directory: dir),
        processor: FakeProcessor(),
        meetingStore: MeetingStore(url: file)
    )
    check(vm2.meetings.count == 1, "session 2: one meeting loaded")
    check(vm2.meeting(id: m.id)!.status == .summarized, "session 2: still summarized")
    check(vm2.meeting(id: m.id)!.summary?.overall == "A test summary.",
        "session 2: the summary text survived the relaunch")
}

section("persistence: a failed meeting persists and is retryable after relaunch")
do {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-retry-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("meetings.json")
    defer { try? FileManager.default.removeItem(at: dir) }

    // Session 1: the pipeline throws → the meeting is failed and persisted.
    let throwing = FakeProcessor(shouldThrow: ModelError.notFound("whisper-base"))
    let e1 = MeetingEngine(clock: clock)
    let vm1 = TranscriberViewModel(
        engine: e1,
        capture: RecordingAudioCapture(directory: dir),
        processor: throwing,
        meetingStore: MeetingStore(url: file)
    )
    let m = await vm1.startAsync(title: "Will fail")
    await vm1.stopAsync()
    check(e1.meeting(id: m.id)!.status == .failed, "session 1: meeting failed (pipeline threw)")

    // Session 2: the failed meeting loads and the user can retry it.
    let e2 = MeetingEngine(clock: clock)
    let vm2 = TranscriberViewModel(
        engine: e2,
        capture: RecordingAudioCapture(directory: dir),
        processor: FakeProcessor(),
        meetingStore: MeetingStore(url: file)
    )
    check(vm2.meeting(id: m.id)!.status == .failed, "session 2: failed meeting loaded")
    let retried = await vm2.retry(id: m.id)
    check(retried, "session 2: retry succeeds with a working processor")
    check(e2.meeting(id: m.id)!.status == .summarized, "session 2: now summarized after retry")
}

section("persistence: in-memory store seeds a fresh engine (test seam)")
do {
    let seed = Meeting(title: "Seeded", status: .summarized,
        startedAt: t0, createdAt: t0, lastActivityAt: t0,
        summary: MeetingSummary(overall: "Pre-existing."))
    let e = MeetingEngine(clock: clock)
    let vm = TranscriberViewModel(
        engine: e,
        capture: RecordingAudioCapture(directory: FileManager.default.temporaryDirectory),
        processor: FakeProcessor(),
        meetingStore: MeetingStore.inMemory(initial: [seed])
    )
    check(vm.meetings.count == 1, "in-memory seed hydrates the engine")
    check(vm.meeting(id: seed.id)!.summary?.overall == "Pre-existing.", "seeded summary is visible")
}

// MARK: - Phase 3: error descriptions are actionable
section("capture: error descriptions")
check(AudioCaptureError.microphoneNotAuthorized.description.contains("Microphone"),
      "mic error names the microphone")
check(AudioCaptureError.microphoneNotAuthorized.description.contains("Privacy & Security"),
      "mic error points at the setting")
check(AudioCaptureError.screenRecordingNotAuthorized.description.contains("Screen Recording"),
      "system error names Screen Recording")
check(AudioCaptureError.noDisplayAvailable.description.contains("display"),
      "no-display error mentions display")
check(AudioCaptureError.sourceFailed(source: .mic, detail: "boom").description.contains("boom"),
      "sourceFailed carries the detail")
check(AudioCaptureError.sourceFailed(source: .system, detail: "x").description.contains("System audio"),
      "sourceFailed names the source")

// MARK: - Phase 3: partial failure surfaces status without throwing
//
// A capture whose system source fails but whose mic succeeds. `start` must
// NOT throw (the meeting still records the mic), yet the failed source's
// error must reach the UI via `captureStatus` / `captureStatusMessages`.
final class PartialFailureCapture: AudioCapture, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: [AudioSource: AudioCaptureError] = [:]
    private var _captured: [AudioSource: URL] = [:]
    var status: [AudioSource: AudioCaptureError] { lock.lock(); defer { lock.unlock() }; return _status }
    var capturedFiles: [AudioSource: URL] { lock.lock(); defer { lock.unlock() }; return _captured }
    func recordCaptured(_ urls: [AudioSource: URL]) { lock.lock(); _captured = urls; lock.unlock() }
    func level(_ source: AudioSource) -> Float { 0.5 }
    func start(sources: Set<AudioSource>, directory: URL) async throws -> AudioCaptureSession {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if sources.contains(.system) {
            lock.lock(); _status[.system] = .screenRecordingNotAuthorized; lock.unlock()
        }
        return PartialSession(capture: self, directory: directory, sources: sources)
    }
}

final class PartialSession: AudioCaptureSession, @unchecked Sendable {
    private let capture: PartialFailureCapture
    private let directory: URL
    private let sources: Set<AudioSource>
    private var stopped = false
    init(capture: PartialFailureCapture, directory: URL, sources: Set<AudioSource>) {
        self.capture = capture
        self.directory = directory
        self.sources = sources
    }
    func stop() async throws -> CapturedAudio {
        if stopped { return CapturedAudio() }
        stopped = true
        var urls: [AudioSource: URL] = [:]
        for source in sources where source == .mic {
            let url = directory.appendingPathComponent("mic.wav")
            try Data().write(to: url)
            urls[.mic] = url
        }
        capture.recordCaptured(urls)
        return CapturedAudio(fileURLs: urls)
    }
}

section("view model: partial failure surfaces status")
RecordingsDirectory.baseDirectory = {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-partial-\(UUID().uuidString)", isDirectory: true)
}
do {
    let pEngine = MeetingEngine(clock: clock)
    let pCap = PartialFailureCapture()
    let pFake = FakeProcessor()
    let pvm = TranscriberViewModel(engine: pEngine, capture: pCap, processor: pFake)

    let pm = await pvm.startAsync(title: "Partial")
    // Mic succeeded, so the meeting is still recording (not failed).
    check(pvm.isRecording, "partial failure keeps the meeting recording")
    check(pEngine.meeting(id: pm.id)!.status == .recording, "meeting not failed on partial loss")
    // But the failed source's error is surfaced.
    check(pvm.hasCaptureProblem, "hasCaptureProblem is true")
    check(pvm.captureStatus[.system] == .screenRecordingNotAuthorized, "system error recorded")
    check(pvm.captureStatus[.mic] == nil, "mic has no error")
    check(pvm.captureStatusMessages.count == 1, "one status message (only the failed source)")
    check(pvm.captureStatusMessages.first!.contains("Screen Recording"), "message names the fix")

    // Stopping finalizes the mic file, then runs the pipeline (summarizes).
    await pvm.stopAsync()
    check(pEngine.meeting(id: pm.id)!.status == .summarized, "pipeline still ran on stop (mic file present)")
    check(pFake.runs == 1, "pipeline invoked once despite partial capture loss")
    check(pEngine.meeting(id: pm.id)!.audioFileURLs.isEmpty, "audio cleared by retention after summarizing")
    check(pCap.capturedFiles[.mic] != nil, "capture recorded the mic file before retention deleted it")
} catch {
    check(false, "partial-failure VM: \(error)")
}
RecordingsDirectory.baseDirectory = { suiteRecordings }

// MARK: - Phase 4: pipeline composition
section("pipeline: transcribe → diarize → summarize")
final class StubTranscriber: Transcriber {
    let segs: [TranscriptSegment]
    init(segs: [TranscriptSegment]) { self.segs = segs }
    func transcribe(audio: CapturedAudio, language: String) async throws -> [TranscriptSegment] { segs }
}
final class StubSummarizer: Summarizer {
    func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
        MeetingSummary(overall: "sum of \(segments.count) segs", keyPoints: ["kp"])
    }
}
/// Test-only gap splitter: a segment that begins more than `gap` seconds after
/// the previous one ends starts a new speaker. Stands in for a real diarizer so
/// the pipeline composition is exercised without depending on removed code.
struct GapDiarizer: Diarizer {
    let gap: TimeInterval
    func diarize(_ segments: [TranscriptSegment]) async throws -> [TranscriptSegment] {
        guard !segments.isEmpty else { return segments }
        let ordered = segments.sorted { $0.startOffset < $1.startOffset }
        var out: [TranscriptSegment] = []
        var speaker = 1
        var lastEnd = ordered[0].startOffset
        for seg in ordered {
            if seg.startOffset - lastEnd > gap { speaker += 1 }
            var labeled = seg
            labeled.speaker = "Speaker \(speaker)"
            out.append(labeled)
            lastEnd = max(lastEnd, seg.endOffset)
        }
        return out
    }
}
do {
    let rawSegs = [
        TranscriptSegment(speaker: "?", text: "a", startOffset: 0, endOffset: 1),
        TranscriptSegment(speaker: "?", text: "b", startOffset: 3, endOffset: 4),
    ]
    let p4 = PipelineProcessor(
        transcriber: StubTranscriber(segs: rawSegs),
        diarizer: GapDiarizer(gap: 1.5),
        summarizer: StubSummarizer(),
        language: "en"
    )
    var lastProgress = ProcessingProgress(stage: .transcribing, fraction: 0)
    let p4result = try await p4.process(meeting: Meeting(title: "P4", startedAt: t0, createdAt: t0, lastActivityAt: t0), audio: CapturedAudio(), report: { lastProgress = $0 })
    check(p4result.summary.overall == "sum of 2 segs", "summarizer ran on diarized segments")
    check(p4result.segments[0].speaker == "Speaker 1", "diarizer labeled first segment")
    check(p4result.segments[1].speaker == "Speaker 2", "diarizer labeled second segment (gap)")
    check(lastProgress.stage == .summarizing, "progress reached the summarizing stage")
} catch {
    check(false, "pipeline composition: \(error)")
}

section("transcript cleanup: timed overlap and readable paragraphs")
do {
    func segment(_ text: String, _ start: Double, _ end: Double, _ speaker: String = "Alex", section: Double? = nil) -> TranscriptSegment {
        TranscriptSegment(speaker: speaker, text: text, startOffset: start, endOffset: end, audioSectionStart: section)
    }
    let repeated = [segment("Please review the release checklist for Friday.", 0, 5, section: 0),
                    segment("release, checklist for Friday; and send the report.", 3, 7, section: 3)]
    let clean = TranscriptCleanup.deduplicated(repeated)
    check(clean.count == 2 && clean[1].text == "and send the report." && clean[1].startOffset == 5 && clean[1].endOffset == 7,
          "overlapping phrases are trimmed without losing new continuation or its ending time")
    let paragraphs = TranscriptCleanup.paragraphs(clean)
    check(paragraphs.count == 1 && paragraphs[0].text == "Please review the release checklist for Friday. and send the report.",
          "same-speaker speech joins into paragraphs across sentence-ending punctuation")
    check(paragraphs[0].startOffset == 0 && paragraphs[0].endOffset == 7, "paragraphs retain the full speaking interval")
    check(TranscriptCleanup.deduplicated(clean) == clean, "overlap cleanup is idempotent")
    let acrossTwo = TranscriptCleanup.deduplicated([segment("Please review the release", 0, 3, section: 0),
        segment("checklist for Friday.", 3, 5, section: 0), repeated[1]])
    check(acrossTwo.count == 3 && acrossTwo[2].text == "and send the report.", "overlap matching spans several short lines at a section edge")
    let contained = TranscriptCleanup.deduplicated([segment("We should release on Monday after testing.", 2, 6),
        segment("We should release on Monday", 2.1, 4.5)])
    check(contained.count == 1, "timestamp-sorted legacy overlap can remove a contained duplicate line")
    let different = [segment("We approved the launch on Monday.", 0, 6), segment("The deadline is now Friday.", 1, 4)]
    check(TranscriptCleanup.deduplicated(different) == different, "fully covered timestamps cannot erase distinct wording")
    let deliberate = [segment("We should release on Monday.", 0, 3), segment("We should release on Monday.", 3, 6)]
    check(TranscriptCleanup.deduplicated(deliberate) == deliberate, "intentional repetition without overlap remains spoken text")
    let slightOverlap = [segment("We should release on Monday.", 0, 3), segment("We should release on Monday.", 2.9, 6)]
    check(TranscriptCleanup.deduplicated(slightOverlap) == slightOverlap, "tiny timestamp jitter does not justify deleting a repeated statement")
    let sameSection = [segment("We should release on Monday.", 0, 4, section: 0), segment("We should release on Monday.", 2, 6, section: 0)]
    check(TranscriptCleanup.deduplicated(sameSection) == sameSection, "known same-section repetition is preserved")
    let otherSpeaker = [repeated[0], segment(repeated[1].text, 3, 7, "Blair", section: 3)]
    check(TranscriptCleanup.readable(otherSpeaker).count == 2 && TranscriptCleanup.deduplicated(otherSpeaker) == otherSpeaker,
          "repeated words across different speakers are neither merged nor removed")
    let unknown = [segment("We should release on Monday.", 0, 4, "Unknown speaker"), segment("We should release on Monday.", 0, 4, "Unknown speaker")]
    check(TranscriptCleanup.readable(unknown) == unknown, "unknown voice labels never imply a shared identity")
    let short = [segment("Yes.", 0, 1), segment("Yes.", 1, 2)]
    check(TranscriptCleanup.deduplicated(short) == short, "short conversational repetitions are preserved")
    check(TranscriptCleanup.deduplicated([short[0], short[0]]).count == 1, "identical short lines with identical timestamps are genuine replay duplicates")
    let jitter = [segment("Ready for release Friday.", 296, 299.8, section: 0),
        segment("Ready for release Friday and send the report Monday.", 299.9, 304, section: 298)]
    check(TranscriptCleanup.deduplicated(jitter).last?.text == "and send the report Monday.", "known replay provenance handles a small timing gap at a section edge")
    let twice = [repeated[0], segment("release checklist for Friday release checklist for Friday and send the report.", 3, 8, section: 3)]
    let once = TranscriptCleanup.deduplicated(twice)
    check(once.last?.text == "release checklist for Friday and send the report." && TranscriptCleanup.deduplicated(once) == once,
          "cleanup removes only the replayed prefix, not a second intentional repetition")
    for pair in [("The estimated budget is $50.", "The estimated budget is €50."),
                 ("The measurement was -5 mW.", "The measurement was 5 MW."),
                 ("The dose is 10 mg.", "The dose is 20 mg."),
                 ("We should not release on Friday.", "release on Friday."),
                 ("The estimated value is 5 * 6.", "The estimated value is 5 / 6."),
                 ("The estimated budget is ₹50.", "The estimated budget is 50."),
                 ("The approved rate is 1.0%.", "The approved rate is 10%.")] {
        let values = [segment(pair.0, 0, 5), segment(pair.1, 2, 6)]
        check(TranscriptCleanup.deduplicated(values) == values, "changed values, units or negation survive: \(pair.1)")
    }
    let gap = TranscriptCleanup.paragraphs([segment("First sentence.", 0, 1), segment("After a pause.", 5, 6)])
    check(gap.count == 2, "long pauses start a new paragraph without inventing a speaker")
    let bounded = TranscriptCleanup.paragraphs([segment(String(repeating: "a", count: 1195), 0, 1), segment("Another sentence.", 1, 2)])
    check(bounded.count == 2 && bounded[0].text.count == 1195, "paragraph character limits split blocks without truncation")
    check(TranscriptCleanup.paragraphs([segment("Long turn.", 0, 60), segment("Continued.", 60, 62)]).count == 2,
          "long speaker turns are bounded by speaking duration")
    let legacy = try JSONDecoder().decode(TranscriptSegment.self, from: Data(#"{"speaker":"Alex","text":"Legacy","startOffset":0,"endOffset":1}"#.utf8))
    check(legacy.audioSectionStart == nil, "legacy transcripts need no audio-section metadata migration")
    check(try JSONDecoder().decode(TranscriptSegment.self, from: JSONEncoder().encode(repeated[1])) == repeated[1],
          "audio-section provenance survives retention and summary retries")

    final class CleanupSummarySpy: Summarizer, @unchecked Sendable {
        var received: [TranscriptSegment] = []
        func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
            received = segments
            return MeetingSummary(overall: "Review the checklist and send the report.")
        }
    }
    let spy = CleanupSummarySpy()
    let pipeline = PipelineProcessor(transcriber: StubTranscriber(segs: repeated), diarizer: IdentityDiarizer(), summarizer: spy)
    var checkpoint: [TranscriptSegment] = []
    let meeting = Meeting(title: "Cleanup fixture", startedAt: t0, createdAt: t0, lastActivityAt: t0)
    let processed = try await pipeline.process(meeting: meeting, audio: CapturedAudio(), report: { _ in }, checkpoint: { checkpoint = $0 })
    check(checkpoint == clean && processed.segments == clean, "the durable transcript checkpoint receives deduplicated fine-grained segments")
    check(spy.received == paragraphs, "the summarizer receives the same readable paragraphs as the transcript view")
    var retry = meeting; retry.transcript = repeated
    _ = try await pipeline.process(meeting: retry, audio: CapturedAudio(), report: { _ in }, checkpoint: { _ in })
    check(spy.received == paragraphs, "summary-only retries clean older saved transcripts without retranscribing audio")
} catch { check(false, "transcript cleanup: \(error)") }

section("Whisper ghost loops at advancing timestamps")
do {
    // Actual timings/wording from the retained recording, without its other
    // meeting content. Labels varied because the loop preceded voice matching.
    let ends: [Double] = [90, 91.96, 93.1, 93.96, 94.96, 95.8, 96.64, 97.48, 98.32, 99.16, 99.98,
        100.82, 101.66, 102.5, 103.34, 104.18, 105, 105.84, 106.66, 107.58, 108.4, 109.24,
        110.08, 110.92, 111.76, 112.6, 113.42, 114.26, 115.1, 115.94, 116.76, 117.6, 118.44,
        119.28, 120.12, 120.96, 121.8]
    let loop = (0..<36).map { i in
        TranscriptSegment(speaker: i % 3 == 0 ? "Unknown speaker" : "Speaker \(i % 2 + 1)",
            text: "- All right, we can start with her.", startOffset: ends[i], endOffset: ends[i + 1])
    }
    let alternating: [TranscriptSegment] = (0..<4).map { i in
        let text = i % 2 == 0 ? "I think that's really important." : "I think that's really important, too."
        let start = 618.0 + Double(i * 2)
        return TranscriptSegment(speaker: "Speaker 2", text: text, startOffset: start, endOffset: start + 2)
    }
    let cleaned = TranscriptCleanup.removingWhisperLoops(loop)
    check(cleaned == [loop[0]], "the real 36-line ghost run becomes one utterance with its original ID, label and timing")
    check(TranscriptCleanup.removingWhisperLoops(alternating) == Array(alternating.prefix(2)),
          "the real alternating sentence loop retains one complete cycle including 'too'")
    let following = TranscriptSegment(speaker: "Speaker 2", text: "Let's discuss the next topic.", startOffset: 121.8, endOffset: 126.8)
    check(TranscriptCleanup.removingWhisperLoops(loop + [following]) == [loop[0], following],
          "novel speech after a long loop survives unchanged")
    check(TranscriptCleanup.removingWhisperLoops(cleaned) == cleaned, "Whisper loop cleanup is idempotent")
    check(TranscriptCleanup.removingWhisperLoops(Array(loop.prefix(2))) == Array(loop.prefix(2)),
          "an isolated repeated sentence survives")
    var acknowledgments = alternating
    for i in acknowledgments.indices { acknowledgments[i].text = "Yes, yes." }
    check(TranscriptCleanup.removingWhisperLoops(acknowledgments) == acknowledgments, "short acknowledgments survive even in runs")
    var separated = alternating
    for i in separated.indices { separated[i].startOffset += Double(i * 5); separated[i].endOffset += Double(i * 5) }
    check(TranscriptCleanup.removingWhisperLoops(separated) == separated, "recurring sentences separated by gaps survive")
    var sections = alternating
    for i in sections.indices { sections[i].audioSectionStart = i < 2 ? 0 : 622 }
    check(TranscriptCleanup.removingWhisperLoops(sections) == sections, "decoder loop detection does not cross audio sections")
    var overlapping = alternating
    for i in overlapping.indices { overlapping[i].startOffset = 618; overlapping[i].endOffset = 626 }
    check(TranscriptCleanup.removingWhisperLoops(overlapping) == overlapping, "overlap replay is left to the separate timing-qualified cleanup")
    for change in ["I think that's not really important.", "The approved dose is 20 mg.", "The approved dose is 10 MG."] {
        var revised = alternating
        revised[2].text = change
        check(TranscriptCleanup.removingWhisperLoops(revised) == revised, "changed wording is never fuzzy-matched: \(change)")
    }
    var invalid = alternating; invalid[2].endOffset = .nan
    check(TranscriptCleanup.removingWhisperLoops(invalid).count == invalid.count, "invalid timing cannot justify removing speech")
    check(TranscriptCleanup.deduplicated(loop) == loop, "generic cleanup does not apply Whisper heuristics to other providers or speaker-only updates")
}

section("acoustic speaker alignment and safe speaker-only updates")
do {
    let original = [
        TranscriptSegment(speaker: "Speaker 1", text: "First speaker.", startOffset: 0, endOffset: 2),
        TranscriptSegment(speaker: "Speaker 2", text: "Second speaker.", startOffset: 4, endOffset: 6),
        TranscriptSegment(speaker: "Speaker 43", text: "First speaker returns.", startOffset: 60, endOffset: 62),
        TranscriptSegment(speaker: "Speaker 44", text: "Unmatched.", startOffset: 70, endOffset: 71)
    ]
    let turns = [SpeakerTurn(start: 0, end: 2, speaker: 9), SpeakerTurn(start: 4, end: 6, speaker: 3),
                 SpeakerTurn(start: 60, end: 62, speaker: 9), SpeakerTurn(start: .nan, end: 90, speaker: 1)]
    let labeled = SpeakerAlignment.label(original, turns: turns)
    check(labeled.map(\.speaker) == ["Speaker 1", "Speaker 2", "Speaker 1", "Unknown speaker"],
          "returning voices share identities across long pauses; unmatched text stays unassigned")
    check(zip(original, labeled).allSatisfy { $0.text == $1.text && $0.startOffset == $1.startOffset && $0.endOffset == $1.endOffset },
          "acoustic alignment preserves every transcript word and timestamp")
    check(ProcessedResult(segments: labeled, summary: MeetingSummary(overall: "Notes")).speakerCount == 2,
          "unknown labels do not inflate speaker counts")
    let overlap = SpeakerAlignment.label([TranscriptSegment(speaker: "?", text: "Mixed turn", startOffset: 0, endOffset: 10)],
        turns: [SpeakerTurn(start: 0, end: 2, speaker: 4), SpeakerTurn(start: 2, end: 7, speaker: 5), SpeakerTurn(start: 7, end: 10, speaker: 4)])
    check(overlap[0].speaker == "Speaker 1", "overlap is aggregated by identity and ties resolve by first appearance")

    final class AcousticFixture: AudioDiarizer, @unchecked Sendable {
        var calls = 0
        var shouldFail = false
        func diarize(_ segments: [TranscriptSegment]) async throws -> [TranscriptSegment] { throw LLMError("Audio required") }
        func diarize(_ segments: [TranscriptSegment], audio: CapturedAudio,
                     report: @escaping @Sendable (ProcessingProgress) -> Void) async throws -> [TranscriptSegment] {
            calls += 1
            check(!audio.isEmpty, "speaker-only updates receive the original audio")
            if shouldFail { throw LLMError("Injected voice matching failure") }
            return SpeakerAlignment.label(segments, turns: [SpeakerTurn(start: 0, end: 2, speaker: 9),
                SpeakerTurn(start: 4, end: 6, speaker: 3), SpeakerTurn(start: 60, end: 62, speaker: 9)])
        }
    }
    let acoustic = AcousticFixture()
    let summary = MeetingSummary(overall: "Existing notes", actionItems: ["Alex: review Friday."], model: "Existing model")
    let meeting = Meeting(title: "Speaker repair", status: .summarized, startedAt: t0, createdAt: t0, lastActivityAt: t0,
        audioFileURLs: [.mic: suiteRecordings.appendingPathComponent("speaker-fixture.caf")], transcript: original, speakerCount: 44, summary: summary)
    let processor = PipelineProcessor(transcriber: StubTranscriber(segs: []), diarizer: acoustic, summarizer: StubSummarizer(), speakerAttribution: .voiceClustering)
    var repairNotifications: [MeetingNotification] = []
    let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), processor: processor,
                                 settingsStore: .inMemory(), meetingStore: .inMemory(initial: [meeting]), notifier: { repairNotifications.append($0) })
    let updated = await vm.reprocessSpeakers(id: meeting.id)
    let stored = vm.meeting(id: meeting.id)!
    check(updated && stored.speakerCount == 2 && stored.speakerAttribution == .voiceClustering,
          "speaker-only updates infer the count and persist acoustic provenance")
    check(stored.summary == summary && stored.transcript.map(\.text) == original.map(\.text) && stored.audioFileURLs == meeting.audioFileURLs,
          "speaker repair preserves summary, transcript wording and retained source references")
    let roundTrip = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(stored))
    check(roundTrip == stored, "speaker attribution survives persistence")
    var legacy = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stored)) as! [String: Any]
    legacy["expectedSpeakerCount"] = 7
    let legacyDecoded = try JSONDecoder().decode(Meeting.self, from: JSONSerialization.data(withJSONObject: legacy))
    check(legacyDecoded == stored, "saved legacy speaker-count hints are ignored instead of constraining automatic detection")
    acoustic.shouldFail = true
    let failed = await vm.reprocessSpeakers(id: meeting.id)
    check(!failed && vm.meeting(id: meeting.id)?.status == .summarized && vm.meeting(id: meeting.id)?.summary == summary && vm.meeting(id: meeting.id)?.transcript == stored.transcript,
          "failed speaker updates preserve the completed result")
    check(acoustic.calls == 2, "speaker updates always call acoustic detection")
    check(repairNotifications.isEmpty, "speaker-only updates do not announce a newly generated or failed summary")
} catch { check(false, "speaker matching: \(error)") }

// MARK: - Phase 4: diarizer
section("diarizer: gap splitting and identity passthrough")
do {
    let d = GapDiarizer(gap: 1.0)
    let noGap = [
        TranscriptSegment(speaker: "?", text: "a", startOffset: 0, endOffset: 0.5),
        TranscriptSegment(speaker: "?", text: "b", startOffset: 0.6, endOffset: 1.0),
    ]
    let noGapOut = try await d.diarize(noGap)
    check(noGapOut[0].speaker == "Speaker 1" && noGapOut[1].speaker == "Speaker 1", "no gap → same speaker")

    let withGap = [
        TranscriptSegment(speaker: "?", text: "a", startOffset: 0, endOffset: 0.5),
        TranscriptSegment(speaker: "?", text: "b", startOffset: 5.0, endOffset: 5.5),
    ]
    let withGapOut = try await d.diarize(withGap)
    check(withGapOut[0].speaker == "Speaker 1" && withGapOut[1].speaker == "Speaker 2", "gap → new speaker")

    let emptyOut = try await d.diarize([])
    check(emptyOut.isEmpty, "empty input → empty output")

    let idOut = try await IdentityDiarizer().diarize([TranscriptSegment(speaker: "Alice", text: "x")])
    check(idOut[0].speaker == "Alice", "identity diarizer preserves labels")
} catch {
    check(false, "diarizer: \(error)")
}

// MARK: - Phase 4: summary parser
section("summary: lenient JSON parser")
do {
    let clean = Summary.parse(#"{"overall":"did things","key_points":["kp1","kp2"],"decisions":["d1"],"action_items":["a1"]}"#)
    check(clean.overall == "did things", "parses overall")
    check(clean.keyPoints.count == 2, "parses key_points")
    check(clean.decisions == ["d1"], "parses decisions")
    check(clean.actionItems == ["a1"], "parses action_items")

    let fenced = Summary.parse("```json\n{\"overall\":\"fenced\"}\n```")
    check(fenced.overall == "fenced", "parses a fenced JSON block")

    let prose = Summary.parse("Here is the summary:\n{\"overall\":\"prose\",\"key_points\":[]}")
    check(prose.overall == "prose", "parses JSON embedded in prose")

    let camel = Summary.parse(#"{"overall":"c","keyPoints":["k"],"actionItems":["a"]}"#)
    check(camel.keyPoints == ["k"] && camel.actionItems == ["a"], "tolerates camelCase keys")

    let fallback = Summary.parse("plain text summary, no json")
    check(fallback.overall == "plain text summary, no json", "falls back to raw text when no JSON")

    let text = Summary.transcriptText([
        TranscriptSegment(speaker: "S1", text: "hi"),
        TranscriptSegment(speaker: "S2", text: "yo"),
    ])
    check(text == "S1: hi\nS2: yo", "transcriptText formats speaker: text")

    let prompt = Summary.prompt(title: "T", transcript: "x")
    check(prompt.contains("JSON object") && prompt.contains("T"), "prompt asks for JSON + includes title")
} catch {
    check(false, "summary parser: \(error)")
}

// MARK: - Phase 4: retention policy
section("retention: delete audio + transcript, keep summary")
do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("transcriber-ret-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let micFile = dir.appendingPathComponent("mic.wav")
    try Data().write(to: micFile)

    let meeting = Meeting(
        title: "Ret", startedAt: t0, createdAt: t0, lastActivityAt: t0,
        audioFileURLs: [.mic: micFile, .system: dir.appendingPathComponent("sys.wav")]
    )

    // Default: keep only the summary → delete both audio files + transcript file.
    let defaultPolicy = RetentionPolicy(settings: AppSettings())
    let toDelete = defaultPolicy.artifactsToDelete(for: meeting)
    check(toDelete.contains(micFile), "default policy deletes the mic file")
    check(!defaultPolicy.keepTranscript, "default: transcript not kept")
    check(!defaultPolicy.keepAudio, "default: audio not kept")

    // Keep original transcript + audio; the derived mix is always deleted.
    let keepAll = RetentionPolicy(settings: AppSettings(keepTranscriptAfterSummary: true, keepAudioAfterSummary: true))
    check(Set(keepAll.artifactsToDelete(for: meeting)) == Set([dir.appendingPathComponent(CapturedAudio.preparedFileName), dir.appendingPathComponent(CapturedAudio.speechSectionFileName), dir.appendingPathComponent(CapturedAudio.speakerAudioFileName), dir.appendingPathComponent(CapturedAudio.summarySectionsFileName)]), "keep-all retains originals but deletes derived audio and partial summary checkpoints")
    check(keepAll.keepTranscript && keepAll.keepAudio, "keep-all flags are set")
} catch {
    check(false, "retention: \(error)")
}
try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("transcriber-ret-\(UUID().uuidString)", isDirectory: true))

// MARK: - Phase 4: model store (download-on-demand, not bundle)
section("models: download-on-demand + cache reuse")
final class FakeDownloader: ModelDownloader {
    var downloads = 0
    private let lock = NSLock()
    func download(spec: ModelSpec, to destination: URL, report: @Sendable (Double) -> Void) async throws {
        lock.lock(); downloads += 1; lock.unlock()
        report(1.0)
        // Write a file at least sizeBytes/4 so the size check passes.
        let size = max(1024, spec.sizeBytes / 4)
        try Data(count: size).write(to: destination)
    }
}
do {
    let modelsDir = FileManager.default.temporaryDirectory.appendingPathComponent("transcriber-models-\(UUID().uuidString)", isDirectory: true)
    ModelsDirectory.baseDirectory = { modelsDir }
    let spec = WhisperCatalog.spec(id: "whisper-base")!
    check(WhisperCatalog.all.count == 6, "catalog includes large accuracy and turbo models")
    check(spec.sizeBytes > 0, "catalog spec has a size")

    let dl = FakeDownloader()
    let store = ModelStore(downloader: dl)
    check(!store.isCached(spec), "model not cached before first use")

    let url1 = try await store.ensure(spec: spec)
    check(url1.path.hasSuffix("whisper-base.bin"), "model cached under its id")
    check(FileManager.default.fileExists(atPath: url1.path), "model file exists after download")
    check(dl.downloads == 1, "downloaded exactly once")

    let url2 = try await store.ensure(spec: spec)
    check(url1 == url2, "second ensure returns the same URL (cache hit)")
    check(dl.downloads == 1, "second ensure did NOT re-download (offline reuse)")
    check(store.isCached(spec), "model now reports cached")

    // A truncated download is rejected, not silently accepted.
    final class TruncDownloader: ModelDownloader {
        func download(spec: ModelSpec, to destination: URL, report: @Sendable (Double) -> Void) async throws {
            try Data(count: 16).write(to: destination) // far below sizeBytes/4
        }
    }
    let truncSpec = ModelSpec(id: "whisper-tiny", displayName: "t", sizeBytes: 1_000_000, url: URL(string: "https://example.com/t.bin")!)
    let truncStore = ModelStore(downloader: TruncDownloader())
    do {
        _ = try await truncStore.ensure(spec: truncSpec)
        check(false, "truncated download should throw")
    } catch let e as ModelError {
        check(e == ModelError.incompleteDownload("whisper-tiny", expected: 1_000_000, got: 16), "truncated download surfaces an incomplete error")
    } catch {
        check(false, "truncated download threw wrong error: \(error)")
    }
} catch {
    check(false, "model store: \(error)")
}
ModelsDirectory.baseDirectory = nil
try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("transcriber-models-\(UUID().uuidString)", isDirectory: true))

// MARK: - Phase 4: settings (lenient decode + in-memory store)
section("settings: defaults + lenient decode + in-memory persistence")
do {
    let def = AppSettings()
    check(def.transcriptionBackend == .whisper, "default backend is downloaded Whisper (private)")
    check(def.keepTranscriptAfterSummary == false, "default: transcript not kept")
    check(def.keepAudioAfterSummary == false, "default: audio not kept")
    check(def.summaryBackend == .localModel, "default summary backend is a downloaded local model")
    check(def.summaryModel == SummaryModelCatalog.defaultID, "local summary uses the bounded 4B model")
    check(def.language == "en", "default language is English")
    check(def.storageDirectory == StorageDirectory.defaultDirectory, "new settings select Documents storage")
    let fresh = SettingsStore(url: suiteRoot.appendingPathComponent("first-run/settings.json")).load()
    check(fresh == def, "first startup without saved settings uses the new defaults")
    let startupVM = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings),
                                        startupError: "Could not create the data folder")
    check(startupVM.processingError == "Could not create the data folder", "startup storage failures are visible to the UI")
    check(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(def)) == def,
          "new defaults survive settings serialization")
    check(AppSettings(summaryBackend: .openai).summaryModel == "gpt-4o-mini", "explicit cloud backend selects its compatible model")
    check(def.whisperModel == WhisperCatalog.defaultID, "default Whisper model prioritizes accuracy")

    // Round-trip through the in-memory store (no real file touched).
    let store = SettingsStore.inMemory()
    var s = store.load()
    s.transcriptionBackend = .deepgram
    s.keepTranscriptAfterSummary = true
    store.save(s)
    let reloaded = store.load()
    check(reloaded.transcriptionBackend == .deepgram, "in-memory store persists backend")
    check(reloaded.keepTranscriptAfterSummary, "in-memory store persists keepTranscript")

    // Lenient decode: an old file missing new keys still loads with defaults.
    let oldJSON = #"{"captureMic":true,"captureSystem":true}"#.data(using: .utf8)!
    let old = try JSONDecoder().decode(AppSettings.self, from: oldJSON)
    check(old.captureMic && old.captureSystem, "old file: explicit keys decoded")
    check(old.transcriptionBackend == .local, "old file: new keys fall back to defaults")
    check(old.summaryBackend == .local, "old file: missing summary backend uses local default")
    check(old.language == "en", "old file: missing language uses English default")
    check(old.storageDirectory == nil, "old file: missing storage preserves legacy location")
    let existingJSON = #"{"transcriptionBackend":"deepgram","summaryBackend":"openai","language":""}"#.data(using: .utf8)!
    let existing = try JSONDecoder().decode(AppSettings.self, from: existingJSON)
    check(existing.transcriptionBackend == .deepgram && existing.summaryBackend == .openai && existing.language.isEmpty,
          "saved cloud backends and automatic language remain unchanged")
    check(existing.summaryModel == "gpt-4o-mini", "missing model matches the saved cloud backend")
} catch {
    check(false, "settings: \(error)")
}

// MARK: - Phase 7: local (on-device) summary backend
section("settings: local summary backend is a distinct, round-trippable case")
do {
    // `.local` is a distinct case from the two cloud backends.
    check(SummaryBackend.local != .openai, "local is not openai")
    check(SummaryBackend.local != .anthropic, "local is not anthropic")
    check(SummaryBackend.allCases.contains(.local), "allCases includes local")

    // It encodes to a stable string and round-trips through JSON.
    let localData = try JSONEncoder().encode(SummaryBackend.local)
    check(String(data: localData, encoding: .utf8) == #""local""#, "encodes to the string 'local'")
    let decoded = try JSONDecoder().decode(SummaryBackend.self, from: localData)
    check(decoded == .local, "round-trips back to .local")

    // An AppSettings with the local backend persists through the in-memory store.
    let store = SettingsStore.inMemory()
    var s = store.load()
    s.summaryBackend = .local
    store.save(s)
    check(store.load().summaryBackend == .local, "in-memory store persists the local backend")

    // A settings file written by an older version (no summaryBackend key) still
    // loads with the local default.
    let oldJSON = #"{"captureMic":true}"#.data(using: .utf8)!
    let old = try JSONDecoder().decode(AppSettings.self, from: oldJSON)
    check(old.summaryBackend == .local, "old file defaults to local (lenient)")
} catch {
    check(false, "local summary backend: \(error)")
}

// MARK: - Phase 4: LLM summarizer over a fake HTTP client
section("llm: summarizer uses HTTP seam + shared parser")
final class FakeHTTP: HTTPClient {
    let status: Int
    let body: Data
    var lastRequest: HTTPRequest?
    init(status: Int, body: Data) { self.status = status; self.body = body }
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        lastRequest = request
        return HTTPResponse(statusCode: status, body: body)
    }
}
do {
    let openaiBody = Data(#"{"choices":[{"message":{"content":"{\"overall\":\"oai\",\"key_points\":[\"k\"],\"decisions\":[],\"action_items\":[]}"}}]}"#.utf8)
    let oai = OpenAISummarizer(model: "gpt-4o-mini", apiKey: { "test-key" }, http: FakeHTTP(status: 200, body: openaiBody))
    let oaiOut = try await oai.summarize(segments: [TranscriptSegment(speaker: "S1", text: "hi")], title: "T")
    check(oaiOut.overall == "oai", "OpenAI summarizer parses the summary")
    check(oaiOut.keyPoints == ["k"], "OpenAI summarizer parses key points")

    // Missing key → clear error, no network.
    let noKey = OpenAISummarizer(model: "gpt-4o-mini", apiKey: { nil }, http: FakeHTTP(status: 200, body: Data()))
    do {
        _ = try await noKey.summarize(segments: [], title: "T")
        check(false, "missing key should throw")
    } catch let e as LLMError {
        check(e.message.contains("OpenAI"), "missing OpenAI key surfaces a clear error")
    } catch {
        check(false, "missing key threw wrong error: \(error)")
    }

    let anthBody = Data(#"{"content":[{"text":"{\"overall\":\"anth\",\"key_points\":[\"k2\"]}"}]}"#.utf8)
    let anth = AnthropicSummarizer(model: "claude-3-5-haiku-latest", apiKey: { "ak" }, http: FakeHTTP(status: 200, body: anthBody))
    let anthOut = try await anth.summarize(segments: [TranscriptSegment(speaker: "S1", text: "hi")], title: "T")
    check(anthOut.overall == "anth", "Anthropic summarizer parses the summary")
    check(anthOut.keyPoints == ["k2"], "Anthropic summarizer parses key points")
} catch {
    check(false, "llm: \(error)")
}

section("local vocabulary spelling hints")
let localWords = TranscriptionVocabulary(" Tymlos\nParatek, TYmLOS; LEO   Pharma\r\n\nIL-23, café")
check(localWords.terms == ["Tymlos", "Paratek", "LEO Pharma", "IL-23", "café"],
      "vocabulary accepts lines and pasted lists, preserves names and removes case-insensitive duplicates")
check(localWords.prompt == "Tymlos, Paratek, LEO Pharma, IL-23, café" && localWords.omittedCount == 0,
      "Whisper receives canonical spellings including multiword names")
check(TranscriptionVocabulary(" \n,; ").prompt.isEmpty, "empty vocabulary supplies no decoder hint")
let budgetWords = TranscriptionVocabulary(String(repeating: "a", count: 990) + "\nTymlos\nParatek")
check(budgetWords.includedTerms.count == 2 && budgetWords.omittedCount == 1 && budgetWords.prompt.hasSuffix("Tymlos"),
      "long vocabulary preserves complete names and exposes excluded terms")
check(TranscriptionVocabulary(String(repeating: "b", count: 1_001) + "\nTymlos").includedTerms.isEmpty,
      "overlong first entry respects list priority without emitting a partial name")

section("model discovery, hardware fit and replacement transactions")
do {
    let hash = String(repeating: "a", count: 64), revision = String(repeating: "b", count: 40)
    var metadata: [String: Any] = ["id": "bartowski/Qwen3.8-4B-GGUF", "sha": revision,
        "lastModified": "2026-10-24T00:00:00Z", "private": false, "gated": false,
        "gguf": ["architecture": "qwen35", "total": 4_000_000_000, "context_length": 262144, "chat_template": "fixture-template"],
        "cardData": ["base_model": "Qwen/Qwen3.8-4B", "license": "apache-2.0"],
        "siblings": [["rfilename": "Qwen3.8-4B-Q4_K_M.gguf", "size": 3_000_000_000,
                      "lfs": ["sha256": hash, "size": 3_000_000_000]]]]
    guard let discovered = try SummaryModelDiscovery.option(JSONSerialization.data(withJSONObject: metadata)) else { throw LLMError("Metadata fixture was not discoverable") }
    check(discovered.isTrusted && discovered.id == "summary-" + hash && discovered.asset.url.path.contains("/resolve/\(revision)/"),
          "future model discovery pins exact revision, SHA256 and a safe content-addressed ID")
    check(discovered.version == "3.8" && discovered.parameterBillions == 4, "recommendation metadata comes from the model header")
    var alternate = discovered
    alternate.asset.sha256 = String(repeating: "c", count: 64)
    alternate.asset.id = "summary-" + alternate.asset.sha256!
    alternate.repository = "Qwen/Qwen3.8-4B-GGUF"
    alternate.asset.url = URL(string: "https://huggingface.co/\(alternate.repository)/resolve/\(revision)/\(alternate.filename)")!
    check(alternate.isTrusted && SummaryModelDiscovery.uniqueModels([discovered, alternate]).count == 1,
          "equivalent conversions from different publishers do not create indistinguishable picker rows")
    check(SummaryModelDiscovery.uniqueModels([discovered, alternate], selectedID: discovered.id).first?.id == discovered.id,
          "deduplication preserves the active pinned download rather than silently selecting a different conversion")
    let eightGB: UInt64 = 8 * 1_024 * 1_024 * 1_024
    check(SummaryModelFit.fits(.current, memoryBytes: eightGB), "the measured 4B default remains eligible on an 8 GB Mac")
    var large = discovered
    large.parameterBillions = 9; large.asset.sizeBytes = 5_800_000_000
    check(!SummaryModelFit.fits(large, memoryBytes: eightGB) && SummaryModelFit.fits(large, memoryBytes: eightGB * 2),
          "memory recommendations include inference and OS headroom rather than weights alone")
    check(SummaryModelFit.ranked([.current, discovered], memoryBytes: eightGB).first?.id == discovered.id,
          "a newer comparable model can be discovered without an app catalog release")
    var unsupported = discovered; unsupported.architecture = "future-architecture"
    check(SummaryModelFit.ranked([unsupported, .current], memoryBytes: eightGB).first?.id == SummaryModelCatalog.defaultID,
          "an unrecognized architecture does not outrank a known compatible profile")
    var unsafe = discovered
    unsafe.asset.url = URL(string: "https://example.invalid/arbitrary-model.gguf")!
    check(!unsafe.isTrusted, "catalog entries cannot redirect downloads to arbitrary publishers or hosts")
    unsafe = discovered; unsafe.asset.id = "../../settings"
    check(!unsafe.isTrusted, "model IDs cannot escape the model cache")
    metadata["siblings"] = [["rfilename": "Qwen3.8-4B-Q4_K_M.gguf", "size": 3_000_000_000]]
    check(try SummaryModelDiscovery.option(JSONSerialization.data(withJSONObject: metadata)) == nil,
          "assets without LFS integrity metadata are not offered")
    metadata["siblings"] = [["rfilename": "Qwen3.8-4B-Q4_K_M-00001-of-00003.gguf", "size": 3_000_000_000,
                             "lfs": ["sha256": hash, "size": 3_000_000_000]]]
    check(try SummaryModelDiscovery.option(JSONSerialization.data(withJSONObject: metadata)) == nil,
          "incomplete split models are not presented as standalone downloads")

    var events: [String] = []
    let warning = try await ModelReplacement.perform(prepare: { events.append("download + verify + local check") },
        activate: { events.append("persist selected model") }, removePrevious: { events.append("delete old weights") }, discardNew: { events.append("rollback") })
    check(warning == nil && events == ["download + verify + local check", "persist selected model", "delete old weights"],
          "replacement removes old bytes only after a tested model and selection are durable")
    events = []
    do {
        _ = try await ModelReplacement.perform(prepare: { events.append("failed check"); throw LLMError("Unsupported runtime") },
            activate: { events.append("activate") }, removePrevious: { events.append("delete old") }, discardNew: { events.append("discard failed new download") })
        check(false, "failed model check must abort")
    } catch {
        check(events == ["failed check", "discard failed new download"], "failed checks preserve the active model and discard only the failed replacement")
    }
    events = []
    do {
        _ = try await ModelReplacement.perform(prepare: { events.append("verified") },
            activate: { throw LLMError("Settings save failed") }, removePrevious: { events.append("delete old") }, discardNew: { events.append("rollback") })
        check(false, "failed activation must abort")
    } catch { check(events == ["verified", "rollback"], "a failed settings commit cannot delete the previous model") }
    events = []
    let cleanup = try await ModelReplacement.perform(prepare: {}, activate: { events.append("new selected") },
        removePrevious: { throw LLMError("Disk is read-only") }, discardNew: { events.append("discard") })
    check(cleanup != nil && events == ["new selected"], "cleanup failure preserves the new working selection and reports leftover old bytes")
    events = []
    let cancelledSwitch = Task {
        do {
            _ = try await ModelReplacement.perform(prepare: { try await Task.sleep(nanoseconds: 1_000_000_000) },
                activate: { events.append("activate") }, removePrevious: { events.append("delete old") }, discardNew: { events.append("discard new") })
        } catch is CancellationError {} catch { check(false, "unexpected switch cancellation error") }
    }
    cancelledSwitch.cancel()
    await cancelledSwitch.value
    check(events == ["discard new"], "cancelling replacement cannot activate it or remove the working model")

    let blockedURL = suiteRoot.appendingPathComponent("blocked-model-settings")
    try Data("not a directory".utf8).write(to: blockedURL)
    let failedStore = SettingsStore(url: blockedURL.appendingPathComponent("settings.json"))
    let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), settingsStore: failedStore, meetingStore: .inMemory())
    do {
        try vm.activateLocalSummaryModel(discovered.id, replacing: SummaryModelCatalog.defaultID)
        check(false, "model selection must fail when it cannot be saved")
    } catch {
        check(vm.settings.summaryModel == SummaryModelCatalog.defaultID && failedStore.load().summaryModel == SummaryModelCatalog.defaultID,
              "failed settings persistence leaves both in-memory and durable model selection unchanged")
    }
    let memorySettings = SettingsStore.inMemory()
    let activeVM = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), settingsStore: memorySettings, meetingStore: .inMemory())
    try activeVM.activateLocalSummaryModel(discovered.id, replacing: SummaryModelCatalog.defaultID)
    check(memorySettings.load().summaryModel == discovered.id, "successful model activation is durable before cleanup")
    activeVM.updateSettings { $0.summaryBackend = .openai }
    activeVM.updateSettings { $0.summaryBackend = .localModel }
    check(activeVM.settings.summaryModel == discovered.id && memorySettings.load().lastLocalSummaryModel == discovered.id,
          "switching providers remembers the downloaded model instead of restoring deleted default weights")
    do {
        try activeVM.activateLocalSummaryModel(SummaryModelCatalog.defaultID, replacing: "stale-model")
        check(false, "stale activation must fail")
    } catch { check(activeVM.settings.summaryModel == discovered.id, "a stale replacement cannot override a newer selection") }
} catch { check(false, "model replacement: \(error)") }

section("downloaded local model contracts and legacy settings")
do {
    check(WhisperCatalog.selectable.allSatisfy { $0.sha256?.count == 64 && $0.url.path.contains("5359861") }, "Whisper production models pin a revision and SHA256")
    check(SummaryModelCatalog.all.allSatisfy { $0.sha256?.count == 64 }, "summary production model has a pinned checksum")
    check(SummaryModelCatalog.contextTokens == 8192 && SummaryModelCatalog.minimumMemoryBytes == 8 * 1024 * 1024 * 1024,
          "local summary profile bounds context and minimum memory")
    let savedApple = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"transcriptionBackend":"local","summaryBackend":"local"}"#.utf8))
    check(savedApple.transcriptionBackend == .local && savedApple.summaryBackend == .local && savedApple.summaryModel.isEmpty,
          "saved Apple choices remain usable after the local-model pivot")
    let configured = AppSettings(transcriptionVocabulary: "Tymlos\nParatek\nLEO Pharma")
    let roundTrip = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(configured))
    check(roundTrip == configured, "new local choices and pharmaceutical vocabulary survive serialization")
    let fake = FakeHTTP(status: 200, body: Data(#"{"choices":[{"finish_reason":"stop","message":{"content":"{\"overall\":\"Audit findings\",\"key_points\":[\"Priority P0\"],\"decisions\":[],\"action_items\":[\"Alex: repair redirects Friday\"]}"}}]}"#.utf8))
    let result = try await LocalJSONSummarizer(model: SummaryModelCatalog.defaultID, http: fake)
        .summarize(segments: [TranscriptSegment(speaker: "Alex", text: "Repair redirects Friday; P0.")], title: "Audit")
    check(result.actionItems == ["Alex: repair redirects Friday"] && result.model == SummaryModelCatalog.defaultID,
          "local JSON endpoint returns structured actions with model provenance")
    let request = try JSONSerialization.jsonObject(with: fake.lastRequest!.body!) as! [String: Any]
    check(request["response_format"] != nil && (request["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"] == false,
          "local endpoint constrains the JSON schema and disables hidden reasoning")
    check(fake.lastRequest!.headers["Authorization"] == nil && request["cache_prompt"] as? Bool == false,
          "private local endpoint uses no provider key or persistent prompt cache")
} catch { check(false, "local model contracts: \(error)") }

// MARK: - Phase 7: long-recording transcript cap (pure)
section("long recording: transcript cap keeps the LLM prompt bounded")
check(Summary.defaultTranscriptBudget > 60_000, "default transcript budget is generous")

// Short transcripts pass through unchanged.
let capShort = "Alice: kickoff\nBob: great"
check(Summary.fitTranscript(capShort) == capShort, "short transcript is untouched")
check(Summary.fitTranscript(capShort, budget: 10_000) == capShort, "short transcript untouched under an explicit budget")

// A very long transcript is capped to the budget, keeps the opening + closing,
// and marks the omission in between.
let capLong = String(repeating: "speaker line of speech\n", count: 20_000)
let capCapped = Summary.fitTranscript(capLong, budget: 10_000)
check(capCapped.count <= 10_000, "capped transcript is within the budget")
check(capCapped.contains("middle of transcript omitted"), "capped transcript marks the omission")
check(capCapped.hasPrefix("speaker line"), "capped transcript keeps the opening")
check(capCapped.hasSuffix("speech\n"), "capped transcript keeps the closing")

// The cap is applied inside the real summarizer request, not just the pure fn.
final class CapProbeHTTP: HTTPClient {
    var lastBody: Data?
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        lastBody = request.body
        return HTTPResponse(statusCode: 200, body: Data(#"{"choices":[{"message":{"content":"{\"overall\":\"ok\"}"}}]}"#.utf8))
    }
}
do {
    let capProbe = CapProbeHTTP()
    let capOai = OpenAISummarizer(model: "gpt-4o-mini", apiKey: { "k" }, http: capProbe)
    let capBig = (0..<20_000).map { TranscriptSegment(speaker: "S\($0)", text: "a line of speech about the project") }
    _ = try await capOai.summarize(segments: capBig, title: "Long meeting")
    let capSent = String(data: capProbe.lastBody ?? Data(), encoding: .utf8) ?? ""
    check(capSent.contains("middle of transcript omitted"), "summarizer request is capped for a very long transcript")
    check(capSent.contains("S0"), "capped request keeps the opening segment")
    check(capSent.contains("S19999"), "capped request keeps the closing segment")
} catch {
    check(false, "cap probe: \(error)")
}

// --- Warning: the user is told the summary is a partial view ---

// transcriptFits predicate: short fits, long doesn't.
check(Summary.transcriptFits("short"), "short transcript fits")
check(!Summary.transcriptFits(String(repeating: "x", count: 200_000)), "very long transcript does not fit")

// parse records the flag when told the transcript was capped.
let capFlagged = Summary.parse(#"{"overall":"o"}"#, transcriptWasCapped: true)
check(capFlagged.transcriptWasCapped, "parse records transcriptWasCapped=true")
let capNotFlagged = Summary.parse(#"{"overall":"o"}"#)
check(!capNotFlagged.transcriptWasCapped, "parse defaults transcriptWasCapped=false")

// The summarizer sets the flag for a very long transcript and clears it for a short one.
final class CapFlagProbe: HTTPClient {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        return HTTPResponse(statusCode: 200, body: Data(#"{"choices":[{"message":{"content":"{\"overall\":\"ok\"}"}}]}"#.utf8))
    }
}
do {
    let capFlagLong = (0..<20_000).map { TranscriptSegment(speaker: "S\($0)", text: "a line of speech about the project") }
    let capFlagShort = [TranscriptSegment(speaker: "S", text: "hi")]
    let capLongOut = try await OpenAISummarizer(model: "m", apiKey: { "k" }, http: CapFlagProbe()).summarize(segments: capFlagLong, title: "T")
    check(capLongOut.transcriptWasCapped, "summarizer flags a very long transcript as capped")
    let capShortOut = try await OpenAISummarizer(model: "m", apiKey: { "k" }, http: CapFlagProbe()).summarize(segments: capFlagShort, title: "T")
    check(!capShortOut.transcriptWasCapped, "summarizer leaves a short transcript uncapped")
} catch {
    check(false, "cap flag probe: \(error)")
}

// summaryText() carries the partial-view note when capped, and omits it otherwise.
let capNoteMeeting = Meeting(title: "M", startedAt: .init(timeIntervalSince1970: 0), createdAt: .init(timeIntervalSince1970: 0), lastActivityAt: .init(timeIntervalSince1970: 0),
    summary: MeetingSummary(overall: "did things", transcriptWasCapped: true))
check(capNoteMeeting.summaryText().contains("opening and closing"), "summaryText carries the partial-view note when capped")
check(capNoteMeeting.summaryText().contains("did things"), "summaryText still includes the overall line")
let capNoNoteMeeting = Meeting(title: "M", startedAt: .init(timeIntervalSince1970: 0), createdAt: .init(timeIntervalSince1970: 0), lastActivityAt: .init(timeIntervalSince1970: 0),
    summary: MeetingSummary(overall: "did things"))
check(!capNoNoteMeeting.summaryText().contains("opening and closing"), "summaryText omits the note when not capped")

// Lenient decode: a stored summary from an older build (no field) loads as uncapped.
do {
    let capOldJSON = #"{"overall":"o","keyPoints":[],"decisions":[],"actionItems":[],"generatedAt":0,"model":""}"#.data(using: .utf8)!
    let capOld = try JSONDecoder().decode(MeetingSummary.self, from: capOldJSON)
    check(!capOld.transcriptWasCapped, "old stored summary loads with transcriptWasCapped=false")
    // Round-trip: a capped summary encodes + decodes with the flag intact.
    let capRound = MeetingSummary(overall: "o", transcriptWasCapped: true)
    let capRoundData = try JSONEncoder().encode(capRound)
    let capRoundBack = try JSONDecoder().decode(MeetingSummary.self, from: capRoundData)
    check(capRoundBack.transcriptWasCapped, "capped flag survives an encode/decode round-trip")
} catch {
    check(false, "cap decode: \(error)")
}

// MARK: - Phase 4: Deepgram transcriber parses diarized words
section("cloud: deepgram transcriber parses speaker words")
do {
    let body = Data(#"""
    {"results":{"channels":[{"alternatives":[{"transcript":"hi there",
      "words":[
        {"word":"hi","start":0.0,"dur":0.5,"speaker":"1"},
        {"word":"there","start":0.6,"dur":0.5,"speaker":"1"},
        {"word":"hello","start":3.0,"dur":0.5,"speaker":"2"}
      ]}]}]}}
    """#.utf8)
    let http = FakeHTTP(status: 200, body: body)
    let dg = DeepgramTranscriber(apiKey: { "dg-key" }, http: http)
    let dgFile = FileManager.default.temporaryDirectory.appendingPathComponent("dg-audio-\(UUID().uuidString).wav")
    try Data(count: 1024).write(to: dgFile)
    defer { try? FileManager.default.removeItem(at: dgFile) }
    let segs = try await dg.transcribe(audio: CapturedAudio(fileURLs: [.mic: dgFile]), language: "en")
    check(segs.count == 2, "groups consecutive words into 2 speaker segments")
    check(segs[0].text == "hi there", "first segment joins same-speaker words")
    check(segs[1].text == "hello", "second segment is the other speaker")
    check(segs[0].startOffset == 0.0 && segs[0].endOffset == 1.1, "first segment timing spans its words")

    // Missing key → clear error.
    let noKeyDg = DeepgramTranscriber(apiKey: { nil }, http: FakeHTTP(status: 200, body: Data()))
    do {
        _ = try await noKeyDg.transcribe(audio: CapturedAudio(), language: "en")
        check(false, "missing key should throw")
    } catch let e as DeepgramError {
        check(e.message.contains("Deepgram"), "missing Deepgram key surfaces a clear error")
    } catch {
        check(false, "missing key threw wrong error: \(error)")
    }
} catch {
    check(false, "deepgram: \(error)")
}

// MARK: - Phase 7: long-meeting hardening — retry policy (pure)
section("http retry: pure policy decides which failures are worth retrying")
do {
    // Transient server / rate-limit statuses are retriable.
    check(HTTPRetryPolicy.isRetryable(HTTPError.badStatus(429)), "429 (rate limited) is retriable")
    check(HTTPRetryPolicy.isRetryable(HTTPError.badStatus(500)), "500 is retriable")
    check(HTTPRetryPolicy.isRetryable(HTTPError.badStatus(502)), "502 is retriable")
    check(HTTPRetryPolicy.isRetryable(HTTPError.badStatus(503)), "503 is retriable")
    check(HTTPRetryPolicy.isRetryable(HTTPError.badStatus(504)), "504 is retriable")

    // Client errors and other HTTP errors are NOT retriable — retrying just wastes a round trip.
    check(!HTTPRetryPolicy.isRetryable(HTTPError.badStatus(400)), "400 is not retriable")
    check(!HTTPRetryPolicy.isRetryable(HTTPError.badStatus(401)), "401 (bad key) is not retriable")
    check(!HTTPRetryPolicy.isRetryable(HTTPError.badStatus(404)), "404 is not retriable")
    check(!HTTPRetryPolicy.isRetryable(HTTPError.noBody), "noBody is not retriable")
    check(!HTTPRetryPolicy.isRetryable(HTTPError.decoding("x")), "decoding is not retriable")

    // Transient network hiccups (timeouts, dropped connection) are retriable.
    check(HTTPRetryPolicy.isRetryable(URLError(.timedOut)), "URLError.timedOut is retriable")
    check(HTTPRetryPolicy.isRetryable(URLError(.networkConnectionLost)), "connection lost is retriable")
    check(HTTPRetryPolicy.isRetryable(URLError(.notConnectedToInternet)), "no network is retriable")
    check(HTTPRetryPolicy.isRetryable(URLError(.cannotConnectToHost)), "cannot connect is retriable")

    // A non-transient URLError (bad server response, user cancellation) is not retriable.
    check(!HTTPRetryPolicy.isRetryable(URLError(.badURL)), "bad URL is not retriable")
    check(!HTTPRetryPolicy.isRetryable(URLError(.badServerResponse)), "bad server response is not retriable")
    check(!HTTPRetryPolicy.isRetryable(URLError(.cancelled)), "user cancellation is not retriable")

    // An unrelated error type is never retriable.
    struct PlainError: Error {}
    check(!HTTPRetryPolicy.isRetryable(PlainError()), "unknown error is not retriable")

    // The generous defaults are sensible for long meetings.
    check(HTTPRetryPolicy.defaultMaxAttempts >= 2, "default allows at least one retry")
    check(HTTPRetryPolicy.defaultRequestTimeout > 60, "default request timeout beats URLSession.shared's 60s")
}

// MARK: - Phase 7: long-meeting hardening — retrying client (decorator)
section("http retry: decorator retries transient failures, respects the cap, never retries 4xx")
do {
    final class ScriptedHTTP: HTTPClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        let outcomes: [Result<HTTPResponse, Error>]
        init(outcomes: [Result<HTTPResponse, Error>]) { self.outcomes = outcomes }
        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            lock.lock(); let idx = min(_calls, outcomes.count - 1); _calls += 1; lock.unlock()
            switch outcomes[idx] {
            case .success(let r): return r
            case .failure(let e): throw e
            }
        }
    }

    // --- success after two transient 503s → 3 calls, returns the 200 ---
    let okBody = Data(#"{"ok":true}"#.utf8)
    let flaky = ScriptedHTTP(outcomes: [
        .failure(HTTPError.badStatus(503)),
        .failure(HTTPError.badStatus(503)),
        .success(HTTPResponse(statusCode: 200, body: okBody)),
    ])
    let flakyClient = RetryingHTTPClient(inner: flaky, backoffDelay: 0)
    let flakyResp = try await flakyClient.send(HTTPRequest(url: URL(string: "https://example.com")!))
    check(flakyResp.statusCode == 200, "flaky: returns the eventual success")
    check(flaky.calls == 3, "flaky: took exactly 3 attempts (2 failures + 1 success)")

    // --- succeeds on the first try → exactly one call, no wasted retry ---
    let oneShot = ScriptedHTTP(outcomes: [.success(HTTPResponse(statusCode: 200, body: okBody))])
    let oneShotClient = RetryingHTTPClient(inner: oneShot, backoffDelay: 0)
    _ = try await oneShotClient.send(HTTPRequest(url: URL(string: "https://example.com")!))
    check(oneShot.calls == 1, "one-shot: a clean success is not retried")

    // --- transient URLError (timeout) then success → retried ---
    let timeoutThenOk = ScriptedHTTP(outcomes: [
        .failure(URLError(.timedOut)),
        .success(HTTPResponse(statusCode: 200, body: okBody)),
    ])
    let timeoutClient = RetryingHTTPClient(inner: timeoutThenOk, backoffDelay: 0)
    let timeoutResp = try await timeoutClient.send(HTTPRequest(url: URL(string: "https://example.com")!))
    check(timeoutResp.statusCode == 200, "timeout: recovers after a transient timeout")
    check(timeoutThenOk.calls == 2, "timeout: one retry then success")

    // --- cap respected: 503 forever → exactly maxAttempts calls, then throws ---
    let always503 = ScriptedHTTP(outcomes: [.failure(HTTPError.badStatus(503))])
    let capped = RetryingHTTPClient(inner: always503, maxAttempts: 3, backoffDelay: 0)
    do {
        _ = try await capped.send(HTTPRequest(url: URL(string: "https://example.com")!))
        check(false, "cap: should have thrown after exhausting retries")
    } catch let e as HTTPError {
        check(e == .badStatus(503), "cap: rethrows the last transient error")
        check(always503.calls == 3, "cap: stopped at exactly maxAttempts (3) calls")
    } catch {
        check(false, "cap: threw the wrong error: \(error)")
    }

    // --- a 4xx is never retried, even if more attempts remain ---
    let client401 = ScriptedHTTP(outcomes: [.failure(HTTPError.badStatus(401))])
    let noRetry = RetryingHTTPClient(inner: client401, maxAttempts: 5, backoffDelay: 0)
    do {
        _ = try await noRetry.send(HTTPRequest(url: URL(string: "https://example.com")!))
        check(false, "401: should have thrown")
    } catch let e as HTTPError {
        check(e == .badStatus(401), "401: rethrows the client error")
        check(client401.calls == 1, "401: a client error is never retried (exactly 1 call)")
    } catch {
        check(false, "401: threw the wrong error: \(error)")
    }
} catch {
    check(false, "http retry: \(error)")
}

// MARK: - Settings: updateSettings persists to disk

section("updateSettings persists to settings.json")
RecordingsDirectory.baseDirectory = {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-settings-\(UUID().uuidString)", isDirectory: true)
}
do {
    let settingsURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("t_settings_\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: settingsURL) }

    let store = SettingsStore(url: settingsURL)
    let capDir = RecordingsDirectory.base()
    var vm = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: capDir),
        processor: FakeProcessor(),
        settings: AppSettings(),
        settingsStore: store
    )

    check(vm.settings.transcriptionBackend == .whisper, "default backend is Whisper")
    vm.updateSettings { $0.transcriptionBackend = .deepgram }
    vm.updateSettings { $0.summaryBackend = .anthropic }
    vm.updateSettings { $0.keepAudioAfterSummary = true }
    vm.updateSettings { $0.language = "fr" }

    check(vm.settings.transcriptionBackend == .deepgram, "in-memory backend updated")
    check(vm.settings.summaryBackend == .anthropic, "in-memory summary backend updated")
    check(vm.settings.keepAudioAfterSummary == true, "in-memory retention updated")
    check(vm.settings.language == "fr", "in-memory language updated")

    // A fresh store reading the same file sees the changes (persisted).
    let reloaded = SettingsStore(url: settingsURL).load()
    check(reloaded.transcriptionBackend == .deepgram, "backend persisted to disk")
    check(reloaded.summaryBackend == .anthropic, "summary backend persisted to disk")
    check(reloaded.keepAudioAfterSummary == true, "retention persisted to disk")
    check(reloaded.language == "fr", "language persisted to disk")
} catch {
    check(false, "updateSettings: \(error)")
}

// MARK: - Settings: processor factory is consulted with live settings

section("runPipeline rebuilds the pipeline from current settings (factory seam)")
RecordingsDirectory.baseDirectory = {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-factory-\(UUID().uuidString)", isDirectory: true)
}
do {
    // A processor that reports which backend it was built for, so we can assert
    // the factory saw the *current* settings at run time.
    final class BackendTagProcessor: MeetingProcessor, @unchecked Sendable {
        let tag: String
        init(tag: String) { self.tag = tag }
        func process(meeting: Meeting, audio: CapturedAudio,
                     report: @Sendable (ProcessingProgress) -> Void) async throws -> ProcessedResult {
            return ProcessedResult(
                segments: [TranscriptSegment(speaker: "Speaker 1", text: "hi", startOffset: 0, endOffset: 1)],
                summary: MeetingSummary(overall: "built for \(tag)")
            )
        }
    }

    let capDir = RecordingsDirectory.base()
    var vm = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: capDir),
        processor: BackendTagProcessor(tag: "initial"),
        settings: AppSettings(),
        // Factory rebuilds from the settings it is handed at run time.
        processorFactory: { settings in
            BackendTagProcessor(tag: settings.transcriptionBackend == .deepgram ? "deepgram" : "local")
        }
    )

    let m = await vm.startAsync(title: "factory test")
    await vm.stopAsync()   // stopAsync runs the pipeline (via the factory)
    check(vm.meetings.first(where: { $0.id == m.id })?.status == .summarized,
          "pipeline succeeded via factory")

    // The factory was consulted (not the fixed initial processor), because the
    // default settings backend is .local → tag "local", not "initial".
    check(vm.meetings.first(where: { $0.id == m.id })?.summary?.overall == "built for local",
          "factory saw current settings (local), not the fixed initial processor")

    // Now flip the backend in settings and run again: the factory must see it.
    vm.updateSettings { $0.transcriptionBackend = .deepgram }
    let m2 = await vm.startAsync(title: "factory test 2")
    await vm.stopAsync()
    check(vm.meetings.first(where: { $0.id == m2.id })?.status == .summarized,
          "second pipeline succeeded via factory")
    check(vm.meetings.first(where: { $0.id == m2.id })?.summary?.overall == "built for deepgram",
          "factory saw the *updated* backend (deepgram) after a settings change")
} catch {
    check(false, "factory seam: \(error)")
}

// MARK: - Pure text rendering (summaryText / transcriptText)
section("summaryText / transcriptText render deterministically")
do {
    let full = Meeting(
        title: "T",
        startedAt: Date(timeIntervalSince1970: 0),
        createdAt: Date(timeIntervalSince1970: 0),
        lastActivityAt: Date(timeIntervalSince1970: 0),
        transcript: [
            TranscriptSegment(speaker: "Alice", text: "Hello"),
            TranscriptSegment(speaker: "Bob", text: "Hi Alice")
        ],
        summary: MeetingSummary(
            overall: "We shipped it.",
            keyPoints: ["Point one", "Point two"],
            decisions: ["Ship on Friday"],
            actionItems: ["Write docs"]
        )
    )

    let st = full.summaryText()
    check(st.hasPrefix("We shipped it."), "summaryText starts with overall")
    check(st.contains("Key points:"), "summaryText has key points header")
    check(st.contains("• Point one"), "summaryText bullets key points")
    check(st.contains("Decisions:") && st.contains("• Ship on Friday"), "summaryText has decisions")
    check(st.contains("Action items:") && st.contains("• Write docs"), "summaryText has action items")

    // Sections that are empty must not appear.
    let minimal = Meeting(
        title: "M",
        startedAt: Date(timeIntervalSince1970: 0),
        createdAt: Date(timeIntervalSince1970: 0),
        lastActivityAt: Date(timeIntervalSince1970: 0),
        summary: MeetingSummary(overall: "Just a line.")
    )
    check(minimal.summaryText() == "Just a line.",
          "summaryText omits empty sections")

    // No summary at all → empty string.
    let none = Meeting(
        title: "N",
        startedAt: Date(timeIntervalSince1970: 0),
        createdAt: Date(timeIntervalSince1970: 0),
        lastActivityAt: Date(timeIntervalSince1970: 0)
    )
    check(none.summaryText() == "", "summaryText empty when no summary")

    // Transcript rendering: "Speaker: text" per line, joined by newline.
    let tt = full.transcriptText()
    check(tt == "[Alice] Hello\n[Bob] Hi Alice", "transcriptText renders speaker: text lines")
    check(none.transcriptText() == "", "transcriptText empty when no transcript")
}

// MARK: - Integration: real pipeline → real store → copyable text
section("integration: pipeline result renders through the real store + text helpers")
do {
    // A realistic pipeline result: two speakers, a full structured summary.
    let realistic = ProcessedResult(
        segments: [
            TranscriptSegment(speaker: "Alice", text: "Let's lock the roadmap."),
            TranscriptSegment(speaker: "Bob", text: "Ship settings first.")
        ],
        summary: MeetingSummary(
            overall: "Aligned on the roadmap; settings is priority one.",
            keyPoints: ["Settings first", "e2e demo deferred"],
            decisions: ["Ship settings before beta"],
            actionItems: ["Alice to write the spec"]
        )
    )

    let capDir2 = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-int-\(UUID().uuidString)")
    RecordingsDirectory.baseDirectory = { capDir2 }

    // Real VM, real FakeProcessor, real MeetingStore (a real file on disk).
    let file2 = capDir2.appendingPathComponent("meetings.json")
    let settings2 = AppSettings(keepTranscriptAfterSummary: true) // keep transcript
    let vm2 = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: capDir2),
        processor: FakeProcessor(result: realistic),
        settings: settings2,
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore(url: file2)
    )
    let im = await vm2.startAsync(title: "Integration meeting")
    await vm2.stopAsync()   // runs the real pipeline through the real engine

    // 1. The pipeline succeeded and the meeting is summarized.
    let got = vm2.meetings.first(where: { $0.id == im.id })
    check(got?.status == .summarized, "integration: pipeline summarized the meeting")

    // 2. summaryText() renders the REAL pipeline's structured summary.
    let st2 = got?.summaryText() ?? ""
    check(st2.hasPrefix("Aligned on the roadmap; settings is priority one."),
          "integration: summaryText starts with the real overall")
    check(st2.contains("Key points:") && st2.contains("• Settings first"),
          "integration: summaryText renders the real key points")
    check(st2.contains("Decisions:") && st2.contains("• Ship settings before beta"),
          "integration: summaryText renders the real decisions")
    check(st2.contains("Action items:") && st2.contains("• Alice to write the spec"),
          "integration: summaryText renders the real action items")

    // 3. Because keepTranscript is on, the transcript is retained and its
    //    text matches exactly what the detail pane would show / copy.
    let tt2 = got?.transcriptText() ?? ""
    check(tt2 == "[Alice] Let's lock the roadmap.\n[Bob] Ship settings first.",
          "integration: retained transcriptText matches the real segments")

    // 4. The same meeting, re-loaded from disk by a FRESH store, renders
    //    identically — proving the copyable text is stable across the
    //    persistence boundary the detail pane actually reads from.
    let reloaded = MeetingStore(url: file2).load().first(where: { $0.id == im.id })
    check(reloaded?.summaryText() == st2, "integration: summaryText stable across store reload")
    check(reloaded?.transcriptText() == tt2, "integration: transcriptText stable across store reload")

    // 5. The delete action removes the meeting from the real store + disk.
    vm2.delete(id: im.id)
    check(vm2.meetings.isEmpty, "integration: delete removes the meeting from the VM")
    check(MeetingStore(url: file2).load().isEmpty,
          "integration: delete persists to disk (real store now empty)")
} catch {
    check(false, "integration: \(error)")
}

// MARK: - Integration: default retention + retry render (detail-pane acceptance)
section("integration: default retention clears transcript; retry then renders summary")
do {
    let realistic2 = ProcessedResult(
        segments: [TranscriptSegment(speaker: "Alice", text: "default path")],
        summary: MeetingSummary(overall: "Default-retention result.", keyPoints: ["kp"])
    )

    // --- 1. DEFAULT retention (keepTranscript=false, the product's promise) ---
    // The transcript must be cleared after summarizing, so transcriptText() is
    // empty (detail pane hides the transcript section) while summaryText()
    // still renders the summary.
    let dDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-def-\(UUID().uuidString)")
    RecordingsDirectory.baseDirectory = { dDir }
    let dFile = dDir.appendingPathComponent("meetings.json")
    let dvm = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: dDir),
        processor: FakeProcessor(result: realistic2),
        settings: AppSettings(),                       // keepTranscriptAfterSummary = false
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore(url: dFile)
    )
    let dm = await dvm.startAsync(title: "Default retention")
    await dvm.stopAsync()
    let dgot = dvm.meetings.first(where: { $0.id == dm.id })
    check(dgot?.status == .summarized, "default: summarized")
    check(dgot?.transcript.isEmpty == true, "default: transcript cleared (product promise)")
    check((dgot?.transcriptText() ?? "") == "", "default: transcriptText empty → pane hides transcript")
    check((dgot?.summaryText() ?? "").hasPrefix("Default-retention result."),
          "default: summaryText still renders the summary")
    // And it is stable across the persistence boundary.
    let dReload = MeetingStore(url: dFile).load().first(where: { $0.id == dm.id })
    check(dReload?.transcript.isEmpty == true, "default: cleared transcript persists as empty")
    check((dReload?.summaryText() ?? "") == (dgot?.summaryText() ?? ""),
          "default: summaryText stable across store reload")

    // --- 2. RETRY then render (the detail pane's failed → retry → summary flow) ---
    // Session A: the pipeline throws → the meeting is failed, NO summary, so
    // summaryText() is empty (the pane shows the failed/error state).
    let rDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-retr-\(UUID().uuidString)")
    RecordingsDirectory.baseDirectory = { rDir }
    let rFile = rDir.appendingPathComponent("meetings.json")
    let rvm = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: rDir),
        processor: FakeProcessor(shouldThrow: ModelError.notFound("whisper-base")),
        settings: AppSettings(),
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore(url: rFile)
    )
    let rm = await rvm.startAsync(title: "Will retry")
    await rvm.stopAsync()
    let rfailed = rvm.meetings.first(where: { $0.id == rm.id })
    check(rfailed?.status == .failed, "retry: meeting is failed after a throwing pipeline")
    check((rfailed?.summaryText() ?? "") == "", "retry: no summary yet → summaryText empty (pane shows error)")

    // Session B: the user fixes the backend (now a working processor) and
    // retries. The detail pane's Retry button calls vm.retry(id:).
    let rvm2 = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: rDir),
        processor: FakeProcessor(result: realistic2),
        settings: AppSettings(),
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore(url: rFile)   // loads the failed meeting from disk
    )
    let loadedFailed = rvm2.meetings.first(where: { $0.id == rm.id })
    check(loadedFailed?.status == .failed, "retry: failed meeting loaded from disk")
    let retried = await rvm2.retry(id: rm.id)
    check(retried, "retry: vm.retry(id:) reports success")
    let rdone = rvm2.meetings.first(where: { $0.id == rm.id })
    check(rdone?.status == .summarized, "retry: now summarized")
    check((rdone?.summaryText() ?? "").hasPrefix("Default-retention result."),
          "retry: summaryText now renders the summary after a successful retry")
} catch {
    check(false, "default-retention/retry: \(error)")
}

// MARK: - Orphan recording-directory sweep (Phase 7.1)
section("recording folders: sortable start dates and compatible cleanup")
do {
    let root = suiteRoot.appendingPathComponent("dated-folders", isDirectory: true)
    let previousRoot = RecordingsDirectory.baseDirectory
    RecordingsDirectory.baseDirectory = { root }
    defer {
        RecordingsDirectory.baseDirectory = previousRoot
        try? FileManager.default.removeItem(at: root)
    }
    let utc = TimeZone(secondsFromGMT: 0)!
    let start = ISO8601DateFormatter().date(from: "2026-10-23T09:05:00Z")!
    let meeting = Meeting(title: "Dated", startedAt: start, createdAt: start, lastActivityAt: start)
    let dated = RecordingsDirectory.forMeeting(meeting, timeZone: utc)
    check(dated.lastPathComponent == "20261023-0905-\(meeting.id.uuidString)", "folder uses the meeting start date and a unique ID")
    let sameMinute = Meeting(title: "Another", startedAt: start, createdAt: start, lastActivityAt: start)
    check(RecordingsDirectory.forMeeting(sameMinute, timeZone: utc) != dated, "meetings in the same minute have distinct folders")
    let next = Meeting(title: "Later", startedAt: start.addingTimeInterval(60), createdAt: start, lastActivityAt: start)
    check(dated.lastPathComponent < RecordingsDirectory.forMeeting(next, timeZone: utc).lastPathComponent,
          "folder names sort chronologically")
    let offset = RecordingsDirectory.forMeeting(meeting, timeZone: TimeZone(secondsFromGMT: 3600)!)
    check(offset.lastPathComponent.hasPrefix("20261023-1005-"), "folder time uses the selected local timezone")
    let yearEnd = ISO8601DateFormatter().date(from: "2021-01-01T00:05:00Z")!
    let newYear = Meeting(title: "New Year", startedAt: yearEnd, createdAt: yearEnd, lastActivityAt: yearEnd)
    check(RecordingsDirectory.forMeeting(newYear, timeZone: utc).lastPathComponent.hasPrefix("20210101-0005-"),
          "folder year is the calendar year, including near New Year")

    try FileManager.default.createDirectory(at: dated, withIntermediateDirectories: true)
    let audio = dated.appendingPathComponent("mic.wav")
    try Data("retryable audio".utf8).write(to: audio)
    let staleSpeakerAudio = dated.appendingPathComponent(CapturedAudio.speakerAudioFileName)
    try Data("transient voice analysis audio".utf8).write(to: staleSpeakerAudio)
    let empty = RecordingsDirectory.forMeeting(sameMinute, timeZone: utc)
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    let orphan = RecordingsDirectory.forMeeting(next, timeZone: utc)
    try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
    try Data("orphan audio".utf8).write(to: orphan.appendingPathComponent("mic.wav"))
    let foreign = root.appendingPathComponent("notes-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
    let invalid = root.appendingPathComponent("20261023-0905-not-a-meeting")
    try FileManager.default.createDirectory(at: invalid, withIntermediateDirectories: true)
    let artifacts = MeetingArtifacts()
    let swept = Set(artifacts.sweep(liveIDs: [meeting.id, sameMinute.id]).map(\.lastPathComponent))
    check(swept == Set([empty.lastPathComponent, orphan.lastPathComponent]), "sweep removes dated orphans and empty folders while preserving live audio and foreign folders")
    check(!FileManager.default.fileExists(atPath: staleSpeakerAudio.path) && FileManager.default.fileExists(atPath: audio.path),
          "startup removes interrupted speaker analysis from live meeting folders while preserving original audio")
    try artifacts.removeEmptyDirectory(for: meeting.id)
    check(FileManager.default.fileExists(atPath: audio.path), "empty-folder cleanup keeps retained dated audio")
    try artifacts.remove([audio])
    try artifacts.removeEmptyDirectory(for: meeting.id)
    check(!FileManager.default.fileExists(atPath: dated.path), "cleanup finds dated folders by ID without recomputing the timezone")

    // Discard handles both naming generations, including non-empty folders.
    let legacy = root.appendingPathComponent(meeting.id.uuidString, isDirectory: true)
    for dir in [legacy, offset] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: dir.appendingPathComponent("mic.wav"))
    }
    try artifacts.discard(meeting)
    check(!FileManager.default.fileExists(atPath: legacy.path) && !FileManager.default.fileExists(atPath: offset.path),
          "discard removes legacy and dated folders for the meeting")
    check(FileManager.default.fileExists(atPath: foreign.path) && FileManager.default.fileExists(atPath: invalid.path),
          "discard preserves unrecognized folder names")
} catch { check(false, "dated recording folders: \(error)") }

section("orphan sweep: pure decision + VM cleanup")
do {
    // --- 1. Pure decision: which dirs are orphans ---
    let base = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-sweep-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

    // A non-UUID dir (not ours) → never touched.
    let foreign = base.appendingPathComponent("not-a-uuid")
    try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)

    // A UUID dir with no live meeting → orphan.
    let dead = UUID()
    let deadDir = base.appendingPathComponent(dead.uuidString)
    try FileManager.default.createDirectory(at: deadDir, withIntermediateDirectories: true)
    try Data("stale audio".utf8).write(to: deadDir.appendingPathComponent("mic.wav"))

    // A UUID dir for a *live* meeting that is non-empty → kept (retryable audio).
    let live = UUID()
    let liveDir = base.appendingPathComponent(live.uuidString)
    try FileManager.default.createDirectory(at: liveDir, withIntermediateDirectories: true)
    try Data("live audio".utf8).write(to: liveDir.appendingPathComponent("mic.wav"))

    // A UUID dir for a *live* meeting that is empty → orphan (leftover).
    let liveEmpty = UUID()
    let liveEmptyDir = base.appendingPathComponent(liveEmpty.uuidString)
    try FileManager.default.createDirectory(at: liveEmptyDir, withIntermediateDirectories: true)

    let liveIDs: Set<UUID> = [live, liveEmpty]
    let orphans = Set(RecordingsDirectory.orphanDirectories(liveIDs: liveIDs, base: base).map(\.lastPathComponent))
    check(orphans.contains(deadDir.lastPathComponent), "sweep: dead UUID dir is an orphan")
    check(orphans.contains(liveEmptyDir.lastPathComponent), "sweep: live but empty dir is an orphan")
    check(!orphans.contains(liveDir.lastPathComponent), "sweep: live non-empty dir is KEPT (retryable)")
    check(!orphans.contains(foreign.lastPathComponent), "sweep: non-UUID dir is never touched")

    // --- 2. VM sweep actually removes the orphans and keeps the live one ---
    RecordingsDirectory.baseDirectory = { base }
    let liveNow = Date()
    let liveMeeting = Meeting(id: live, title: "Live", status: .failed,
                              startedAt: liveNow, createdAt: liveNow, lastActivityAt: liveNow,
                              audioFileURLs: [.mic: liveDir.appendingPathComponent("mic.wav")])
    let vm = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: base),
        processor: NoopProcessor(),
        settings: AppSettings(),
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore.inMemory(initial: [liveMeeting])
    )
    // The sweep runs in init; assert its effect on disk.
    check(!FileManager.default.fileExists(atPath: deadDir.path), "sweep: dead dir removed from disk")
    check(!FileManager.default.fileExists(atPath: liveEmptyDir.path), "sweep: live-empty dir removed from disk")
    check(FileManager.default.fileExists(atPath: liveDir.appendingPathComponent("mic.wav").path),
          "sweep: live non-empty dir's audio is preserved")
    check(FileManager.default.fileExists(atPath: foreign.path), "sweep: foreign dir untouched")

    // --- 3. Pipeline retention now removes the empty per-meeting dir ---
    // Drive a real pipeline to success (default retention) and confirm the
    // per-meeting directory is gone from disk, not just the audio files.
    let pDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-pipeline-dir-\(UUID().uuidString)")
    RecordingsDirectory.baseDirectory = { pDir }
    let pFile = pDir.appendingPathComponent("meetings.json")
    let pvm = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: pDir),
        processor: FakeProcessor(result: ProcessedResult(
            segments: [TranscriptSegment(speaker: "A", text: "hi")],
            summary: MeetingSummary(overall: "ok", keyPoints: ["p"])
        )),
        settings: AppSettings(),   // default retention: delete audio + transcript
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore(url: pFile)
    )
    let pm = await pvm.startAsync(title: "Pipeline dir cleanup")
    await pvm.stopAsync()
    let pMeeting = pvm.meetings.first(where: { $0.id == pm.id })
    check(pMeeting?.status == .summarized, "dir-cleanup: summarized")
    let pdir = RecordingsDirectory.forMeeting(pm)
    check(!FileManager.default.fileExists(atPath: pdir.path),
          "dir-cleanup: empty per-meeting dir removed after retention (no leak)")

    // --- 4. keepAudio=true → the dir survives (audio is retained) ---
    let kDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-keep-dir-\(UUID().uuidString)")
    RecordingsDirectory.baseDirectory = { kDir }
    let kFile = kDir.appendingPathComponent("meetings.json")
    var keepSettings = AppSettings()
    keepSettings.keepAudioAfterSummary = true
    let kvm = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: kDir),
        processor: FakeProcessor(result: ProcessedResult(
            segments: [TranscriptSegment(speaker: "A", text: "hi")],
            summary: MeetingSummary(overall: "ok", keyPoints: ["p"])
        )),
        settings: keepSettings,
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore(url: kFile)
    )
    let km = await kvm.startAsync(title: "Keep audio dir")
    await kvm.stopAsync()
    let kdir = RecordingsDirectory.forMeeting(km)
    check(kvm.meeting(id: km.id)?.audioFileURLs[.mic]?.deletingLastPathComponent().path == kdir.path,
          "recording writes audio into the folder based on meeting start time")
    check(FileManager.default.fileExists(atPath: kdir.path),
          "keepAudio: per-meeting dir retained because audio is kept")
} catch {
    check(false, "orphan-sweep: \(error)")
}

// MARK: - Phase 7.2: notifications (pure decision)
section("notification: pure decision (MeetingNotificationPolicy)")
do {
    func mk(_ title: String, _ status: MeetingStatus, summary: MeetingSummary? = nil) -> Meeting {
        Meeting(title: title, status: status, startedAt: t0, createdAt: t0,
                lastActivityAt: t0, summary: summary)
    }

    let ready = MeetingNotificationPolicy.notification(
        for: mk("All Hands", .summarized, summary: MeetingSummary(overall: "Shipped v1.")),
        errorDescription: nil, settings: AppSettings()
    )
    check(ready?.title == "All Hands", "ready: title is the meeting title")
    check(ready?.body == "Summary ready: Shipped v1.", "ready: body carries the overall line")
    check(ready?.isError == false, "ready: not flagged as an error")

    let readyBlank = MeetingNotificationPolicy.notification(
        for: mk("All Hands", .summarized, summary: MeetingSummary(overall: "   ")),
        errorDescription: nil, settings: AppSettings()
    )
    check(readyBlank?.body == "Summary ready.", "ready: blank overall falls back to a plain note")

    let noTitle = MeetingNotificationPolicy.notification(
        for: mk("", .summarized, summary: MeetingSummary(overall: "ok")),
        errorDescription: nil, settings: AppSettings()
    )
    check(noTitle?.title == "Meeting", "blank meeting title falls back to 'Meeting'")

    let failed = MeetingNotificationPolicy.notification(
        for: mk("Sync", .failed),
        errorDescription: "whisper model not found", settings: AppSettings()
    )
    check(failed?.isError == true, "failed: flagged as an error")
    check(failed?.body.contains("whisper model not found") == false,
          "failed: implementation details stay in the meeting instead of the notification")
    check(failed?.body.contains("try again") == true, "failed: body points the user to retry")

    let failedNoReason = MeetingNotificationPolicy.notification(
        for: mk("Sync", .failed), errorDescription: nil, settings: AppSettings()
    )
    check(failedNoReason?.body.contains("try again") == true,
          "failed (no reason): still says to retry")

    check(MeetingNotificationPolicy.notification(
        for: mk("Live", .recording), errorDescription: nil, settings: AppSettings()
    ) == nil, "recording: no notification (not terminal)")
    check(MeetingNotificationPolicy.notification(
        for: mk("Busy", .processing), errorDescription: nil, settings: AppSettings()
    ) == nil, "processing: no notification (not terminal)")

    let off = AppSettings(notifyOnSummary: false)
    check(MeetingNotificationPolicy.notification(
        for: mk("All Hands", .summarized, summary: MeetingSummary(overall: "x")),
        errorDescription: nil, settings: off
    ) == nil, "notifyOnSummary off: no notification even when summarized")
}

// MARK: - Phase 7.2: notifications (VM posts on terminal states)
section("notification: VM posts when a meeting finishes or fails")
do {
    final class NotifRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _notes: [MeetingNotification] = []
        var notes: [MeetingNotification] { lock.lock(); defer { lock.unlock() }; return _notes }
        func add(_ n: MeetingNotification) { lock.lock(); _notes.append(n); lock.unlock() }
    }

    // --- success → exactly one "ready" notification ---
    let okDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-notif-ok-\(UUID().uuidString)")
    RecordingsDirectory.baseDirectory = { okDir }
    let okFile = okDir.appendingPathComponent("meetings.json")
    let okRec = NotifRecorder()
    let okVM = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: okDir),
        processor: FakeProcessor(result: ProcessedResult(
            segments: [TranscriptSegment(speaker: "A", text: "hi")],
            summary: MeetingSummary(overall: "Discussed the roadmap.")
        )),
        settings: AppSettings(),
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore(url: okFile),
        notifier: { okRec.add($0) }
    )
    let okM = await okVM.startAsync(title: "Notify me")
    await okVM.stopAsync()
    check(okVM.meetings.first(where: { $0.id == okM.id })?.status == .summarized, "success: meeting summarized")
    check(okRec.notes.count == 1, "success: exactly one notification posted")
    check(okRec.notes.first?.isError == false, "success: notification is not an error")
    check(okRec.notes.first?.body.contains("roadmap") == true, "success: body carries the summary line")
    check(okRec.notes.first?.title == "Notify me", "success: notification titled with the meeting")

    // --- failure → exactly one error notification with the reason ---
    let badDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-notif-bad-\(UUID().uuidString)")
    RecordingsDirectory.baseDirectory = { badDir }
    let badFile = badDir.appendingPathComponent("meetings.json")
    let badRec = NotifRecorder()
    let badVM = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: badDir),
        processor: FakeProcessor(shouldThrow: ModelError.notFound("whisper-base")),
        settings: AppSettings(),
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore(url: badFile),
        notifier: { badRec.add($0) }
    )
    let badM = await badVM.startAsync(title: "Will break")
    await badVM.stopAsync()
    check(badVM.meetings.first(where: { $0.id == badM.id })?.status == .failed, "failure: meeting failed")
    check(badRec.notes.count == 1, "failure: exactly one notification posted")
    check(badRec.notes.first?.isError == true, "failure: notification flagged as an error")
    check(badRec.notes.first?.body.contains("try again") == true, "failure: body offers an action without diagnostic details")

    // --- notifyOnSummary off → no notification even on success ---
    let offDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("transcriber-notif-off-\(UUID().uuidString)")
    RecordingsDirectory.baseDirectory = { offDir }
    let offFile = offDir.appendingPathComponent("meetings.json")
    let offRec = NotifRecorder()
    let offVM = TranscriberViewModel(
        capture: RecordingAudioCapture(directory: offDir),
        processor: FakeProcessor(),
        settings: AppSettings(notifyOnSummary: false),
        settingsStore: SettingsStore.inMemory(),
        meetingStore: MeetingStore(url: offFile),
        notifier: { offRec.add($0) }
    )
    let offM = await offVM.startAsync(title: "Quiet")
    await offVM.stopAsync()
    check(offVM.meetings.first(where: { $0.id == offM.id })?.status == .summarized, "off: meeting still summarized")
    check(offRec.notes.isEmpty, "off: no notification posted when notifyOnSummary is off")
} catch {
    check(false, "notification: \(error)")
}

// MARK: - Storage directory (pure resolve)
section("storage: StorageDirectory resolves the data root")

// New settings → Documents/Transcriber. Resolve only; never write there.
let sdDefault = AppSettings()
let sdDefaultBase = StorageDirectory.base(settings: sdDefault)
check(
    sdDefaultBase == FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        .appendingPathComponent("Transcriber", isDirectory: true),
    "default: base is Documents/Transcriber"
)
let sdLegacy = AppSettings(storageDirectory: nil)
check(StorageDirectory.base(settings: sdLegacy) == FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    .appendingPathComponent("Transcriber", isDirectory: true), "legacy: nil storage keeps Application Support history accessible")
check(
    StorageDirectory.meetingsURL(settings: sdDefault).lastPathComponent == "meetings.json",
    "default: meetingsURL is <base>/meetings.json"
)
check(
    StorageDirectory.recordingsURL(settings: sdDefault).lastPathComponent == "recordings",
    "default: recordingsURL is <base>/recordings"
)
// meetings.json and recordings live under the same base.
check(
    StorageDirectory.meetingsURL(settings: sdDefault).deletingLastPathComponent()
        == StorageDirectory.recordingsURL(settings: sdDefault).deletingLastPathComponent(),
    "default: meetings + recordings share the same base directory"
)

// Custom storageDirectory → that directory is the base verbatim.
let sdCustomDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("transcriber-storage-\(UUID().uuidString)")
let sdCustom = AppSettings(storageDirectory: sdCustomDir)
check(
    StorageDirectory.base(settings: sdCustom) == sdCustomDir,
    "custom: base is the user's directory verbatim"
)
check(
    StorageDirectory.meetingsURL(settings: sdCustom)
        == sdCustomDir.appendingPathComponent("meetings.json"),
    "custom: meetings.json is inside the user's directory"
)
check(
    StorageDirectory.recordingsURL(settings: sdCustom).path
        == sdCustomDir.appendingPathComponent("recordings").path,
    "custom: recordings is inside the user's directory"
)
// Custom base differs from the Documents default.
check(
    StorageDirectory.base(settings: sdCustom) != StorageDirectory.base(settings: sdDefault),
    "custom: base differs from the default"
)

// MARK: - Final review regressions
section("hardening: fresh storage, backup recovery, and old meeting files")
do {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("transcriber-final-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("nested/meetings.json")
    let first = Meeting(title: "First", status: .summarized, startedAt: .distantPast,
                        createdAt: .distantPast, lastActivityAt: .distantPast,
                        summary: MeetingSummary(overall: "Persisted"))
    let store = MeetingStore(url: url)
    check(store.save([first]), "first save creates missing parent directories")
    check(MeetingStore(url: url).load().first?.summary == first.summary, "fresh store reads durable summary")
    check(store.save([]), "next save succeeds")
    try Data("broken".utf8).write(to: url)
    check(MeetingStore(url: url).load().first?.summary == first.summary, "corrupt live file recovers previous good backup")
    check(MeetingStore(url: url).save([first]), "save repairs corrupt live file")
    check(MeetingStore(url: url.appendingPathExtension("bak")).load().first?.summary == first.summary, "repair preserves valid backup")
    let settingsURL = root.appendingPathComponent("new/settings.json")
    SettingsStore(url: settingsURL).save(AppSettings(captureSystem: false))
    check(!SettingsStore(url: settingsURL).load().captureSystem, "settings save creates missing directory")
    let old = try JSONDecoder().decode(Meeting.self, from: Data(#"{"title":"Legacy"}"#.utf8))
    check(old.title == "Legacy" && old.transcript.isEmpty && old.failureReason == nil, "old meeting fields decode with defaults")
    let memoryStore = MeetingStore.inMemory()
    memoryStore.save([first])
    check(!FileManager.default.fileExists(atPath: memoryStore.fileURL.path), "inMemory save never writes a backing file")
} catch { check(false, "storage regressions: \(error)") }

section("hardening: real Deepgram response and endpoint")
do {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("dg-final-\(UUID().uuidString).wav")
    try Data([1, 2]).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let response = Data(#"{"results":{"channels":[{"alternatives":[{"words":[{"word":"hello","punctuated_word":"Hello,","start":0,"end":0.4,"speaker":0},{"word":"yes","start":0.8,"end":1.3,"speaker":1}]}]}]}}"#.utf8)
    let http = FakeHTTP(status: 200, body: response)
    let segments = try await DeepgramTranscriber(apiKey: { "test" }, http: http)
        .transcribe(audio: CapturedAudio(fileURLs: [.mic: file]), language: "en-US")
    check(segments.map(\.speaker) == ["Speaker 1", "Speaker 2"], "numeric speakers remain distinct")
    check(segments.first?.text == "Hello,", "word punctuation preserved")
    check(segments.last?.endOffset == 1.3, "uses real end timestamp")
    check(http.lastRequest?.url.path == "/v1/listen", "posts to the real listen endpoint without extra path")
    check(URLComponents(url: http.lastRequest!.url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "language", value: "en-US")) == true, "language uses URL query encoding")
} catch { check(false, "Deepgram regressions: \(error)") }

section("hardening: capture settings and artifact failures")
do {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("transcriber-capture-final-\(UUID().uuidString)")
    RecordingsDirectory.baseDirectory = { root }
    defer { RecordingsDirectory.baseDirectory = { suiteRecordings }; try? FileManager.default.removeItem(at: root) }
    let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: root), processor: FakeProcessor(),
        settings: AppSettings(captureSystem: false, keepAudioAfterSummary: true), meetingStore: .inMemory())
    let meeting = await vm.startAsync(title: "Mic only")
    let duplicate = await vm.startAsync(title: "Must not replace")
    check(duplicate.id == meeting.id && vm.meetings.count == 1, "a second Start keeps the original capture")
    vm.delete(id: meeting.id)
    check(vm.meetings.count == 1, "cannot delete a running capture")
    await vm.stopAsync()
    let stored = vm.meeting(id: meeting.id)!
    check(stored.audioFileURLs[.mic] != nil && stored.audioFileURLs[.system] == nil, "start honors microphone-only settings")
    let micFile = stored.audioFileURLs[.mic]!
    vm.delete(id: meeting.id)
    check(vm.meetings.isEmpty && !FileManager.default.fileExists(atPath: micFile.path), "delete removes retained audio immediately")

    struct FailingArtifacts: MeetingArtifactManaging {
        func sweep(liveIDs: Set<UUID>) -> [URL] { [] }
        func remove(_ urls: [URL]) throws { throw CocoaError(.fileWriteNoPermission) }
        func removeEmptyDirectory(for id: UUID) throws {}
        func discard(_ meeting: Meeting) throws { throw CocoaError(.fileWriteNoPermission) }
    }
    let cleanupStore = MeetingStore.inMemory()
    let failedVM = TranscriberViewModel(capture: RecordingAudioCapture(directory: root), processor: FakeProcessor(),
        meetingStore: cleanupStore, artifacts: FailingArtifacts())
    let failedMeeting = await failedVM.startAsync(title: "Cleanup failure")
    await failedVM.stopAsync()
    let failedRecord = failedVM.meeting(id: failedMeeting.id)!
    check(failedRecord.status == .failed && !failedRecord.audioFileURLs.isEmpty, "cleanup failure retains file references for retry")
    check(failedRecord.failureReason != nil, "failure reason is stored with its meeting")
    failedVM.delete(id: failedMeeting.id)
    check(failedVM.meetings.count == 1, "failed file deletion preserves meeting record")
    let retryDeleted = await failedVM.retry(id: failedMeeting.id)
    check(!retryDeleted, "a pending deletion cannot enter processing or source retention")
    let recovered = TranscriberViewModel(capture: RecordingAudioCapture(directory: root),
        settings: AppSettings(keepAudioAfterSummary: true), meetingStore: cleanupStore)
    check(recovered.meeting(id: failedMeeting.id) == nil, "startup resumes an explicitly requested deletion")
    check(cleanupStore.load().isEmpty, "recovered deletion removes its persisted library record")
    check(failedRecord.audioFileURLs.values.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }, "recovery honors the original deletion decision after settings change")

    let badStore = root.appendingPathComponent("history")
    let saveVM = TranscriberViewModel(capture: RecordingAudioCapture(directory: root), processor: FakeProcessor(),
        meetingStore: MeetingStore(url: badStore.appendingPathComponent("meetings.json")))
    let saveMeeting = await saveVM.startAsync(title: "Save failure")
    try FileManager.default.removeItem(at: badStore)
    try Data().write(to: badStore)
    await saveVM.stopAsync()
    let saveRecord = saveVM.meeting(id: saveMeeting.id)!
    check(saveRecord.status == .failed, "failed durable save fails the meeting")
    check(saveRecord.audioFileURLs.values.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "failed durable save does not destroy audio")
    let blockedRetry = await saveVM.retry(id: saveMeeting.id)
    check(!blockedRetry && saveRecord.audioFileURLs.values.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "retry cannot delete audio while its summary is still unsaved")
    saveVM.delete(id: saveMeeting.id)
    check(saveVM.meeting(id: saveMeeting.id) != nil, "failed history deletion leaves a visible record to retry")
} catch { check(false, "capture regressions: \(error)") }

section("hardening: search includes decisions and action items")
do {
    let engine = MeetingEngine()
    let m = engine.start(title: "Planning")
    engine.markSummarized(id: m.id, summary: MeetingSummary(overall: "Next week", decisions: ["Use SQLite"], actionItems: ["Alex: prepare budget"]), speakerCount: 1)
    check(engine.search("sqlite").count == 1, "search finds decisions")
    check(engine.search("budget").count == 1, "search finds action items")
}

section("hardening: local summaries cover the middle of long meetings")
do {
    let source = [TranscriptSegment(speaker: "S1", text: String(repeating: "opening ", count: 100)),
                  TranscriptSegment(speaker: "S2", text: "MIDDLE DECISION: launch on Friday."),
                  TranscriptSegment(speaker: "S1", text: String(repeating: "closing ", count: 100))]
    let chunks = ChunkingSummarizer.chunks(source, budget: 256)
    check(chunks.count > 1, "long transcript is split into multiple requests")
    check(chunks.allSatisfy { Summary.transcriptText($0).count <= 256 }, "every chunk fits the local budget")
    check(chunks.flatMap { $0 }.map(\.text).joined() == source.map(\.text).joined(), "chunking preserves all speech, including the middle")
    struct EchoSummary: Summarizer {
        func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
            MeetingSummary(overall: segments.map(\.text).joined(), decisions: ["One shared decision"], model: "test")
        }
    }
    let summary = try await ChunkingSummarizer(inner: EchoSummary(), transcriptBudget: 256).summarize(segments: source, title: "Long meeting")
    check(summary.overall.contains("MIDDLE DECISION"), "long local summary includes the middle section")
    check(summary.decisions == ["One shared decision"], "merging removes repeated decisions")
    check(!summary.transcriptWasCapped, "complete section summaries are not marked truncated")
    check(!summary.overall.hasPrefix("Part 1:"), "a unified overall is synthesized, not stitched as Part 1 / Part 2")
    let unicode = [TranscriptSegment(speaker: "話者", text: String(repeating: "こんにちは🌍", count: 200))]
    check(ChunkingSummarizer.chunks(unicode, budget: 256).flatMap { $0 }.map(\.text).joined() == unicode[0].text, "Unicode chunking preserves characters")

    // The reduce is a refinement, not a requirement: if the synthesis call
    // fails, the meeting still succeeds via the structural merge.
    struct FailingReduce: Summarizer {
        func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
            // The reduce passes a single "Summary" segment (the digest).
            if segments.count == 1 && segments[0].speaker == "Summary" {
                throw LLMError("synthesis failed")
            }
            return MeetingSummary(overall: segments.map(\.text).joined(), decisions: ["One shared decision"], model: "test")
        }
    }
    let fallback = try await ChunkingSummarizer(inner: FailingReduce(), transcriptBudget: 256).summarize(segments: source, title: "Long meeting")
    check(fallback.overall.contains("MIDDLE DECISION"), "a failed reduce still covers the middle via the merge")
    check(fallback.overall.hasPrefix("Part 1:"), "a failed reduce falls back to the structural merge")
    check(fallback.decisions == ["One shared decision"], "a failed reduce preserves the deduplicated decisions")
} catch { check(false, "chunked summary: \(error)") }

section("hardening: empty speech does not proceed to a destructive success")
do {
    struct SilentTranscriber: Transcriber {
        func transcribe(audio: CapturedAudio, language: String) async throws -> [TranscriptSegment] { [] }
    }
    struct UnexpectedSummarizer: Summarizer {
        func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
            check(false, "silent recording must not reach the summarizer")
            return MeetingSummary(overall: "Invented")
        }
    }
    let pipeline = PipelineProcessor(transcriber: SilentTranscriber(), diarizer: IdentityDiarizer(), summarizer: UnexpectedSummarizer())
    let meeting = Meeting(title: "Silent", startedAt: .distantPast, createdAt: .distantPast, lastActivityAt: .distantPast)
    do {
        _ = try await pipeline.process(meeting: meeting, audio: CapturedAudio(), report: { _ in })
        check(false, "empty transcription must fail")
    } catch let error as LLMError {
        check(error.message.contains("No speech"), "empty transcription gives a retryable explanation")
    }
} catch { check(false, "silent pipeline: \(error)") }

section("hardening: diarization failure is non-fatal — meeting still succeeds")
do {
    struct ThrowingDiarizer: Diarizer {
        func diarize(_ segments: [TranscriptSegment]) async throws -> [TranscriptSegment] {
            throw LLMError("Local voice matching currently supports recordings up to two hours.")
        }
    }
    let rawSegs = [TranscriptSegment(speaker: "S1", text: "We decided to launch on Friday."),
                   TranscriptSegment(speaker: "S2", text: "Great, I'll prepare the budget.")]
    let pipeline = PipelineProcessor(transcriber: StubTranscriber(segs: rawSegs),
                                     diarizer: ThrowingDiarizer(),
                                     summarizer: StubSummarizer(),
                                     speakerAttribution: .voiceClustering)
    let meeting = Meeting(title: "Long meeting", startedAt: .distantPast, createdAt: .distantPast, lastActivityAt: .distantPast)
    let result = try await pipeline.process(meeting: meeting, audio: CapturedAudio(), report: { _ in })
    check(result.summary.overall.contains("2 segs"), "meeting still gets a summary when diarization fails")
    check(result.speakerAttribution == .unverified, "attribution is unverified when diarization fails")
    check(result.segments.count == 2, "unlabeled transcript is preserved")
    check(result.segments.allSatisfy { $0.speaker != "Speaker 1" && $0.speaker != "Speaker 2" },
          "segments are not labeled when diarization fails")
} catch { check(false, "non-fatal diarization: \(error)") }

section("speech snapshots preserve earlier utterances and accept corrections")
do {
    func word(_ text: String, _ start: Double, _ end: Double) -> TranscriptSegment {
        TranscriptSegment(speaker: "S1", text: text, startOffset: start, endOffset: end)
    }
    var transcript = TranscriptAccumulator()
    transcript.update([word("Audit", 0, 1), word("plans", 1, 2)])
    transcript.update([word("Audit", 0, 1), word("priorities", 1, 2), word("first.", 2, 3)])
    check(transcript.words.map(\.text) == ["Audit", "priorities", "first."], "revised partial snapshots replace previous wording without duplication")
    transcript.update([word("Alex", 20, 21), word("will", 21, 22), word("fix", 22, 23)])
    transcript.update([word("Alex", 20, 21), word("will", 21, 22), word("fix", 22, 23), word("redirects.", 23, 24)])
    transcript.update([word("Goodbye.", 48, 49)])
    check(transcript.words.map(\.text) == ["Audit", "priorities", "first.", "Alex", "will", "fix", "redirects.", "Goodbye."],
          "a final utterance near the end of a section preserves all earlier speech")
    let previous = transcript.words
    transcript.update([])
    check(transcript.words == previous, "an empty recognition callback cannot erase preceding utterances")
    var jitter = TranscriptAccumulator()
    jitter.update([word("Alex", 0.01, 0.01)])
    jitter.update([word("Alex", 0.03, 0.5), word("agreed.", 0.5, 1)])
    check(jitter.words.map(\.text) == ["Alex", "agreed."], "small timestamp corrections do not duplicate words from partial snapshots")
    let utterances = TranscriptSegment.utterances(from: transcript.words)
    check(utterances.first?.startOffset == 0 && utterances.last?.endOffset == 49,
          "accumulated speech retains the whole request timeline")
}

section("summary failure checkpoints opted-in transcripts and resumes after relaunch")
do {
    final class CountingTranscriber: Transcriber, @unchecked Sendable {
        var calls = 0
        func transcribe(audio: CapturedAudio, language: String) async throws -> [TranscriptSegment] {
            calls += 1
            return [TranscriptSegment(speaker: "Alex", text: "Alex will fix redirects by Friday.")]
        }
    }
    final class CheckpointSummary: Summarizer, @unchecked Sendable {
        let url: URL
        var shouldFail = true
        var expectCheckpoint = true
        init(url: URL) { self.url = url }
        func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
            let stored = MeetingStore(url: url).load().first
            check((stored?.transcript == segments) == expectCheckpoint,
                  "transcript retention preference is durable before the summary request")
            if shouldFail { throw LLMError("Injected Apple Intelligence failure") }
            return MeetingSummary(overall: "Repair redirects.", actionItems: ["Alex: fix redirects by Friday."])
        }
    }
    for keepTranscript in [false, true] {
        let url = suiteRoot.appendingPathComponent("checkpoint-\(keepTranscript)/meetings.json")
        let transcriber = CountingTranscriber()
        let summarizer = CheckpointSummary(url: url)
        summarizer.expectCheckpoint = keepTranscript
        let settings = AppSettings(keepTranscriptAfterSummary: keepTranscript, keepAudioAfterSummary: true)
        let pipeline = PipelineProcessor(transcriber: transcriber, diarizer: IdentityDiarizer(), summarizer: summarizer, speakerAttribution: .provider)
        let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), processor: pipeline,
                                     settings: settings, settingsStore: .inMemory(), meetingStore: MeetingStore(url: url))
        let m = await vm.startAsync(title: "Checkpoint")
        await vm.stopAsync()
        let failed = MeetingStore(url: url).load().first!
        check(failed.status == .failed && failed.transcript.isEmpty != keepTranscript,
              "summary failure preserves transcript only when opted in")
        if keepTranscript {
            check(failed.speakerAttribution == .provider, "transcript checkpoints preserve speaker provenance through a summary failure")
        }
        check(!failed.audioFileURLs.isEmpty && failed.audioFileURLs.values.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
              "summary failure preserves original audio")
        if keepTranscript {
            summarizer.shouldFail = false
            let reloaded = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), processor: pipeline,
                                               settings: settings, settingsStore: .inMemory(), meetingStore: MeetingStore(url: url))
            let succeeded = await reloaded.retry(id: m.id)
            check(succeeded && transcriber.calls == 1, "summary retry after relaunch reuses the durable transcript")
            check(reloaded.meeting(id: m.id)?.summary?.actionItems == ["Alex: fix redirects by Friday."],
                  "resumed summary produces action items")
            var stale = failed
            stale.transcript = [TranscriptSegment(speaker: "S1", text: "Incomplete previous transcript.")]
            MeetingStore(url: url).save([stale])
            let force = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), processor: pipeline,
                                            settings: settings, settingsStore: .inMemory(), meetingStore: MeetingStore(url: url))
            let replaced = await force.retry(id: m.id, reuseTranscript: false)
            check(replaced && transcriber.calls == 2 && force.meeting(id: m.id)?.transcript != stale.transcript,
                  "explicit retranscription replaces an incomplete checkpoint with fresh speech")
            let ignored = await force.retry(id: m.id)
            check(!ignored && transcriber.calls == 2, "completed meetings do not rerun through an ordinary retry")
            let rerun = await force.retry(id: m.id, reuseTranscript: false)
            check(rerun && transcriber.calls == 3 && force.meeting(id: m.id)?.status == .summarized,
                  "completed meetings with retained audio support explicit transcription and summary reruns")
            var noAudio = force.meeting(id: m.id)!
            noAudio.audioFileURLs = [:]
            let noAudioVM = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), processor: pipeline,
                                                settings: settings, settingsStore: .inMemory(), meetingStore: .inMemory(initial: [noAudio]))
            let rejected = await noAudioVM.retry(id: m.id, reuseTranscript: false)
            check(!rejected && noAudioVM.meeting(id: m.id)?.status == .summarized && transcriber.calls == 3,
                  "retranscription without retained audio leaves the completed meeting unchanged")
        }
    }
}

section("summary quality failures preserve the original recording")
do {
    struct GenericSummarizer: Summarizer {
        func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
            MeetingSummary(
                overall: "The meeting focused on analyzing the content ecosystem for LEO SEO. Key discussions centered on content strategy and outcomes were discussed.",
                keyPoints: ["Analysis of content ecosystem for LEO SEO", "Discussion of content strategy"])
        }
    }
    let detailedSpeech = String(repeating: "Alex will fix the audit dashboard by Friday. This is the highest priority because attribution is missing. ", count: 90)
    let pipeline = PipelineProcessor(transcriber: StubTranscriber(segs: [TranscriptSegment(speaker: "Alex", text: detailedSpeech)]),
                                     diarizer: IdentityDiarizer(), summarizer: GenericSummarizer())
    let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), processor: pipeline,
                                 settingsStore: .inMemory(), meetingStore: .inMemory())
    let m = await vm.startAsync(title: "Ecosystem audit")
    await vm.stopAsync()
    let failed = vm.meeting(id: m.id)!
    check(failed.status == .failed && failed.failureReason?.contains("too sparse") == true,
          "generic topic-only summary fails with retry guidance")
    check(!failed.audioFileURLs.isEmpty && failed.audioFileURLs.values.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
          "sparse summary does not delete original audio under default retention")

    let longMeeting = Meeting(title: "Hour-long audit", startedAt: t0, stoppedAt: t0.addingTimeInterval(3600), duration: 3600, createdAt: t0, lastActivityAt: t0)
    let partial = PipelineProcessor(transcriber: StubTranscriber(segs: [TranscriptSegment(speaker: "S1", text: "We discussed content strategy.")]),
                                    diarizer: IdentityDiarizer(), summarizer: GenericSummarizer())
    do {
        _ = try await partial.process(meeting: longMeeting, audio: CapturedAudio(), report: { _ in })
        check(false, "tiny transcript from an hour-long meeting must fail")
    } catch let error as LLMError {
        check(error.message.contains("Very little speech"), "short recognition result cannot silently pass as a full meeting")
    }
    try Summary.validateDetail(MeetingSummary(overall: "A brief check-in."), segments: [TranscriptSegment(speaker: "S1", text: "Brief check-in.")])
    check(true, "brief meetings can still have brief notes")
} catch { check(false, "summary quality: \(error)") }

section("hardening: cancellation preserves audio for retry")
do {
    struct SlowProcessor: MeetingProcessor {
        func process(meeting: Meeting, audio: CapturedAudio, report: @Sendable (ProcessingProgress) -> Void) async throws -> ProcessedResult {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            return ProcessedResult(segments: [], summary: MeetingSummary(overall: "Should not complete"))
        }
    }
    let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), processor: SlowProcessor(), meetingStore: .inMemory())
    let m = await vm.startAsync(title: "Cancel me")
    let task = Task { await vm.stopAsync() }
    while vm.progressByMeeting[m.id] == nil { await Task.yield() }
    check(vm.meetings.first(where: { $0.id == m.id })?.processingRequest != nil,
          "the UI receives saved processing choices while notes are being prepared")
    vm.cancelProcessing(id: m.id)
    await task.value
    let cancelled = vm.meeting(id: m.id)!
    check(cancelled.status == .failed, "cancelled pipeline becomes retryable")
    check(cancelled.failureReason?.contains("cancelled") == true, "cancelled meeting explains what happened")
    check(!cancelled.audioFileURLs.isEmpty && cancelled.audioFileURLs.values.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "cancellation preserves source audio")
    check(vm.progressByMeeting[m.id] == nil, "cancelled meeting clears its progress")
}

section("hardening: provider defaults and invalid summary responses")
do {
    let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), settingsStore: .inMemory())
    vm.updateSettings { $0.summaryBackend = .anthropic }
    check(vm.settings.summaryModel == "claude-haiku-4-5", "switching providers selects a compatible model")
    vm.updateSettings { $0.summaryBackend = .openai; $0.summaryModel = "custom-model" }
    check(vm.settings.summaryModel == "custom-model", "explicit custom model is preserved")
    for invalid in ["", "{\"overall\":\"truncated", "{}"] {
        do { _ = try Summary.parseResponse(invalid); check(false, "invalid model response must fail") }
        catch { check(true, "invalid model response preserves retry path") }
    }
    let fallback = try Summary.parseResponse("The team agreed to launch Friday.")
    check(fallback.overall.contains("Friday"), "plain-text summary fallback remains supported")
    let store = MeetingStore(url: suiteRoot.appendingPathComponent("backup/meetings.json"))
    let failed = Meeting(title: "Private", status: .failed, startedAt: .distantPast, createdAt: .distantPast, lastActivityAt: .distantPast,
                         transcript: [TranscriptSegment(speaker: "S1", text: "private transcript")])
    store.save([failed])
    store.save([], sanitizeBackup: true)
    let backup = MeetingStore(url: store.fileURL.appendingPathExtension("bak")).load()
    check(backup.isEmpty, "delete also removes retained transcripts from the backup")
} catch { check(false, "final regressions: \(error)") }

try? FileManager.default.removeItem(at: suiteRoot)

section("hardening: local word timing becomes readable utterances")
do {
    let words = [TranscriptSegment(speaker: "S1", text: "Hello", startOffset: 0, endOffset: 0.4),
                 TranscriptSegment(speaker: "S1", text: "there.", startOffset: 0.5, endOffset: 0.9),
                 TranscriptSegment(speaker: "S1", text: "Next", startOffset: 3, endOffset: 3.5)]
    let utterances = TranscriptSegment.utterances(from: words)
    check(utterances.map(\.text) == ["Hello there.", "Next"], "words are grouped into readable utterances")
    check(utterances[0].startOffset == 0 && utterances[0].endOffset == 0.9 && utterances[1].startOffset == 3, "utterances preserve actual timing and pauses")
}

section("hardening: a new capture cannot replace a session being stopped")
actor StopGate {
    var continuation: CheckedContinuation<CapturedAudio, Never>?
    var observers: [CheckedContinuation<Void, Never>] = []
    func stop() async -> CapturedAudio {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            for observer in observers { observer.resume() }
            observers = []
        }
    }
    func waitUntilStopping() async {
        if continuation != nil { return }
        await withCheckedContinuation { observers.append($0) }
    }
    func finish() { continuation?.resume(returning: CapturedAudio()); continuation = nil }
}
struct GatedSession: AudioCaptureSession {
    let gate: StopGate
    func stop() async throws -> CapturedAudio { await gate.stop() }
}
struct GatedCapture: AudioCapture {
    let gate: StopGate
    var status: [AudioSource: AudioCaptureError] { [:] }
    func level(_ source: AudioSource) -> Float { 0 }
    func start(sources: Set<AudioSource>, directory: URL) async throws -> AudioCaptureSession { GatedSession(gate: gate) }
}
do {
    let gate = StopGate()
    let vm = TranscriberViewModel(capture: GatedCapture(gate: gate), processor: FakeProcessor(), meetingStore: .inMemory())
    let original = await vm.startAsync(title: "Original")
    let stopping = Task { await vm.stopAsync() }
    await gate.waitUntilStopping()
    check(vm.isStopping, "capture finalization is visible to UI controls")
    let replacement = await vm.startAsync(title: "Must wait")
    check(replacement.id == original.id && vm.meetings.count == 1, "Start during Stop keeps the original session")
    await gate.finish()
    await stopping.value
    check(!vm.isStopping && vm.meeting(id: original.id)?.status == .summarized, "original capture finishes normally and releases the guard")
}

section("hardening: a completed summary cannot release a newer Stop guard")
actor FirstPipelineGate: MeetingProcessor {
    var first = true
    var continuation: CheckedContinuation<ProcessedResult, Never>?
    var observers: [CheckedContinuation<Void, Never>] = []
    let result = ProcessedResult(segments: [], summary: MeetingSummary(overall: "Saved"))
    func process(meeting: Meeting, audio: CapturedAudio, report: @Sendable (ProcessingProgress) -> Void) async throws -> ProcessedResult {
        guard first else { return result }
        first = false
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            for observer in observers { observer.resume() }
            observers = []
        }
    }
    func waitUntilProcessing() async {
        if continuation != nil { return }
        await withCheckedContinuation { observers.append($0) }
    }
    func finish() { continuation?.resume(returning: result); continuation = nil }
}
do {
    let captureGate = StopGate()
    let pipelineGate = FirstPipelineGate()
    let vm = TranscriberViewModel(capture: GatedCapture(gate: captureGate), processor: pipelineGate, meetingStore: .inMemory())
    let first = await vm.startAsync(title: "First")
    let firstStop = Task { await vm.stopAsync() }
    await captureGate.waitUntilStopping()
    await captureGate.finish()
    await pipelineGate.waitUntilProcessing()
    check(!vm.isStopping, "processing releases the capture guard for the next meeting")
    let second = await vm.startAsync(title: "Second")
    let secondStop = Task { await vm.stopAsync() }
    await captureGate.waitUntilStopping()
    await pipelineGate.finish()
    await firstStop.value
    check(vm.isStopping, "finishing an older pipeline cannot clear the newer capture guard")
    let third = await vm.startAsync(title: "Must wait for second")
    check(third.id == second.id && vm.meetings.count == 2, "Start remains blocked even after the older pipeline clears active state")
    await captureGate.finish()
    await secondStop.value
    check(vm.meeting(id: first.id)?.status == .summarized && vm.meeting(id: second.id)?.status == .summarized, "both back-to-back meetings finish without losing a session")
}

section("discrete meeting content: migration, recovery and retention")
do {
    let fm = FileManager.default
    let root = suiteRoot.appendingPathComponent("discrete-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let indexURL = root.appendingPathComponent("meetings.json")
    var meeting = Meeting(title: "Names / remain safe", status: .summarized, startedAt: Date(timeIntervalSince1970: 1_790_000_000),
        createdAt: t0, lastActivityAt: t0,
        transcript: [TranscriptSegment(speaker: "Speaker 1", text: "A distinctive transcript.", startOffset: 2, endOffset: 4)],
        summary: MeetingSummary(overall: "A distinctive summary.", keyPoints: ["A point"], decisions: ["A decision"], actionItems: ["An action"]))
    let stem = RecordingsDirectory.fileStem(for: meeting)
    let audio = root.appendingPathComponent("recordings/\(stem)/mic.caf")
    try fm.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("original audio".utf8).write(to: audio)
    meeting.audioFileURLs = [.mic: audio]
    let legacy = try JSONEncoder().encode([meeting])
    try legacy.write(to: indexURL)
    try legacy.write(to: indexURL.appendingPathExtension("bak"))
    let store = MeetingStore(url: indexURL)
    let migrated = store.load().first!
    check(store.lastError == nil && migrated.summary == meeting.summary && migrated.transcript == meeting.transcript,
          "legacy migration preserves all structured content and segment timing")
    let files = migrated.contentFiles!
    check(files.stem == stem && files.summaryMarkdown?.lastPathComponent == stem + ".md" && files.transcriptText?.lastPathComponent == stem + ".txt",
          "content uses the existing recording stem in separate summary/transcript folders")
    for file in [indexURL, indexURL.appendingPathExtension("bak")] {
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [[String: Any]]
        check(rows[0]["summary"] == nil && rows[0]["transcript"] == nil && rows[0]["contentFiles"] != nil,
              "library and recovery index contain references without meeting content")
    }
    check(try String(contentsOf: files.summaryMarkdown!, encoding: .utf8).contains("A distinctive summary."), "standalone Markdown summary is readable")
    check(try String(contentsOf: files.transcriptText!, encoding: .utf8).contains("[Speaker 1] A distinctive transcript."), "standalone transcript has readable paragraphs and speaker labels")
    check(try Data(contentsOf: audio) == Data("original audio".utf8), "migration leaves original audio intact")
    var renamed = migrated
    renamed.title = "Renamed"
    check(store.save([renamed]) && store.load().first?.contentFiles?.stem == stem, "renaming preserves stable content filenames")
    var changed = store.load().first!
    changed.summary?.overall = "An updated summary."
    changed.transcript[0].text = "An updated transcript."
    check(store.save([changed]), "content revisions save successfully")
    try Data("corrupt index".utf8).write(to: indexURL)
    let recovered = MeetingStore(url: indexURL).load().first!
    check(recovered.summary == meeting.summary && recovered.transcript == meeting.transcript,
          "backup index recovers its matching prior content revisions")
    let repaired = MeetingStore(url: indexURL)
    _ = repaired.load()
    check(repaired.save([recovered]), "recovered revision can repair the live library")
    check(MeetingStore(url: indexURL).load().first?.summary == meeting.summary, "repaired library hydrates restored content")

    // Fail after writing a summary payload, before committing its Markdown or
    // index. Rollback must restore every changed content file.
    let oldIndex = try Data(contentsOf: indexURL)
    let oldJSON = try Data(contentsOf: files.summaryJSON!)
    let oldMD = try Data(contentsOf: files.summaryMarkdown!)
    try fm.removeItem(at: files.summaryMarkdown!)
    try fm.createDirectory(at: files.summaryMarkdown!, withIntermediateDirectories: true)
    var failing = repaired.load().first!
    failing.summary?.overall = "This write must roll back."
    check(!repaired.save([failing]), "content write failure rejects the entire library update")
    check(try Data(contentsOf: indexURL) == oldIndex && Data(contentsOf: files.summaryJSON!) == oldJSON,
          "failed save preserves both the prior index and prior summary payload")
    try fm.removeItem(at: files.summaryMarkdown!)
    try oldMD.write(to: files.summaryMarkdown!)

    let cleanStore = MeetingStore(url: indexURL)
    var retained = cleanStore.load().first!
    var policySettings = AppSettings()
    policySettings.keepAudioAfterSummary = true
    let deletions = RetentionPolicy(settings: policySettings).artifactsToDelete(for: retained)
    check(deletions.contains(files.transcriptJSON!) && deletions.contains(files.transcriptText!) &&
          deletions.contains(files.transcriptJSON!.appendingPathExtension("bak")), "retention covers transcript text, timings and recovery copy")
    retained.transcript = []
    retained.pendingArtifactDeletion = deletions
    check(cleanStore.save([retained]), "summary and pending retention become durable before deleting transcripts")
    try MeetingArtifacts().remove(deletions)
    check(MeetingStore(url: indexURL).load().first?.summary == meeting.summary &&
          MeetingStore(url: indexURL.appendingPathExtension("bak")).load().first?.transcript.isEmpty == true,
          "retention leaves recoverable summaries and no transcript references in either index")
    check(fm.fileExists(atPath: files.summaryMarkdown!.path) && !fm.fileExists(atPath: files.transcriptJSON!.path), "retention keeps standalone summaries and removes transcript files")

    // Explicit deletion journals intent before removing artifacts and sanitizes
    // both metadata indexes, so deleted content cannot be resurrected.
    let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), meetingStore: cleanStore)
    vm.delete(id: retained.id)
    check(vm.meetings.isEmpty && cleanStore.load().isEmpty, "Delete removes the meeting and its metadata")
    check(files.allURLs.allSatisfy { !fm.fileExists(atPath: $0.path) } && !fm.fileExists(atPath: audio.path), "Delete removes every per-meeting content file and retained audio")

    // A failed migration must leave the old inline library byte-for-byte safe.
    let blocked = root.appendingPathComponent("blocked")
    try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
    let blockedIndex = blocked.appendingPathComponent("meetings.json")
    try legacy.write(to: blockedIndex)
    try Data("blocks summary folder".utf8).write(to: blocked.appendingPathComponent("summaries"))
    let blockedStore = MeetingStore(url: blockedIndex)
    check(blockedStore.load().first?.summary == meeting.summary && blockedStore.lastError != nil,
          "failed migration still exposes the existing in-memory summary with an error")
    check(try Data(contentsOf: blockedIndex) == legacy, "failed migration never replaces the original inline library")

    final class SweepProbe: MeetingArtifactManaging, @unchecked Sendable {
        var swept = false
        func sweep(liveIDs: Set<UUID>) -> [URL] { swept = true; return [] }
        func remove(_ urls: [URL]) throws {}
        func removeEmptyDirectory(for id: UUID) throws {}
        func discard(_ meeting: Meeting) throws {}
    }
    let probe = SweepProbe()
    let blockedVM = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), meetingStore: blockedStore, artifacts: probe)
    check(!probe.swept && blockedVM.processingError != nil, "failed migration pauses startup cleanup and exposes its error")
    let corruptURL = root.appendingPathComponent("corrupt/meetings.json")
    try fm.createDirectory(at: corruptURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let corruptBytes = Data("unreadable library".utf8)
    try corruptBytes.write(to: corruptURL)
    let corruptStore = MeetingStore(url: corruptURL)
    _ = corruptStore.load()
    check(try !corruptStore.save([]) && Data(contentsOf: corruptURL) == corruptBytes, "an unreadable library cannot be overwritten by an empty session")

    // Unreadable content preserves metadata, references and source recordings.
    let missingRoot = root.appendingPathComponent("missing")
    let missingStore = MeetingStore(url: missingRoot.appendingPathComponent("meetings.json"))
    check(missingStore.save([meeting]), "missing-file fixture is saved")
    let missingFiles = missingStore.load().first!.contentFiles!
    try fm.removeItem(at: missingFiles.summaryJSON!)
    let missingReload = MeetingStore(url: missingStore.fileURL)
    let missing = missingReload.load()
    check(missing.count == 1 && missing[0].contentFiles == missingFiles && missingReload.lastError != nil,
          "missing content preserves its library record and reports a recoverable error")
    check(!missingReload.save(missing),
          "unrelated saves cannot erase missing summary references")
} catch { check(false, "discrete storage regressions: \(error)") }

section("background admission, pressure and recoverable queue intent")
final class WorkStateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [ProcessingWorkState] = []
    func add(_ state: ProcessingWorkState) { lock.withLock { states.append(state) } }
    func contains(_ state: ProcessingWorkState) -> Bool { lock.withLock { states.contains(state) } }
    var last: ProcessingWorkState? { lock.withLock { states.last } }
}
actor BackgroundTestGate {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func hold() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<10_000 {
        if await condition() { return true }
        await Task.yield()
    }
    return false
}
do {
    let scheduling = BackgroundProcessingScheduler()
    let gate = BackgroundTestGate(), firstState = WorkStateProbe(), secondState = WorkStateProbe()
    let first = Task { try await scheduling.run(id: UUID(), report: { firstState.add($0) }) { await gate.hold(); return 1 } }
    let entered = await eventually { await gate.entered }
    check(entered, "the first background meeting is admitted")
    let second = Task { try await scheduling.run(id: UUID(), report: { secondState.add($0) }) { 2 } }
    let queued = await eventually { secondState.contains(.queued(position: 1)) }
    check(queued && !secondState.contains(.running), "a second meeting waits before heavy preparation can start")
    second.cancel()
    do { _ = try await second.value; check(false, "cancelled queued work must not execute") }
    catch is CancellationError { check(true, "queued cancellation returns while the first meeting remains active") }
    await gate.release()
    check(try await first.value == 1, "queued cancellation preserves the active meeting")

    let blocked = WorkStateProbe()
    await scheduling.setRecording(true)
    let afterRecording = Task { try await scheduling.run(id: UUID(), report: { blocked.add($0) }) { 3 } }
    let captureDeferred = await eventually { blocked.contains(.deferred(reason: "a recording is in progress")) }
    check(captureDeferred && !blocked.contains(.running), "capture defers admission rather than competing with preparation")
    await scheduling.setRecording(false)
    check(try await afterRecording.value == 3, "stopping capture resumes admitted work")

    let boundaryGate = BackgroundTestGate(), boundaryState = WorkStateProbe()
    let atBoundary = Task { try await scheduling.run(id: UUID(), report: { boundaryState.add($0) }) {
        await boundaryGate.hold(); try await scheduling.checkpoint(); return 4
    } }
    _ = await eventually { await boundaryGate.entered }
    await scheduling.setRecording(true)
    await boundaryGate.release()
    let boundaryDeferred = await eventually { boundaryState.contains(.deferred(reason: "a recording is in progress")) }
    check(boundaryDeferred, "an active meeting yields at the next model-free stage boundary")
    await scheduling.setRecording(false)
    check(try await atBoundary.value == 4, "a deferred stage continues without retranscribing earlier stages")

    let time = ManualClock(instant: t0)
    let pressure = BackgroundProcessingScheduler(recoverySeconds: 15, now: { time.now().timeIntervalSince1970 })
    await pressure.updateConditions(BackgroundConditions(memory: .warning))
    let state = WorkStateProbe()
    let job = Task { try await pressure.run(id: UUID(), report: { state.add($0) }) { 5 } }
    _ = await eventually { state.last != nil }
    await pressure.updateConditions(BackgroundConditions())
    check(!state.contains(.running), "resource recovery uses hysteresis instead of immediate restart")
    time.advance(16)
    await pressure.updateConditions(BackgroundConditions())
    check(try await job.value == 5, "sustained normal pressure resumes deferred work")

    let running = WorkStateProbe()
    let criticalJob = Task { try await pressure.run(id: UUID(), report: { running.add($0) }) {
        try await Task.sleep(nanoseconds: 60_000_000_000); return 6
    } }
    _ = await eventually { running.contains(.running) }
    await pressure.updateConditions(BackgroundConditions(memory: .critical))
    do { _ = try await criticalJob.value; check(false, "critical pressure must interrupt active processing") }
    catch is ProcessingResourceInterruption { check(true, "critical pressure cancels active work with a recoverable resource reason") }

    let low = BackgroundProcessingScheduler(now: { time.now().timeIntervalSince1970 })
    await low.updateConditions(BackgroundConditions(lowPower: true))
    let lowState = WorkStateProbe()
    let lowJob = Task { try await low.run(id: UUID(), report: { lowState.add($0) }) { 7 } }
    _ = await eventually { lowState.last != nil }
    check(!lowState.contains(.running), "Low Power Mode briefly defers automatic processing")
    time.advance(31)
    await low.updateConditions(BackgroundConditions(lowPower: true))
    check(try await lowJob.value == 7, "Low Power Mode does not starve a pending meeting indefinitely")

    let measurements = ProcessingMeasurements()
    for _ in 0..<300 { await measurements.record("transcription", seconds: 1) }
    let samples = await measurements.snapshot()
    check(samples.count == 256, "performance diagnostics have a bounded in-memory ring")
    var moved = Meeting(title: "Stable path", startedAt: t0, createdAt: t0, lastActivityAt: t0)
    let originalFolder = suiteRecordings.appendingPathComponent("original-recording-stem")
    moved.audioFileURLs = [.mic: originalFolder.appendingPathComponent("mic.wav")]
    check(RecordingsDirectory.summarySectionsURL(for: moved).deletingLastPathComponent().path == originalFolder.path,
          "section checkpoints follow the retained source folder instead of recomputing its timezone prefix")
    let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(samples)) as! [[String: Any]]
    check(Set(encoded[0].keys) == ["stage", "seconds"], "diagnostic records contain only numeric measurements and stage names")

    var pending = Meeting(title: "Interrupted", status: .processing, startedAt: t0, createdAt: t0, lastActivityAt: t0)
    var chosen = AppSettings(); chosen.whisperModel = "whisper-large-v3-turbo-q5_0"
    pending.processingRequest = ProcessingRequest(settings: chosen, reuseTranscript: false)
    let store = MeetingStore.inMemory(initial: [pending])
    let processor = FakeProcessor()
    let resumed = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRoot), processor: processor, meetingStore: store)
    check(resumed.meeting(id: pending.id)?.status == .failed && resumed.meeting(id: pending.id)?.processingRequest == pending.processingRequest,
          "relaunch preserves queued model/settings intent but requires explicit Resume")
    check(processor.runs == 0, "relaunch never starts processing or downloads automatically")
    check(!resumed.canReplaceLocalModel, "interrupted queue intent protects the selected weights from replacement")
    let completed = await resumed.retry(id: pending.id)
    check(completed && resumed.meeting(id: pending.id)?.processingRequest == nil, "successful resume clears saved queue intent")
    let cancelledIntent = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRoot), processor: processor,
        meetingStore: .inMemory(initial: [pending]))
    let partialNotes = RecordingsDirectory.summarySectionsURL(for: pending)
    try FileManager.default.createDirectory(at: partialNotes.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("partial fixture notes".utf8).write(to: partialNotes)
    cancelledIntent.cancelProcessing(id: pending.id)
    check(!FileManager.default.fileExists(atPath: partialNotes.path), "cancelling interrupted work removes its partial summary notes")
    check(cancelledIntent.meeting(id: pending.id)?.processingRequest == nil && cancelledIntent.canReplaceLocalModel,
          "cancelling interrupted work releases model intent without deleting source content")
} catch { check(false, "background processing: \(error)") }

section("shared preparation ownership and summary context admission")
final class PreparationProbe: PipelineAudioPreparing, Transcriber, AudioDiarizer, Summarizer, @unchecked Sendable {
    var preparations = 0, cleanups = 0, admissions = 0
    var transcribed: CapturedAudio?, matched: CapturedAudio?
    var fail = false
    let prepared = CapturedAudio(fileURLs: [.mic: URL(fileURLWithPath: "/isolated/prepared.m4a")])
    func prepare(_ audio: CapturedAudio) async throws -> PreparedMeetingAudio {
        preparations += 1
        return PreparedMeetingAudio(audio: prepared, cleanup: { self.cleanups += 1 })
    }
    func transcribe(audio: CapturedAudio, language: String) async throws -> [TranscriptSegment] {
        transcribed = audio
        if fail { throw LLMError("Injected transcription failure") }
        return [TranscriptSegment(speaker: "Alex", text: "Alex will send the report Friday.", startOffset: 0, endOffset: 3)]
    }
    func diarize(_ segments: [TranscriptSegment]) async throws -> [TranscriptSegment] { segments }
    func diarize(_ segments: [TranscriptSegment], audio: CapturedAudio, report: @escaping @Sendable (ProcessingProgress) -> Void) async throws -> [TranscriptSegment] {
        matched = audio; return segments
    }
    func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
        guard cleanups > 0 else { throw LLMError("Preparation must be released before summary") }
        return MeetingSummary(overall: "Alex will send the report Friday.")
    }
}
actor TokenSummaryHTTP: HTTPClient {
    var calls = 0
    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        calls += 1
        let object: [String: Any] = ["choices": [["finish_reason": "stop", "message": ["content": "{\"overall\":\"The team discussed the report.\",\"key_points\":[],\"decisions\":[],\"action_items\":[]}"]]],
            "usage": ["prompt_tokens": 1000, "completion_tokens": 30]]
        return HTTPResponse(statusCode: 200, body: try JSONSerialization.data(withJSONObject: object))
    }
}
do {
    let probe = PreparationProbe()
    let pipeline = PipelineProcessor(transcriber: probe, diarizer: probe, summarizer: probe,
        audioPreparer: probe, stageAdmission: { probe.admissions += 1 })
    var meeting = Meeting(title: "Shared preparation", startedAt: t0, createdAt: t0, lastActivityAt: t0)
    let result = try await pipeline.process(meeting: meeting, audio: CapturedAudio(), report: { _ in })
    check(probe.preparations == 1 && probe.cleanups == 1 && probe.transcribed == probe.matched && probe.matched == probe.prepared,
          "transcription and acoustic matching share one preparation, released before summarization")
    check(probe.admissions == 4, "preparation and each model-free stage boundary check background admission")
    probe.fail = true
    do { _ = try await pipeline.process(meeting: meeting, audio: CapturedAudio(), report: { _ in }); check(false, "injected preparation consumer failure") }
    catch { check(probe.cleanups == 2, "failed transcription cleans its shared preparation") }
    meeting.transcript = result.segments
    _ = try await pipeline.process(meeting: meeting, audio: CapturedAudio(), report: { _ in })
    check(probe.preparations == 2, "summary-only retries do not prepare or decode source audio")

    let cancelledAfterPreparation = PreparationProbe()
    let admissionRace = PipelineProcessor(transcriber: cancelledAfterPreparation, diarizer: cancelledAfterPreparation,
        summarizer: cancelledAfterPreparation, audioPreparer: cancelledAfterPreparation, stageAdmission: {
            cancelledAfterPreparation.admissions += 1
            if cancelledAfterPreparation.admissions == 2 { throw CancellationError() }
        })
    do { _ = try await admissionRace.process(meeting: Meeting(title: "Capture won", startedAt: t0, createdAt: t0, lastActivityAt: t0), audio: CapturedAudio(), report: { _ in })
        check(false, "admission lost after preparation must not start a recognizer")
    } catch is CancellationError {
        check(cancelledAfterPreparation.cleanups == 1 && cancelledAfterPreparation.transcribed == nil,
              "losing admission during preparation cleans the mix before any recognizer starts")
    }

    let http = TokenSummaryHTTP()
    let summarizer = LocalJSONSummarizer(model: "fixture", http: http, countTokens: { messages in
        let prompt = messages.last!["content"]!
        let source = prompt.components(separatedBy: "<transcript>\n").last!.components(separatedBy: "\n</transcript>").first!
        return source.count + 500
    })
    _ = try await summarizer.summarize(segments: [TranscriptSegment(speaker: "Alex", text: String(repeating: "alpha ", count: 1000))], title: "Context")
    let calls = await http.calls
    check(calls >= 2, "token admission splits oversized inputs before wasting a generation or truncating source content")
    let measurements = await ProcessingMeasurements.shared.snapshot()
    check(measurements.contains { $0.stage == "summary.section" && $0.inputTokens == 1000 && $0.outputTokens == 30 },
          "summary diagnostics capture actual runtime token usage without prompt text")
} catch { check(false, "shared preparation/context: \(error)") }

section("meeting presentation follows user-visible state and recovery")
do {
    var meeting = Meeting(title: "Review", status: .processing, startedAt: t0, createdAt: t0, lastActivityAt: t0)
    check(MeetingPresentation.status(meeting, work: .queued(position: 2)) == ProcessingWorkState.queued(position: 2).description,
          "meeting list and detail use the same waiting state")
    check(MeetingPresentation.status(meeting, work: .deferred(reason: "a recording is in progress")).contains("recording"),
          "deferred status explains why notes are waiting")
    check(MeetingPresentation.status(meeting, work: .deferred(reason: "a recording is in progress"), compact: true) == "Waiting",
          "badges keep the detailed waiting reason in the body rather than stretching the title row")
    check(MeetingPresentation.activity(.diarizing).contains("speakers"), "speaker analysis uses a user-recognizable activity name")
    meeting.status = .failed
    meeting.transcript = [TranscriptSegment(speaker: "Alex", text: "Send the notes Friday.")]
    check(MeetingPresentation.recovery(meeting).contains("transcript is saved"), "summary retry explains that the existing transcript is available")
    check(!MeetingPresentation.recovery(meeting).contains("Transcribe again"), "recovery does not offer retranscription without a recording")
    meeting.audioFileURLs = [.mic: URL(fileURLWithPath: "/isolated/recording.wav")]
    check(MeetingPresentation.recovery(meeting).contains("Transcribe again"), "saved recordings offer a fresh transcription as an alternative")
    meeting.audioFileURLs = [:]
    meeting.processingRequest = ProcessingRequest(settings: AppSettings(), reuseTranscript: false)
    check(MeetingPresentation.status(meeting) == "Ready to resume" && !MeetingPresentation.recovery(meeting).contains("finish the summary"),
          "interrupted retranscription does not falsely promise a summary-only resume")
    var settings = AppSettings()
    settings.showToasts.toggle()
    check(!MeetingPresentation.settingsChanged(meeting, current: settings), "unrelated notification settings do not produce a processing-settings warning")
    settings.keepAudioAfterSummary.toggle()
    check(MeetingPresentation.settingsChanged(meeting, current: settings), "changed saved-recording choices are explained for an existing attempt")
    meeting.processingRequest = nil; meeting.transcript = []
    check(MeetingPresentation.recovery(meeting).contains("permissions"), "a missing recording leads to audio setup rather than a misleading summary retry")
    meeting.status = .summarized
    check(MeetingPresentation.status(meeting) != meeting.status.rawValue, "completed badges do not expose persisted enum values")
    meeting.status = .failed; meeting.summary = MeetingSummary(overall: "Saved notes")
    meeting.pendingArtifactDeletion = [URL(fileURLWithPath: "/isolated/temporary.wav")]
    check(MeetingPresentation.recovery(meeting).contains("summary is saved"), "file cleanup failures do not claim that summary generation failed")
}

section("Voice profile review and durable summary attribution")
do {
    struct ReferenceSummarizer: Summarizer {
        let failReduction: Bool
        func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
            if segments.first?.speaker == "Summary" {
                if failReduction { throw LLMError("Fixture reduction failure") }
                return MeetingSummary(overall: "Budget review with [[voice:1]].",
                    decisions: ["Meeting approved the budget."])
            }
            if segments.contains(where: { $0.speaker == "Speaker 1" }) {
                return MeetingSummary(overall: "[[voice:1]] will send the budget Friday.",
                    actionItems: ["[[voice:1]] will send the budget Friday.", "Blair will publish the notes."])
            }
            return MeetingSummary(overall: "The meeting discussed speakers.",
                keyPoints: ["[[voice:99]] flagged a risk."])
        }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-profile-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let registryURL = root.appendingPathComponent("voice/profiles.json")
    let index = root.appendingPathComponent("meetings.json")
    let voices = VoiceProfileStore(url: registryURL)
    let store = MeetingStore(url: index, voiceProfileStore: voices)
    let engine = MeetingEngine()
    var meeting = engine.start(title: "Planning")
    meeting.transcript = [
        TranscriptSegment(speaker: "Speaker 1", text: String(repeating: "Budget notes and discussion. ", count: 9), startOffset: 0, endOffset: 8),
        TranscriptSegment(speaker: "Speaker 2", text: String(repeating: "Risk notes and discussion. ", count: 9), startOffset: 10, endOffset: 18)
    ]
    let pipeline = PipelineProcessor(transcriber: StubTranscriber(segs: []), diarizer: IdentityDiarizer(),
        summarizer: ChunkingSummarizer(inner: ReferenceSummarizer(failReduction: false), transcriptBudget: 256), identifySpeakers: true)
    let result = try await pipeline.process(meeting: meeting, audio: CapturedAudio(), report: { _ in })
    let fallback = PipelineProcessor(transcriber: StubTranscriber(segs: []), diarizer: IdentityDiarizer(),
        summarizer: ChunkingSummarizer(inner: ReferenceSummarizer(failReduction: true), transcriptBudget: 256), identifySpeakers: true)
    let fallbackResult = try await fallback.process(meeting: meeting, audio: CapturedAudio(), report: { _ in })
    let revision = result.summary.speakerReferences!.revision
    check(result.summary.keyPoints.contains("a speaker flagged a risk."), "unknown references become generic instead of assigning another speaker")
    check(fallbackResult.summary.renderingSpeakers([1: "Alex"]).actionItems.contains("Alex will send the budget Friday."),
        "structural fallback keeps typed speaker references")
    check(result.summary.renderingSpeakers([1: "Alex"]).actionItems.contains("Blair will publish the notes."),
        "assigning a voice preserves the literal name of an action owner mentioned in the meeting")
    meeting.summary = result.summary
    meeting.status = .summarized
    meeting.transcript = []
    check(store.save([meeting]), "structured summary saves without retaining a transcript")
    let key = MeetingSpeakerReference(meetingID: meeting.id, summaryRevision: revision, speakerID: 1)
    let second = engine.start(title: "Follow-up")
    var other = second
    other.status = .summarized
    other.summary = result.summary
    let otherKey = MeetingSpeakerReference(meetingID: other.id, summaryRevision: revision, speakerID: 1)

    let clean = VoiceEmbedding(model: "fixture", values: [1] + Array(repeating: 0, count: 191))!
    let different = VoiceEmbedding(model: "fixture", values: [0, 1] + Array(repeating: 0, count: 190))!
    let now = Date()
    var library = VoiceProfileLibrary()
    library.review(meetingID: meeting.id, summary: result.summary,
        evidence: [VoiceEvidence(speaker: "Speaker 1", clean: [clean])], segments: result.segments,
        storeExcerpts: true, now: now)
    check(library.pendingReviews(for: meeting, now: now).first?.excerpts.isEmpty == false, "explicit opt-in attaches a short review excerpt")
    library.review(meetingID: other.id, summary: result.summary,
        evidence: [VoiceEvidence(speaker: "Speaker 1", clean: [clean])], segments: result.segments,
        storeExcerpts: false, now: now)
    check(library.relatedMeetingCount(for: library.pendingReviews(for: meeting, now: now).first!, now: now) == 1,
        "a recurring unnamed voice can be reviewed before creating a profile")
    library.dismiss(otherKey)
    var expiry = library
    expiry.prune(now: now.addingTimeInterval(8 * 86_400))
    check(expiry.pendingReviews(for: meeting, now: now.addingTimeInterval(8 * 86_400)).first?.excerpts == [],
        "review text expires before the candidate embedding")
    expiry.prune(now: now.addingTimeInterval(31 * 86_400))
    check(expiry.pendingReviews(for: meeting, now: now.addingTimeInterval(31 * 86_400)).isEmpty, "unused candidates expire")
    check(library.createProfile(for: key, now: now), "a clean confirmed candidate creates an unnamed profile")
    let first = library.linkedProfile(for: key)!
    check(first.displayName == "Speaker Profile 001", "a new profile has a stable readable label")
    check(library.pendingReviews(for: meeting, now: now).isEmpty, "identification purges temporary review data")
    library.review(meetingID: other.id, summary: result.summary,
        evidence: [VoiceEvidence(speaker: "Speaker 1", clean: [], tentative: clean)], segments: result.segments,
        storeExcerpts: false, now: now)
    let tentative = library.pendingReviews(for: other, now: now).first
    check(tentative?.suggestedProfileID == first.id && tentative?.canCreateProfile == false,
        "a noisy probe can suggest a link without becoming an enrollment sample")
    check(library.link(otherKey, to: first.id, now: now) && library.linkedMeetingCount(for: first.id) == 2,
        "confirming a tentative link updates both meetings without enrolling that probe")
    let afterLink = try JSONSerialization.jsonObject(with: JSONEncoder().encode(library)) as? [String: Any]
    let storedProfiles = afterLink?["profiles"] as? [[String: Any]]
    check((storedProfiles?.first?["samples"] as? [[String: Any]])?.count == 1, "a confirmed noisy probe contributes zero profile samples")
    library.rename(first.id, to: "Alex Rivera")
    check(voices.save(library) && store.save([meeting, other]), "speaker edits save the library and refresh managed text")
    let reloadedVoices = VoiceProfileStore(url: registryURL)
    let reopenedStore = MeetingStore(url: index, voiceProfileStore: reloadedVoices)
    let reopened = reopenedStore.load()
    check(reopened.count == 2 && reopened.allSatisfy { $0.transcript.isEmpty &&
        $0.summaryText(speakerNames: reloadedVoices.load().names(for: $0)).contains("Alex Rivera will send the budget Friday") },
        "renaming resolves in both summaries after a restart with no transcripts")
    let markdown = try String(contentsOf: reopened.first!.contentFiles!.summaryMarkdown!, encoding: .utf8)
    check(markdown.contains("Alex Rivera will send the budget Friday") && !markdown.contains("[[voice:"),
        "managed Markdown contains rendered names rather than markers")
    let alternative = MeetingSpeakerReference(meetingID: other.id, summaryRevision: revision, speakerID: 2)
    library.review(meetingID: other.id, summary: result.summary,
        evidence: [VoiceEvidence(speaker: "Speaker 2", clean: [different])], segments: result.segments, storeExcerpts: false, now: now)
    check(library.createProfile(for: alternative, now: now), "a second clean speaker gets its own profile")
    let alternate = library.linkedProfile(for: alternative)!
    check(library.merge(alternate.id, into: first.id) && library.linkedProfile(for: alternative)?.id == first.id,
        "merged profiles resolve previous links without rewriting summary content")
    library.undoMerge(alternate.id)
    check(library.linkedProfile(for: alternative)?.id == alternate.id, "undo restores links to the original profile")
    library.unlink(otherKey)
    check(library.linkedProfile(for: otherKey) == nil && library.linkedProfile(for: key)?.id == first.id,
        "unlinking one meeting keeps other references intact")
    library.undoLink(otherKey)
    check(library.linkedProfile(for: otherKey)?.id == first.id, "undo restores the previous meeting link")
    library.deleteProfile(first.id)
    check(library.names(for: meeting).isEmpty && meeting.summaryText(speakerNames: library.names(for: meeting)).contains("Speaker 1"),
        "deletion restores the original meeting label")
} catch { check(false, "voice profile fixture: \(error)") }

section("Voice review survives normal meeting cleanup")
do {
    struct ProfileDiarizerFixture: VoiceEvidenceDiarizer {
        let sample: VoiceEmbedding
        func diarize(_ segments: [TranscriptSegment]) async throws -> [TranscriptSegment] { segments }
        func diarize(_ segments: [TranscriptSegment], audio: CapturedAudio,
                     report: @escaping @Sendable (ProcessingProgress) -> Void) async throws -> [TranscriptSegment] { segments }
        func analyzeVoices(_ segments: [TranscriptSegment], audio: CapturedAudio,
                           report: @escaping @Sendable (ProcessingProgress) -> Void) async throws -> VoiceAnalysis {
            VoiceAnalysis(segments: segments, evidence: [VoiceEvidence(speaker: "Speaker 1", clean: [sample])])
        }
    }
    struct ProfileSummaryFixture: Summarizer {
        func summarize(segments: [TranscriptSegment], title: String) async throws -> MeetingSummary {
            MeetingSummary(overall: "[[voice:1]] committed to send notes Friday.")
        }
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-retention-test-\(UUID())")
    let previousRoot = RecordingsDirectory.baseDirectory
    let recordings = root.appendingPathComponent("recordings")
    RecordingsDirectory.baseDirectory = { recordings }
    defer {
        RecordingsDirectory.baseDirectory = previousRoot
        try? FileManager.default.removeItem(at: root)
    }
    let profilesURL = root.appendingPathComponent("voice/profiles.json")
    let meetingURL = root.appendingPathComponent("meetings.json")
    let voiceStore = VoiceProfileStore(url: profilesURL)
    let store = MeetingStore(url: meetingURL, voiceProfileStore: voiceStore)
    var settings = AppSettings(storageDirectory: root)
    settings.recognizeVoicesAcrossMeetings = true
    let sample = VoiceEmbedding(model: "fixture", values: [1] + Array(repeating: 0, count: 191))!
    let transcript = [TranscriptSegment(speaker: "Speaker 1", text: "I will send notes by Friday.", startOffset: 0, endOffset: 6)]
    let pipeline = PipelineProcessor(transcriber: StubTranscriber(segs: transcript),
        diarizer: ProfileDiarizerFixture(sample: sample), summarizer: ProfileSummaryFixture(), identifySpeakers: true)
    let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: recordings),
        processor: pipeline, settings: settings, settingsStore: .inMemory(initial: settings),
        meetingStore: store, voiceProfileStore: voiceStore)
    let started = await vm.startAsync(title: "Retention fixture")
    await vm.stopAsync()
    guard let saved = vm.meeting(id: started.id) else { throw LLMError("Voice fixture was not saved") }
    check(saved.status == .summarized && saved.audioFileURLs.isEmpty && saved.transcript.isEmpty,
        "normal retention clears recording and transcript with recognition enabled")
    let reopenedVoiceStore = VoiceProfileStore(url: profilesURL)
    let reopenedStore = MeetingStore(url: meetingURL, voiceProfileStore: reopenedVoiceStore)
    let reopened = TranscriberViewModel(capture: RecordingAudioCapture(directory: recordings),
        settings: settings, settingsStore: .inMemory(initial: settings),
        meetingStore: reopenedStore, voiceProfileStore: reopenedVoiceStore)
    if let review = reopened.voiceProfiles.pendingReviews(for: saved).first {
        check(review.excerpts.isEmpty, "profile review does not retain text with excerpts disabled")
        reopened.createVoiceProfile(for: review.id)
        let profile = reopened.voiceProfiles.linkedProfile(for: review.id)!
        reopened.renameVoiceProfile(profile.id, to: "Jordan")
        let names = reopened.voiceProfiles.names(for: saved)
        check(saved.summaryText(speakerNames: names).contains("Jordan committed to send notes Friday"),
            "a restarted app names the speaker after the original artifacts are gone")
    } else {
        check(false, "the completed meeting keeps its pending voice review on relaunch")
    }
} catch { check(false, "voice retention fixture: \(error)") }

section("cloud summary model discovery and saved choices")
do {
    let openAI = FakeHTTP(status: 200, body: Data(#"{"data":[{"id":"gpt-4o-mini","created":100,"shutdown_date":"2027-01-14"},{"id":"gpt-6-luna","created":200},{"id":"gpt-realtime-2","created":300},{"id":"text-embedding-3-large","created":300},{"id":"ft:gpt-4.1-mini:team:custom:abc","created":190},{"id":"gpt-6-luna","created":199}]}"#.utf8))
    let catalog = CloudSummaryModelCatalog(http: openAI)
    let available = try await catalog.list(provider: .openAI, apiKey: "fixture-key")
    check(available.map(\.id) == ["gpt-6-luna", "ft:gpt-4.1-mini:team:custom:abc", "gpt-4o-mini"],
          "OpenAI lists active text models and custom models before retiring selections")
    check(available.last?.retirementDate == "2027-01-14" && available.last?.retiring == true,
          "OpenAI retirement details travel with the model")
    check(openAI.lastRequest?.url.path == "/v1/models" && openAI.lastRequest?.method == "GET" &&
          openAI.lastRequest?.headers["Authorization"] == "Bearer fixture-key" && openAI.lastRequest?.body == nil,
          "OpenAI discovery sends an authenticated GET with no meeting data")

    actor ClaudeCatalogFixture: HTTPClient {
        var requests: [HTTPRequest] = []
        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            requests.append(request)
            let text = requests.count == 1
                ? #"{"data":[{"id":"claude-new","display_name":"Claude New"},{"id":"claude-old","lifecycle":"deprecated","retires_at":"2027-02-01T00:00:00Z"}],"has_more":true,"last_id":"next + marker"}"#
                : #"{"data":[{"id":"claude-fast","display_name":"Claude Fast"},{"id":"claude-gone","lifecycle":"retired"}],"has_more":false}"#
            return HTTPResponse(statusCode: 200, body: Data(text.utf8))
        }
    }
    let claudeClient = ClaudeCatalogFixture()
    let claude = try await CloudSummaryModelCatalog(http: claudeClient).list(provider: .anthropic, apiKey: "fixture-key")
    let requests = await claudeClient.requests
    let cursor = requests.last.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false) }?
        .queryItems?.first(where: { $0.name == "after_id" })?.value
    check(requests.count == 2 && cursor == "next + marker", "Anthropic follows the catalog cursor across pages")
    check(requests.allSatisfy { $0.url.host == "api.anthropic.com" && $0.method == "GET" &&
        $0.headers["x-api-key"] == "fixture-key" && $0.body == nil },
          "Anthropic keeps catalog requests on the provider host and sends no meeting data")
    check(claude.map(\.id) == ["claude-new", "claude-fast", "claude-old"] && claude.first?.displayName == "Claude New",
          "Anthropic shows model names, omits retired models, and keeps deprecated models at the end")
    let restricted = CloudSummaryModelCatalog(http: FakeHTTP(status: 403, body: Data()))
    do {
        _ = try await restricted.list(provider: .openAI, apiKey: "fixture-key")
        check(false, "restricted model discovery must report the provider status")
    } catch HTTPError.badStatus(403) {
        check(true, "restricted model discovery preserves the provider status for the settings message")
    }
    let modernHTTP = FakeHTTP(status: 200, body: Data(#"{"choices":[{"message":{"content":"Summary"}}]}"#.utf8))
    _ = try await OpenAISummarizer(model: "gpt-6-luna", apiKey: { "fixture-key" }, http: modernHTTP)
        .summarize(segments: [], title: "Fixture")
    let modernBody = try JSONSerialization.jsonObject(with: modernHTTP.lastRequest!.body!) as? [String: Any]
    check(modernBody?["temperature"] == nil, "modern OpenAI models receive provider-default sampling")

    let settingsStore = SettingsStore.inMemory(initial: AppSettings(summaryBackend: .openai, summaryModel: "chosen-openai"))
    let vm = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), settings: settingsStore.load(),
                                  settingsStore: settingsStore)
    vm.updateSettings { $0.summaryBackend = .anthropic }
    vm.updateSettings { $0.summaryModel = "chosen-claude" }
    vm.updateSettings { $0.summaryBackend = .openai }
    check(vm.settings.summaryModel == "chosen-openai", "switching providers restores the chosen OpenAI model")
    let roundTrip = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settingsStore.load()))
    let reopened = TranscriberViewModel(capture: RecordingAudioCapture(directory: suiteRecordings), settings: roundTrip)
    reopened.updateSettings { $0.summaryBackend = .anthropic }
    check(reopened.settings.summaryModel == "chosen-claude", "the saved Anthropic model survives serialization and a provider switch")
} catch {
    check(false, "cloud model catalog: \(error)")
}

// MARK: - Report
print("\n\(passed) passed, \(failed) failed")
if failed > 0 {
    exit(1)
}
