import SwiftUI
import AppKit
import AVFoundation
import Speech
import CoreGraphics
import ScreenCaptureKit

#if canImport(TranscriberCore)
import TranscriberCore
#endif

enum StartupSetupStep: Int {
    static let key = "startupSetupStep"
    case configuration = 1, permissions, downloads, complete
}

struct StartupSetupView: View {
    @ObservedObject var vm: TranscriberViewModel
    @Binding var step: StartupSetupStep
    @EnvironmentObject private var audioTest: AudioTest
    var saveSettings: (AppSettings) -> Bool = { _ in true }
    @State private var customizing = false
    @State private var settingsSaveFailed = false
    @State private var downloading = false
    @State private var requestingAccess = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Set up Transcriber").font(.title.bold())
                Text(stepTitle).font(.headline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)

            Divider()

            if step == .configuration {
                if customizing {
                    SettingsView(vm: vm, initialSetup: true)
                        .frame(maxHeight: .infinity)
                } else {
                    recommendedSettings
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if step == .permissions {
                            Text("Allow the sources you plan to record. macOS manages these grants for Transcriber.")
                                .foregroundStyle(.secondary)
                            RecordingPermissionsView(vm: vm, onRequestActivityChanged: { requestingAccess = $0 })
                            Text("You can revisit these permissions from the main window.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else if LocalModelSetupView.needsDownloads(vm.settings) {
                            LocalModelSetupView(
                                vm: vm,
                                onDownloadActivityChanged: { downloading = $0 },
                                finishSetup: { step = .complete }
                            )
                        } else {
                            Text("Your selected services don’t need any Transcriber model downloads.")
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Divider()

            HStack {
                if step != .configuration {
                    Button("Back") { step = step == .downloads ? .permissions : .configuration }
                        .disabled(downloading || requestingAccess || audioTest.isRunning)
                } else if customizing {
                    Button("Back") { customizing = false }
                }
                Spacer()
                if step == .downloads {
                    if !LocalModelSetupView.needsDownloads(vm.settings) {
                        Button("Finish setup") { step = .complete }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                    }
                } else {
                    if settingsSaveFailed {
                        Text("Couldn’t save your settings. Try again.")
                            .font(.callout)
                            .foregroundStyle(.red)
                    }
                    if step == .configuration && !customizing {
                        Button("Customize settings") { customizing = true }
                        Button("Use recommended settings", action: useRecommendedSettings)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                    } else {
                        Button("Continue", action: advance)
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                            .disabled(vm.settings.requestedSources.isEmpty || requestingAccess || audioTest.isRunning)
                    }
                }
            }
            .padding(16)
        }
        .frame(minWidth: 680, idealWidth: 800, minHeight: 530, idealHeight: 660)
    }

    private var recommendedSettings: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Recommended settings").font(.title2.bold())
            Label("Record your microphone and audio from other apps.", systemImage: "mic")
            Label("Transcribe in English and summarize on this Mac with Whisper and Qwen.", systemImage: "desktopcomputer")
            Label("Keep the summary. Delete the recording and transcript after a successful summary.", systemImage: "doc.text")
            Text("You’ll choose recording permissions and when to download the models next.")
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func useRecommendedSettings() {
        let defaults = AppSettings()
        vm.updateSettings {
            $0.captureMic = defaults.captureMic
            $0.captureSystem = defaults.captureSystem
            $0.inputDeviceID = defaults.inputDeviceID
            $0.inputDeviceName = defaults.inputDeviceName
            $0.transcriptionBackend = defaults.transcriptionBackend
            $0.whisperModel = defaults.whisperModel
            $0.language = defaults.language
            $0.summaryBackend = defaults.summaryBackend
            $0.summaryModel = defaults.summaryModel
            $0.lastLocalSummaryModel = defaults.lastLocalSummaryModel
            $0.keepAudioAfterSummary = defaults.keepAudioAfterSummary
            $0.keepTranscriptAfterSummary = defaults.keepTranscriptAfterSummary
            $0.notifyOnSummary = defaults.notifyOnSummary
        }
        advance()
    }

    private func advance() {
        if step == .configuration {
            settingsSaveFailed = !saveSettings(vm.settings)
            if !settingsSaveFailed { step = .permissions }
        } else {
            step = .downloads
        }
    }

    private var stepTitle: String {
        switch step {
        case .configuration: return "1 of 3 · Recording and processing"
        case .permissions: return "2 of 3 · Recording permissions"
        case .downloads: return "3 of 3 · Model downloads"
        case .complete: return ""
        }
    }
}

/// Passive authorization checks on activation. Probes that can prompt for
/// system access run only after an explicit action.
struct RecordingPermissionsView: View {
    private enum PermissionStatus: String {
        case notRequested = "Not yet allowed"
        case denied = "Permission needed"
        case allowed = "Ready"
        case previouslyVerified = "Previously verified"
        case unverified = "Access not verified"
    }

    @ObservedObject var vm: TranscriberViewModel
    var onRequestActivityChanged: (Bool) -> Void = { _ in }
    @EnvironmentObject private var audioTest: AudioTest
    @Environment(\.externalActionsEnabled) private var enabled
    @State private var micStatus = PermissionStatus.notRequested
    @State private var screenStatus = PermissionStatus.notRequested
    @State private var speechStatus = PermissionStatus.notRequested
    @State private var pendingPermission: String?
    @State private var systemCheck: Task<Void, Never>?
    @SwiftUI.AppStorage("systemAudioAccessRequested") private var hasRequestedAudioAccess = false
    @SwiftUI.AppStorage("systemAudioAccessVerified") private var hasVerifiedAudioAccess = false
    @SwiftUI.AppStorage("screenAccessRequested") private var hasRequestedScreenAccess = false
    @State private var verifiedThisSession = false
    @State private var systemAccessDetail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if vm.settings.requestedSources.isEmpty {
                Text("Choose at least one audio source in Settings before recording.").foregroundStyle(.orange)
            }
            if vm.settings.captureMic {
                permission("Microphone", detail: "Records your voice.", status: micStatus, pane: "Microphone", request: requestMicrophone)
            }
            if vm.settings.captureSystem {
                systemPermission
            }
            if vm.settings.transcriptionBackend == .local {
                permission("Speech Recognition", detail: "Used by Apple Speech to transcribe on this Mac.", status: speechStatus, pane: "SpeechRecognition", request: requestSpeech)
            }
            if !vm.settings.requestedSources.isEmpty {
                Divider()
                AudioTestView(vm: vm, canStart: canRequest)
            }
        }
        .onChange(of: audioTest.reading?.heard.contains(.system)) { _, heard in
            if #available(macOS 14.2, *), heard == true {
                hasRequestedAudioAccess = true
                hasVerifiedAudioAccess = true
                verifiedThisSession = true
                systemAccessDetail = nil
            }
        }
        .onAppear(perform: refresh)
        .onChange(of: pendingPermission) { _, name in onRequestActivityChanged(name != nil) }
        .onDisappear {
            systemCheck?.cancel()
            onRequestActivityChanged(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private var systemPermission: some View {
        let status = systemStatus
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                permissionLabel(systemPermissionName, detail: "Records audio from other apps. No video is saved.", status: status)
                Spacer()
                Button(pendingPermission == systemPermissionName ? "Checking…" : status == .notRequested ? "Allow…" : "Check access", action: requestSystemAccess)
                    .accessibilityLabel(status == .notRequested ? "Allow \(systemPermissionName)" : "Check \(systemPermissionName) access")
                    .disabled(!canRequest)
                if status == .denied || status == .unverified || status == .previouslyVerified {
                    settingsButton(pane: "ScreenCapture")
                }
            }
            if let systemAccessDetail {
                Text(systemAccessDetail).font(.caption).foregroundStyle(.secondary)
            } else if status == .denied || status == .unverified {
                Text("If needed, grant access in System Settings → Privacy & Security, then reopen Transcriber when macOS asks.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if #available(macOS 14.2, *), status == .notRequested {
                Text("Play sound in another app while checking access. The check saves no audio.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var canRequest: Bool {
        enabled && pendingPermission == nil && !audioTest.isRunning && !vm.isRecording && !vm.isStarting && !vm.isStopping
    }

    private var systemPermissionName: String {
        if #available(macOS 14.2, *) { return "System Audio Recording" }
        return "Screen Recording"
    }

    private var systemStatus: PermissionStatus {
        guard #available(macOS 14.2, *) else { return screenStatus }
        if verifiedThisSession { return .allowed }
        if hasVerifiedAudioAccess { return .previouslyVerified }
        return hasRequestedAudioAccess ? .unverified : .notRequested
    }

    private func permissionLabel(_ name: String, detail: String, status: PermissionStatus) -> some View {
        HStack(alignment: .top) {
            Image(systemName: status == .allowed ? "checkmark.circle.fill" : "lock.circle")
                .foregroundStyle(status == .allowed ? Color.green : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.bold())
                Text(detail).font(.caption).foregroundStyle(.secondary)
                Text(status.rawValue).font(.caption)
                    .foregroundStyle(status == .allowed ? Color.green : Color.secondary)
            }
        }
    }

    private func permission(_ name: String, detail: String, status: PermissionStatus, pane: String, request: @escaping () -> Void) -> some View {
        HStack(alignment: .top) {
            permissionLabel(name, detail: detail, status: status)
            Spacer()
            if status == .notRequested {
                Button(pendingPermission == name ? "Requesting…" : "Allow…", action: request)
                    .accessibilityLabel("Allow \(name)")
                    .disabled(!canRequest)
            } else if status == .denied {
                settingsButton(pane: pane)
            }
        }
    }

    private func settingsButton(pane: String) -> some View {
        Button("Open System Settings") {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
                NSWorkspace.shared.open(url)
            }
        }
        .disabled(!enabled)
    }

    private func requestMicrophone() {
        pendingPermission = "Microphone"
        AVAudioApplication.requestRecordPermission { _ in
            Task { @MainActor in
                pendingPermission = nil
                refresh()
            }
        }
    }

    private func requestSpeech() {
        pendingPermission = "Speech Recognition"
        SFSpeechRecognizer.requestAuthorization { _ in
            Task { @MainActor in
                pendingPermission = nil
                refresh()
            }
        }
    }

    private func requestSystemAccess() {
        guard canRequest else { return }
        pendingPermission = systemPermissionName
        systemCheck = Task { @MainActor in
            defer {
                systemCheck = nil
                pendingPermission = nil
            }
            if #available(macOS 14.2, *) {
                await checkAudioTap()
            } else {
                await checkScreenAccess()
            }
        }
    }

    @available(macOS 14.2, *)
    private func checkAudioTap() async {
        hasRequestedAudioAccess = true
        systemAccessDetail = "Play sound in another app while access is checked. This check saves no audio."
        do {
            verifiedThisSession = try await SystemAudioTap.checkAccess()
            hasVerifiedAudioAccess = verifiedThisSession
            systemAccessDetail = verifiedThisSession
                ? "System audio received successfully."
                : "No sound detected. Play audio in another app and check again. If it stays silent, check System Audio Recording in System Settings."
        } catch is CancellationError {
            systemAccessDetail = nil
        } catch {
            verifiedThisSession = false
            hasVerifiedAudioAccess = false
            systemAccessDetail = error.localizedDescription
        }
    }

    private func checkScreenAccess() async {
        if !hasRequestedScreenAccess {
            hasRequestedScreenAccess = true
            screenStatus = CGRequestScreenCaptureAccess() ? .allowed : .denied
        } else {
            // Enumeration can see grants that CoreGraphics preflight misses.
            do {
                _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                screenStatus = .allowed
                systemAccessDetail = nil
            } catch {
                let streamError = error as NSError
                if streamError.domain == SCStreamErrorDomain,
                   streamError.code == SCStreamError.Code.userDeclined.rawValue {
                    screenStatus = .denied
                } else {
                    screenStatus = CGPreflightScreenCaptureAccess() ? .allowed : .unverified
                    systemAccessDetail = error.localizedDescription
                }
            }
        }
    }

    private func refresh() {
        guard enabled else { return }
        switch AVAudioApplication.shared.recordPermission {
        case .granted: micStatus = .allowed
        case .undetermined: micStatus = .notRequested
        default: micStatus = .denied
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: speechStatus = .allowed
        case .notDetermined: speechStatus = .notRequested
        default: speechStatus = .denied
        }
        if #unavailable(macOS 14.2) {
            if CGPreflightScreenCaptureAccess() {
                screenStatus = .allowed
            } else if hasRequestedScreenAccess && screenStatus == .notRequested {
                screenStatus = .unverified
            }
        }
    }
}
