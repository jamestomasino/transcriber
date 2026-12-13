import SwiftUI
import AppKit

#if canImport(TranscriberCore)
import TranscriberCore
#endif

/// The main window. Phase 3 adds the live audio meter and the permission /
/// capture-status card so the user can see input while recording and is told
/// exactly what to fix when a source fails. Phase 6 adds a detail pane (full
/// structured summary + retained transcript + retry / copy / delete) so the
/// user can actually read the artifact the app produces.
struct ContentView: View {
    @ObservedObject var vm: TranscriberViewModel
    @EnvironmentObject private var audioTest: AudioTest
    @Binding var showSetup: Bool

    /// Local UI state (the meeting name to start with). This `@State` use is
    /// exactly the macro that the build's SDK-fallback exists for, so it is
    /// deliberately present to keep that path exercised.
    @State private var newTitle: String = ""
    /// The meeting currently selected in the list, shown in the detail pane.
    @State private var selection: Meeting.ID?
    @State private var query = ""

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                sidebarHeader
                Divider()
                list
            }
            .frame(minWidth: 220, idealWidth: 280, maxWidth: 340, maxHeight: .infinity)

            VStack(spacing: 0) {
                recordingControls
                    .frame(height: headerHeight)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 12)
                Divider()
                LocalModelDownloadBanner()
                if vm.isRecording { meter; Divider() }
                if vm.hasCaptureProblem || vm.processingError != nil { statusCard; Divider() }
                Group {
                    if let id = selection, let meeting = vm.meetings.first(where: { $0.id == id }) {
                        MeetingDetailView(vm: vm, meeting: meeting)
                    } else {
                        detailPlaceholder
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 800, minHeight: 440)
        .overlay(alignment: .bottom) {
            if let message = vm.toastMessage {
                Text(message).font(.callout).padding(12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    .padding()
                    .accessibilityLabel(message)
            }
        }
        .sheet(isPresented: $showSetup) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Setup and permissions").font(.headline)
                        RecordingPermissionsView(vm: vm)
                        if LocalModelSetupView.needsDownloads(vm.settings) {
                            Divider()
                            LocalModelSetupView(vm: vm)
                        }
                        SettingsLink { Label("Open Settings", systemImage: "gearshape") }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(idealHeight: 420)
                Divider()
                Button("Done") { showSetup = false }
                    .keyboardShortcut(.defaultAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding()
            }
            .frame(width: 560)
        }
        .onAppear { selection = selection ?? vm.meetings.first?.id; vm.startLevelMeter() }
        .onChange(of: vm.meetings.map(\.id)) { _, ids in
            if selection.map({ !ids.contains($0) }) ?? true { selection = ids.first }
        }
        .onDisappear { vm.stopLevelMeter() }
    }

    @ViewBuilder
    private var detailPlaceholder: some View {
        if vm.meetings.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "waveform").font(.largeTitle)
                Text("No meetings yet").font(.headline)
                Text("Start a recording to create your first meeting.")
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Select a meeting to read its summary")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private let headerHeight: CGFloat = 44

    private var sidebarHeader: some View {
        HStack(spacing: 8) {
            AppIconView()
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search meetings", text: $query)
                    .textFieldStyle(.roundedBorder)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: headerHeight)
    }

    private var recordingControls: some View {
        HStack(spacing: 8) {
            SettingsLink {
                Image(systemName: "gearshape")
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.borderless)
            .help("Open Settings")
            .accessibilityLabel("Settings")

            if vm.isRecording || vm.isStopping {
                HStack(spacing: 8) {
                    Image(systemName: "circle.fill")
                        .foregroundStyle(.red)
                        .symbolEffect(.variableColor, options: .repeating)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(vm.isStopping ? "Finishing recording…" : vm.isStarting ? "Starting…" : elapsed(at: context.date))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Button {
                    vm.stop()
                } label: {
                    Label("Stop recording", systemImage: "stop.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isStarting || vm.isStopping)
            } else {
                TextField("Meeting name (optional)", text: $newTitle)
                    .frame(minWidth: 145, idealWidth: 180, maxWidth: 200)
                    .textFieldStyle(.roundedBorder)
                Button {
                    vm.start(title: newTitle.isEmpty ? nil : newTitle)
                    newTitle = ""
                } label: {
                    Label("Start recording", systemImage: "mic.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.settings.requestedSources.isEmpty || vm.isStarting || vm.isStopping || audioTest.isRunning)
            }
        }
    }

    // MARK: - Live meter

    /// Two live level bars (mic + system), shown only while recording. Levels
    /// are pushed by the view model's meter task every ~100 ms.
    private var meter: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                LevelBar(title: "Microphone",
                         level: vm.level(.mic),
                         icon: "mic.fill",
                         active: vm.settings.captureMic && vm.captureStatus[.mic] == nil)
                LevelBar(title: "Other apps",
                         level: vm.level(.system),
                         icon: "speaker.wave.2.fill",
                         active: vm.settings.captureSystem && vm.captureStatus[.system] == nil)
            }
        }
        .padding(12)
    }

    // MARK: - Capture status

    /// A warning card, one line per failed source, naming the setting to flip.
    /// Shown whenever at least one requested source failed to start.
    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(vm.hasCaptureProblem ? "Some audio isn't being captured" : "Meeting needs attention", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            if let error = vm.processingError {
                DisclosureGroup("Details") { Text(error).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            if vm.hasCaptureProblem {
                Button("Check audio access") { showSetup = true }
            } else {
                HStack {
                    if let meeting = vm.meetings.first(where: { $0.status == .failed }) {
                        Button("View meeting") { selection = meeting.id }
                    }
                    SettingsLink { Text("Open Settings") }
                }
            }
            ForEach(vm.captureStatusMessages, id: \.self) { msg in
                Text(msg)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.12))
    }

    private var list: some View {
        VStack(spacing: 0) {
            if vm.meetings.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "mic.slash")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("No meetings yet").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.search(query).isEmpty {
                VStack(spacing: 8) {
                    Text("No matching meetings").font(.headline)
                    Text("Try a different name or a word from your notes.").font(.callout).foregroundStyle(.secondary)
                    Button("Clear search") { query = "" }
                }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    ForEach(vm.search(query)) { m in
                        HStack {
                            Image(systemName: m.status == .failed && m.processingRequest != nil ? "pause.circle" : statusIcon(m.status))
                                .foregroundStyle(m.status == .failed && m.processingRequest != nil ? Color.orange : statusColor(m.status))
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(m.title).font(.headline).lineLimit(2)
                                Text(m.startedAt, style: .date)
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(MeetingPresentation.status(m, work: vm.workByMeeting[m.id]))
                                    .lineLimit(2)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .tag(m.id)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func elapsed(at now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(vm.activeMeeting?.startedAt ?? now)))
        return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }

    private func statusIcon(_ s: MeetingStatus) -> String {
        switch s {
        case .recording:  return "record.circle.fill"
        case .processing: return "hourglass"
        case .summarized: return "checkmark.circle.fill"
        case .failed:     return "xmark.circle.fill"
        }
    }

    private func statusColor(_ s: MeetingStatus) -> Color {
        switch s {
        case .recording:  return .orange
        case .processing: return .blue
        case .summarized: return .green
        case .failed:     return .red
        }
    }


}

// MARK: - Level bar

/// A single labelled level meter. `level` is 0...1; the filled portion scales
/// with it. When `active` is false (that source failed to start) the bar shows
/// a muted "off" state instead of a live level.
struct LevelBar: View {
    let title: String
    let level: Float
    let icon: String
    let active: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.25))
                    Capsule()
                        .fill(active ? Color.accentColor : Color.secondary.opacity(0.4))
                        .frame(width: max(0, min(1, Double(level))) * geo.size.width)
                }
            }
            .frame(height: 8)
        }
    }
}

// MARK: - App icon

/// The app's own icon, loaded from the bundle so it always matches the
/// Dock / Finder icon the user sees. Falls back to an SF Symbol if the
/// icon can't be resolved (e.g. running from a bare binary in tests).
struct AppIconView: View {
    var body: some View {
        if let image = NSApp.applicationIconImage {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
        } else {
            Image(systemName: "waveform.circle.fill")
                .resizable()
                .foregroundStyle(Color.accentColor)
        }
    }
}
