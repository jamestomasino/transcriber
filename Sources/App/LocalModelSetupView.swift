import SwiftUI
#if canImport(TranscriberCore)
import TranscriberCore
#endif

private struct LocalModelDownloadsEnabledKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var localModelDownloadsEnabled: Bool {
        get { self[LocalModelDownloadsEnabledKey.self] }
        set { self[LocalModelDownloadsEnabledKey.self] = newValue }
    }
}

private func displayModelText(_ value: String) -> String {
    value.replacingOccurrences(of: "Q4_K_M", with: "4-bit").replacingOccurrences(of: "-GGUF", with: "")
        .replacingOccurrences(of: "Whisper runtime", with: "transcription tools")
        .replacingOccurrences(of: "Summary runtime", with: "summary tools")
        .replacingOccurrences(of: "Speaker analysis runtime", with: "speaker identification tools")
        .replacingOccurrences(of: "Speaker segmentation", with: "speaker identification model")
        .replacingOccurrences(of: "Speaker voice embeddings", with: "voice matching model")
}

struct LocalModelDownloadBanner: View {
    @ObservedObject private var status = LocalModelStatus.shared
    var body: some View {
        if let activity = status.activity {
            VStack(alignment: .leading, spacing: 4) {
                Text(displayModelText(activity)).font(.callout)
                ProgressView(value: status.fraction)
                Text("These downloads do not include your recordings or transcripts.").font(.caption).foregroundStyle(.secondary)
            }.padding(12)
        }
    }
}

struct LocalModelSetupView: View {
    private struct Selection: Equatable {
        let whisper: String?
        let speakerIdentification: Bool
        let summary: String?

        init(settings: AppSettings) {
            whisper = settings.transcriptionBackend == .whisper ? settings.whisperModel : nil
            speakerIdentification = settings.transcriptionBackend != .deepgram
            summary = settings.summaryBackend == .localModel ? settings.summaryModel : nil
        }

        var needsDownloads: Bool { speakerIdentification || summary != nil }

        func prepare() async throws {
            if let whisper {
                guard let spec = WhisperCatalog.spec(id: whisper), spec.sha256 != nil else {
                    throw LocalInferenceError("Select a supported Whisper model.")
                }
                _ = try await LocalModelAssets.shared.ensure(spec)
                _ = try await LocalModelAssets.shared.runtime(whisper: true)
            }
            if speakerIdentification { _ = try await SpeakerAssets.prepare() }
            if let summary {
                let option = try await SummaryModelRegistry.shared.option(id: summary)
                guard SummaryModelFit.fits(option, memoryBytes: ProcessInfo.processInfo.physicalMemory) else {
                    throw LocalInferenceError("Choose a smaller summary model for this Mac.")
                }
                _ = try await LocalModelAssets.shared.ensure(option.asset)
                _ = try await LocalModelAssets.shared.runtime(whisper: false)
            }
        }
    }

    @ObservedObject var vm: TranscriberViewModel
    var onDownloadActivityChanged: (Bool) -> Void = { _ in }
    var finishSetup: (() -> Void)?
    @ObservedObject private var status = LocalModelStatus.shared
    @Environment(\.localModelDownloadsEnabled) private var enabled
    @State private var message: String?
    @State private var readySelection: Selection?
    @State private var task: Task<Void, Never>?

    static func needsDownloads(_ settings: AppSettings) -> Bool {
        Selection(settings: settings).needsDownloads
    }

    private var selection: Selection { Selection(settings: vm.settings) }
    private var ready: Bool { readySelection == selection }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(selection.whisper == nil && selection.summary == nil
                 ? "Download speaker identification tools once to label voices on this Mac."
                 : "Download the models needed for your on-device options. Once downloaded, they work offline.")
                .font(.callout).foregroundStyle(.secondary)

            if finishSetup != nil {
                VStack(alignment: .leading, spacing: 5) {
                    if let id = selection.whisper, let model = WhisperCatalog.spec(id: id) {
                        Label("Whisper \(model.displayName)", systemImage: "text.quote")
                    }
                    if selection.speakerIdentification {
                        Label("Speaker identification · about 65 MB", systemImage: "person.wave.2")
                    }
                    if let id = selection.summary {
                        Label(SummaryModelCatalog.spec(id: id)?.displayName ?? "Selected summary model", systemImage: "doc.text")
                    }
                }
                .font(.callout)
            }

            if let activity = status.activity {
                Text(displayModelText(activity)).font(.caption)
                ProgressView(value: status.fraction)
            }
            if let message { Text(message).font(.callout).foregroundStyle(.secondary) }

            DisclosureGroup("Download details") {
                HStack {
                    if selection.whisper != nil {
                        Link("Whisper model source", destination: URL(string: "https://huggingface.co/ggerganov/whisper.cpp")!)
                    }
                    if selection.summary != nil {
                        Link("Qwen model and license", destination: URL(string: "https://huggingface.co/Qwen/Qwen3.5-4B")!)
                    }
                }
                .font(.caption)
                if finishSetup == nil && selection.whisper != nil && selection.summary != nil {
                    Text("The standard Whisper and Qwen models together need about 4.2 GB, plus supporting files.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if finishSetup == nil && selection.speakerIdentification {
                    Text("Speaker identification needs about 65 MB.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if finishSetup != nil && !ready {
                Text("If you download later, any missing models will download when you process your first meeting.")
                    .font(.callout).foregroundStyle(.secondary)
            }

            HStack {
                if let finishSetup, ready {
                    Button("Finish setup", action: finishSetup)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(task == nil ? "Download selected models" : "Downloading…", action: download)
                        .disabled(task != nil || !enabled)
                    if task != nil {
                        Button("Cancel download") { task?.cancel() }
                    } else if let finishSetup {
                        Button("Download later", action: finishSetup)
                    }
                }
            }
        }
        .onChange(of: selection) { _, _ in
            readySelection = nil
            message = nil
            if finishSetup != nil { task?.cancel() }
        }
        .onDisappear {
            if finishSetup != nil {
                task?.cancel()
                onDownloadActivityChanged(false)
            }
        }
    }

    private func download() {
        let requested = selection
        message = nil
        onDownloadActivityChanged(true)
        task = Task {
            defer {
                task = nil
                onDownloadActivityChanged(false)
            }
            do {
                try await requested.prepare()
                try Task.checkCancellation()
                readySelection = requested
                message = "Your selected models are ready to use offline."
            } catch is CancellationError {
                message = "Download cancelled. You can retry it later."
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

struct SummaryModelSelectionView: View {
    @ObservedObject var vm: TranscriberViewModel
    @StateObject private var manager = SummaryModelManager()
    @Environment(\.localModelDownloadsEnabled) private var enabled
    @State private var choice = ""
    private var choiceID: String { choice.isEmpty ? vm.settings.summaryModel : choice }
    private var selected: SummaryModelOption? { manager.models.first { $0.id == choiceID } }
    private func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
    private var memoryDescription: String { ByteCountFormatter.string(fromByteCount: Int64(manager.memoryBytes), countStyle: .memory) }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Selected: \(displayModelText(manager.models.first { $0.id == vm.settings.summaryModel }?.asset.displayName ?? "Selected local model"))")
                .font(.callout)
            Picker("Available summary models", selection: Binding(get: { choiceID }, set: { choice = $0 })) {
                ForEach(manager.models) { model in
                    Text(displayModelText(model.asset.displayName) + (model.id == manager.recommendedID ? " · Suggested for this Mac" : "")).tag(model.id)
                }
                if !manager.models.contains(where: { $0.id == vm.settings.summaryModel }) {
                    Text("Selected model · check available models for details").tag(vm.settings.summaryModel)
                }
            }.disabled(manager.busy)
            if let option = selected {
                Text("\(size(option.asset.sizeBytes)) download · \(option.license)")
                    .font(.caption).foregroundStyle(.secondary)
                Link("Model details and source", destination: option.sourceURL).font(.caption)
                if !SummaryModelFit.fits(option, memoryBytes: manager.memoryBytes) {
                    Text("This model needs more memory. Choose a smaller model for this Mac.").font(.caption).foregroundStyle(.secondary)
                }
                if !SummaryModelFit.knownArchitectures.contains(option.architecture) {
                    Text("This model may require a newer version of Transcriber. Compatibility is checked before switching.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if manager.checked.contains(option.id) { Text("Previously checked for compatibility on this Mac.").font(.caption).foregroundStyle(.secondary) }
            }
            HStack {
                Button("Check available models") { manager.scan() }.disabled(manager.busy || !enabled)
                Button("Download and use") { if let selected { manager.install(selected, vm: vm) } }
                    .disabled(!enabled || manager.busy || !vm.canReplaceLocalModel || choiceID == vm.settings.summaryModel || selected.map { !SummaryModelFit.fits($0, memoryBytes: manager.memoryBytes) } != false)
                if manager.busy { Button("Cancel") { manager.cancel() } }
            }
            Text("Suggestions are based on this Mac’s \(memoryDescription) of memory. Your current model stays available until its replacement is ready. Allow space for both downloads while switching.")
                .font(.caption).foregroundStyle(.secondary)
            if !vm.canReplaceLocalModel { Text("Finish or cancel pending meetings before changing the downloaded summary model.").font(.caption).foregroundStyle(.secondary) }
            if let phase = manager.phase { ProgressView(); Text(displayModelText(phase)).font(.caption) }
            if let message = manager.message { Text(displayModelText(message)).font(.caption).foregroundStyle(.secondary) }
        }
        .task { if enabled { await manager.load(selectedID: vm.settings.summaryModel) } }
    }
}
