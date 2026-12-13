import SwiftUI
import AppKit

#if canImport(TranscriberCore)
import TranscriberCore
#endif

// MARK: - Settings (App)
//
// The settings window: the last mile that makes the app usable with a real
// backend. Bound to the view model's `settings` through `updateSettings`, so
// every change is persisted to settings.json (and reflected live, since
// `settings` is `@Published`). API keys are the one thing that must NOT go
// into settings.json — they are routed through the Keychain (`Keychain.set`),
// matching how `ProcessorFactory` reads them at run time.
//
// This lives in the App layer (not Core) because it touches the Keychain and
// SwiftUI; the underlying `AppSettings` + persistence stay pure in Core.
// Validation previews can exercise the views without reading credentials or
// changing operating-system permissions. Normal app interactions stay enabled.
private struct ExternalActionsEnabledKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    var externalActionsEnabled: Bool {
        get { self[ExternalActionsEnabledKey.self] }
        set { self[ExternalActionsEnabledKey.self] = newValue }
    }
}

struct SettingsView: View {
    @Environment(\.externalActionsEnabled) private var externalActionsEnabled
    @ObservedObject var vm: TranscriberViewModel
    var initialSetup = false
    @State private var inputDevices: [AudioInputDevice] = []

    /// A `Binding` that reads from `vm.settings` and writes through
    /// `updateSettings` (which persists). Using `updateSettings` for every
    /// write means a change is saved immediately and the `@Published` settings
    /// re-render the whole window.
    private func binding<T>(_ keyPath: WritableKeyPath<AppSettings, T>) -> Binding<T> {
        Binding(
            get: { vm.settings[keyPath: keyPath] },
            set: { newValue in vm.updateSettings { $0[keyPath: keyPath] = newValue } }
        )
    }

    var body: some View {
        Form {
            Section("Audio") {
                Toggle("Record microphone", isOn: binding(\.captureMic))
                Toggle("Record audio from other apps", isOn: binding(\.captureSystem))
                Picker("Microphone", selection: Binding(
                    get: { vm.settings.inputDeviceID ?? "" },
                    set: { uid in vm.updateSettings {
                        $0.inputDeviceID = uid.isEmpty ? nil : uid
                        $0.inputDeviceName = inputDevices.first(where: { $0.id == uid })?.name
                    } }
                )) {
                    Text("System default").tag("")
                    ForEach(inputDevices) { device in Text(device.name).tag(device.id) }
                    if let uid = vm.settings.inputDeviceID, !inputDevices.contains(where: { $0.id == uid }) {
                        Text("\(vm.settings.inputDeviceName ?? "Selected microphone") (disconnected)").tag(uid)
                    }
                }
                .disabled(!vm.settings.captureMic || vm.isRecording)
                Button("Refresh microphones") { inputDevices = AudioDevices.inputs() }
                    .disabled(!externalActionsEnabled)
                if vm.settings.requestedSources.isEmpty {
                    Text("Enable at least one audio source to start a meeting.").foregroundStyle(.orange)
                }
            }

            .disabled(vm.isRecording || vm.isStarting || vm.isStopping)

            Section {
                Toggle("Keep transcripts", isOn: binding(\.keepTranscriptAfterSummary))
                Toggle("Keep recordings", isOn: binding(\.keepAudioAfterSummary))
                Text("Summaries are always saved. Recordings and transcripts are deleted after a successful summary unless you choose to keep them.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if vm.meetings.contains(where: { $0.processingRequest != nil }) {
                    Text("Meetings already waiting or being prepared keep their earlier choices. Cancel their current attempt and try again to apply changes.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !initialSetup { StorageDirectoryRow(vm: vm) }
            } header: {
                Text("Storage")
            }

            Section("Transcription") {
                Picker("Transcribe with", selection: binding(\.transcriptionBackend)) {
                    Text("Whisper · on this Mac").tag(TranscriptionBackend.whisper)
                    Text("Apple Speech · on this Mac").tag(TranscriptionBackend.local)
                    Text("Deepgram · cloud").tag(TranscriptionBackend.deepgram)
                }
                Picker("Language", selection: binding(\.language)) {
                    ForEach(["en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh", "ar", "hi"], id: \.self) { code in
                        Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
                    }
                    if !["en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh", "ar", "hi"].contains(vm.settings.language) {
                        Text(Locale.current.localizedString(forIdentifier: vm.settings.language) ?? vm.settings.language).tag(vm.settings.language)
                    }
                }
                DisclosureGroup("Other languages") {
                    TextField("Language code", text: binding(\.language))
                    Text("For another language or region, enter its language code, such as en-US.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if vm.settings.transcriptionBackend == .whisper {
                    Picker("Whisper model", selection: binding(\.whisperModel)) {
                        ForEach(WhisperCatalog.selectable, id: \.id) { Text($0.displayName).tag($0.id) }
                    }
                    Text("Large v3 prioritizes detail; Turbo finishes faster. Speaker labels are estimates.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if vm.settings.transcriptionBackend == .local {
                    Text("Uses Apple Speech on this Mac. Language support depends on the speech models installed in macOS.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if vm.settings.transcriptionBackend == .deepgram {
                    Text("Audio is sent to Deepgram to create the transcript and speaker labels.")
                        .font(.caption).foregroundStyle(.secondary)
                    APIKeyRow(title: "Deepgram API key", keyID: "deepgram_api_key")
                }
            }

            if !initialSetup {
                Section("Local vocabulary") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Names, organizations, products, projects and acronyms")
                        ZStack(alignment: .topLeading) {
                            if vm.settings.transcriptionVocabulary.isEmpty {
                                Text("Acme\nProject Atlas\nNorthstar")
                                    .foregroundStyle(.tertiary)
                                    .padding(.horizontal, 5).padding(.vertical, 8)
                                    .allowsHitTesting(false)
                            }
                            TextEditor(text: binding(\.transcriptionVocabulary))
                                .scrollContentBackground(.hidden)
                                .frame(height: 110)
                                .accessibilityLabel("Local vocabulary words")
                        }
                        .background(.background)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                        Text("Add names and terms you use often, one per line. Your changes are saved automatically and help Whisper recognize their spelling.")
                            .font(.caption).foregroundStyle(.secondary)
                        let vocabulary = TranscriptionVocabulary(vm.settings.transcriptionVocabulary)
                        Text("\(vocabulary.terms.count) saved · \(vocabulary.includedTerms.count) used for transcription")
                            .font(.caption).foregroundStyle(.secondary)
                        if vocabulary.omittedCount > 0 {
                            Text("\(vocabulary.omittedCount) terms do not fit. Put the most important names first or shorten the list.")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        if vm.settings.transcriptionBackend != .whisper {
                            Text("These terms are used with Whisper. They stay saved when you choose another transcription service.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Applies to new transcripts. To use updated spellings for an earlier meeting, choose Transcribe again when its recording is saved.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section("Summary") {
                Picker("Summarize with", selection: binding(\.summaryBackend)) {
                    Text("Downloaded model · on this Mac").tag(SummaryBackend.localModel)
                    Text("Apple Intelligence · on this Mac").tag(SummaryBackend.local)
                    Text("OpenAI · cloud").tag(SummaryBackend.openai)
                    Text("Anthropic · cloud").tag(SummaryBackend.anthropic)
                }
                if vm.settings.summaryBackend == .local {
                    Text("Uses Apple Intelligence on this Mac. Requires macOS 26 or later with Apple Intelligence enabled.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if vm.settings.summaryBackend == .localModel {
                    if initialSetup {
                        Text(SummaryModelCatalog.spec(id: vm.settings.summaryModel)?.displayName ?? "Selected local model")
                            .font(.subheadline)
                    } else {
                        SummaryModelSelectionView(vm: vm)
                    }
                    Text("Requires at least 8 GB of memory. Allow extra time for longer meetings and when other apps are busy.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if let provider = CloudSummaryProvider(backend: vm.settings.summaryBackend) {
                    Text("Transcripts are sent to \(provider.name) to create summaries.")
                        .font(.caption).foregroundStyle(.secondary)
                    CloudSummarySettings(provider: provider, modelID: binding(\.summaryModel))
                        .id(provider.name)
                }
            }

            if !initialSetup && LocalModelSetupView.needsDownloads(vm.settings) {
                Section("On-device downloads") { LocalModelSetupView(vm: vm) }
            }

            if !initialSetup {
                Section("Voice recognition") {
                    Toggle("Recognize voices across meetings", isOn: binding(\.recognizeVoicesAcrossMeetings))
                        .disabled(!externalActionsEnabled)
                    Text("Available with Whisper and Apple Speech. Voice profiles stay on this Mac. Review suggestions beside the summary.")
                        .font(.caption).foregroundStyle(.secondary)
                    if vm.settings.recognizeVoicesAcrossMeetings {
                        Toggle("Keep short excerpts to help identify speakers", isOn: binding(\.keepSpeakerReviewExcerpts))
                            .disabled(!externalActionsEnabled)
                        Text("Excerpts expire after seven days, even when the full transcript is deleted sooner.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !vm.voiceProfiles.availableProfiles.isEmpty {
                        DisclosureGroup("Saved voice profiles") { VoiceProfileSettings(vm: vm) }
                    }
                    if let error = vm.voiceProfileError { Text(error).font(.caption).foregroundStyle(.orange) }
                }
            }

            Section("General") {
                if !initialSetup { Toggle("Show brief status messages", isOn: binding(\.showToasts)) }
                Toggle("Notify when a summary is ready", isOn: binding(\.notifyOnSummary))
            }
        }
        .onAppear { if externalActionsEnabled { inputDevices = AudioDevices.inputs() } }
        .onChange(of: vm.settings.notifyOnSummary) { _, enabled in
            if enabled && externalActionsEnabled && !initialSetup { MeetingNotifications.requestAuthorization() }
        }
        .formStyle(.grouped)
        .frame(minWidth: 440, minHeight: initialSetup ? nil : 520)
    }
}

// MARK: - Storage directory row
//
// Lets the user pick a custom directory for Transcriber data (meetings.json
// + recordings/). New installations default to Documents/Transcriber. Uses NSOpenPanel
// (AppKit) for the directory chooser — the only place in the app that needs
// AppKit for a file dialog.
private struct StorageDirectoryRow: View {
    @ObservedObject var vm: TranscriberViewModel
    @Environment(\.externalActionsEnabled) private var externalActionsEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
        HStack {
            Text("Meeting folder")
                .font(.subheadline)
            Spacer()
            Text(displayPath)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Button("Choose…") { chooseDirectory() }
            if vm.settings.storageDirectory != StorageDirectory.defaultDirectory {
                Button("Use default folder") {
                    vm.updateSettings { $0.storageDirectory = StorageDirectory.defaultDirectory }
                }
            }
        }
        Text("After restarting, Transcriber opens the selected folder. Existing meetings are not moved.")
            .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(!externalActionsEnabled || vm.isRecording || vm.isStarting || vm.isStopping)
    }

    private var displayPath: String {
        StorageDirectory.base(settings: vm.settings).path
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose a folder for your summaries, recordings, and transcripts."
        panel.directoryURL = StorageDirectory.base(settings: vm.settings)
        if panel.runModal() == .OK, let url = panel.url {
            vm.updateSettings { $0.storageDirectory = url }
        }
    }
}

private struct CloudSummarySettings: View {
    @Environment(\.externalActionsEnabled) private var enabled
    let provider: CloudSummaryProvider
    @Binding var modelID: String

    @State private var refreshID = 0
    @State private var models: [CloudSummaryModel]?
    @State private var hasKey = false
    @State private var isRefreshing = false
    @State private var errorMessage: String?

    private var keyID: String { provider == .openAI ? "openai_api_key" : "anthropic_api_key" }

    var body: some View {
        APIKeyRow(title: "\(provider.name) API key", keyID: keyID) {
            models = nil
            errorMessage = nil
            refreshID += 1
        }

        Picker("Model", selection: $modelID) {
            let choices = models ?? []
            if !choices.contains(where: { $0.id == modelID }) {
                Text(modelID.isEmpty ? "Choose a model" : modelID).tag(modelID)
            }
            ForEach(choices) { model in
                Text(optionTitle(model)).tag(model.id)
            }
        }

        HStack(spacing: 10) {
            Button {
                refreshID += 1
            } label: {
                Label("Refresh models", systemImage: "arrow.clockwise")
            }
            .disabled(!enabled || !hasKey || isRefreshing)
            if isRefreshing {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading models")
            }
        }

        if let message {
            Text(message)
                .font(.caption)
                .foregroundStyle(errorMessage == nil ? Color.secondary : Color.orange)
                .fixedSize(horizontal: false, vertical: true)
        }

        DisclosureGroup("Enter model ID manually") {
            TextField("Model ID", text: $modelID)
        }
        .task(id: refreshID) { await refreshModels() }
    }

    private func optionTitle(_ model: CloudSummaryModel) -> String {
        let title = model.displayName == model.id ? model.id : "\(model.displayName) (\(model.id))"
        return model.retiring ? "\(title) · Retiring" : title
    }

    private var message: String? {
        if let errorMessage { return errorMessage }
        if enabled && !hasKey { return "Save an API key to load models." }
        if isRefreshing { return nil }
        if let model = models?.first(where: { $0.id == modelID }), model.retiring {
            if let date = model.retirementDate {
                return "This model is scheduled to retire on \(date.prefix(10))."
            }
            return "This model is being retired. Choose another model when ready."
        }
        if models?.isEmpty == true { return "No summary models were listed for this key." }
        if let models, !modelID.isEmpty, !models.contains(where: { $0.id == modelID }) {
            return "The saved model ID is outside the available list."
        }
        return nil
    }

    @MainActor
    private func refreshModels() async {
        guard enabled, !Task.isCancelled else { return }
        let requestID = refreshID
        let apiKey = Keychain.get(keyID)
        hasKey = apiKey?.isEmpty == false
        errorMessage = nil
        isRefreshing = hasKey
        guard let apiKey, hasKey else {
            models = nil
            return
        }

        let catalog = CloudSummaryModelCatalog(http: URLSessionHTTPClient(requestTimeout: 15))
        do {
            let available = try await catalog.list(provider: provider, apiKey: apiKey)
            guard !Task.isCancelled, refreshID == requestID else { return }
            models = available
        } catch {
            guard !Task.isCancelled, refreshID == requestID else { return }
            switch error as? HTTPError {
            case .badStatus(401): errorMessage = "Check your \(provider.name) API key and refresh."
            case .badStatus(403): errorMessage = "This API key cannot list models. You can enter a model ID manually."
            default: errorMessage = "Couldn’t refresh \(provider.name) models. Try again."
            }
        }
        isRefreshing = false
    }
}

// MARK: - API key row
//
// A SecureField + Save/Clear that routes through the Keychain. The key is
// never written to settings.json and never echoed back into the field (so the
// UI shows a "stored" indicator instead of the secret).
private struct APIKeyRow: View {
    @Environment(\.externalActionsEnabled) private var enabled
    let title: String
    let keyID: String
    var onKeyChanged: () -> Void = {}

    @State private var value: String = ""
    @State private var hasStored: Bool = false
    @State private var justSaved: Bool = false
    @State private var failed: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.subheadline)
                Spacer()
                if hasStored {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
            HStack {
                SecureField(hasStored ? "Enter new \(title)" : "Enter \(title)", text: $value)
                    .textFieldStyle(.roundedBorder)
                Button("Save") { save() }
                    .disabled(value.isEmpty)
                if hasStored {
                    Button("Remove key", role: .destructive) { clear() }
                }
            }
            if justSaved {
                Text("Saved securely in Keychain.")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            if failed {
                Text("Couldn't update the Keychain.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .disabled(!enabled)
        .onAppear { if enabled { hasStored = (Keychain.get(keyID)?.isEmpty == false) } }
    }

    private func save() {
        guard enabled, !value.isEmpty else { return }
        do {
            try Keychain.set(value, for: keyID)
            hasStored = true
            value = ""
            justSaved = true
            failed = false
            onKeyChanged()
        } catch {
            failed = true
            justSaved = false
        }
    }

    private func clear() {
        guard enabled else { return }
        do {
            try Keychain.delete(keyID)
            hasStored = false
            value = ""
            justSaved = false
            failed = false
            onKeyChanged()
        } catch { failed = true }
    }
}
