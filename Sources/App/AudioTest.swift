import SwiftUI

#if canImport(TranscriberCore)
import TranscriberCore
#endif

@MainActor
final class AudioTest: ObservableObject {
    struct Reading {
        var levels: [AudioSource: Float] = [:]
        var heard: Set<AudioSource> = []
        var errors: [AudioSource: AudioCaptureError] = [:]
        var secondsRemaining: Int?
    }

    @Published private(set) var reading: Reading?
    @Published private(set) var isRunning = false
    private var task: Task<Void, Never>?

    init(reading: Reading? = nil) {
        self.reading = reading
    }

    func start(settings: AppSettings) {
        let sources = settings.requestedSources
        guard !isRunning, !sources.isEmpty else { return }
        let input = settings.inputDeviceID
        isRunning = true
        reading = Reading()
        task = Task {
            defer {
                reading?.levels = [:]
                reading?.secondsRemaining = nil
                isRunning = false
                task = nil
            }
            let capture = AVAudioCapture(inputDeviceUID: { input })
            guard !Task.isCancelled else { return }
            do {
                let session = try await capture.startMonitoring(sources: sources)
                await observe(capture, sources: sources)
                _ = try await session.stop()
            } catch {
                reading?.errors = capture.status
            }
        }
    }

    func stop() { task?.cancel() }

    func clear() {
        stop()
        reading = nil
    }

    private func observe(_ capture: AVAudioCapture, sources: Set<AudioSource>) async {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(15))
        while !Task.isCancelled, clock.now < end, var snapshot = reading {
            snapshot.levels = capture.takeMonitoringLevels()
            snapshot.errors = capture.status
            snapshot.secondsRemaining = max(1, Int(clock.now.duration(to: end).components.seconds) + 1)
            for (source, level) in snapshot.levels where level >= (source == .mic ? 0.004 : 0.0001) {
                snapshot.heard.insert(source)
            }
            reading = snapshot
            if sources.isSubset(of: snapshot.errors.keys) { break }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch { break }
        }
    }
}

struct AudioTestView: View {
    @EnvironmentObject private var test: AudioTest
    @ObservedObject var vm: TranscriberViewModel
    let canStart: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Test your audio").font(.headline)
            Text(instructions)
                .font(.callout)
                .foregroundStyle(.secondary)
            if let reading = test.reading {
                if vm.settings.captureMic { meter(.mic, reading: reading) }
                if vm.settings.captureSystem { meter(.system, reading: reading) }
            }
            HStack {
                if test.isRunning {
                    Button("Stop test", action: test.stop)
                    if let seconds = test.reading?.secondsRemaining {
                        Text("\(seconds) seconds remaining").monospacedDigit()
                    } else {
                        Text("Opening audio sources…")
                    }
                } else {
                    Button(test.reading == nil ? "Run audio test" : "Test again") {
                        test.start(settings: vm.settings)
                    }
                    .disabled(!canStart || vm.settings.requestedSources.isEmpty)
                }
            }
        }
        .onChange(of: vm.settings.requestedSources) { _, _ in test.clear() }
        .onChange(of: vm.settings.inputDeviceID) { _, _ in test.clear() }
        .onChange(of: vm.isStarting) { _, starting in if starting { test.clear() } }
        .onDisappear(perform: test.clear)
    }

    private var instructions: String {
        let action: String
        if vm.settings.captureMic && vm.settings.captureSystem {
            action = "Speak into your microphone and play sound in another app."
        } else if vm.settings.captureMic {
            action = "Speak into your microphone."
        } else {
            action = "Play sound in another app."
        }
        return "\(action) The 15-second test saves no audio."
    }

    private func meter(_ source: AudioSource, reading: AudioTest.Reading) -> some View {
        let title = source == .mic ? "Microphone" : "Other apps"
        let heard = reading.heard.contains(source)
        let level = reading.levels[source] ?? 0
        let error = reading.errors[source]
        return VStack(alignment: .leading, spacing: 4) {
            LevelBar(title: title, level: min(1, level.squareRoot() * 2),
                     icon: source == .mic ? "mic.fill" : "speaker.wave.2.fill", active: test.isRunning && error == nil)
                .accessibilityHidden(true)
            if let error {
                Text(error == .microphoneNotAuthorized ? "Grant microphone access above, then test again." : error.description)
                    .foregroundStyle(Color.orange)
            } else if heard {
                Label("Sound detected", systemImage: "checkmark.circle.fill")
                    .accessibilityLabel("\(title): sound detected")
                    .foregroundStyle(Color.green)
            } else if test.isRunning {
                Text("Listening for sound")
                    .accessibilityLabel("\(title): listening for sound")
                    .foregroundStyle(.secondary)
            } else {
                Text("No sound detected. \(retryHint(for: source))")
                    .accessibilityLabel("\(title): no sound detected. \(retryHint(for: source))")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
    private func retryHint(for source: AudioSource) -> String {
        if source == .mic { return "Speak into the selected microphone and check that it’s unmuted." }
        let permission: String
        if #available(macOS 14.2, *) { permission = "System Audio Recording" }
        else { permission = "Screen Recording" }
        return "Play sound in another app and check \(permission) access."
    }

}
