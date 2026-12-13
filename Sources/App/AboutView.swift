import SwiftUI

struct AboutView: View {
    private static let project = URL(string: "https://github.com/jamestomasino/transcriber")!

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                AppIconView()
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Transcriber").font(.title.bold())
                    if let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
                        if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
                            Text("Version \(version) (\(build))").foregroundStyle(.secondary)
                        } else {
                            Text("Version \(version)").foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Text("Record your microphone and audio from other apps. Transcriber turns the conversation into a speaker-labeled transcript and a summary with key points, decisions, and action items.")
                .fixedSize(horizontal: false, vertical: true)
            Text("Processing runs on your Mac by default. After a successful summary, Transcriber deletes the recording and transcript unless you choose to keep them.")
                .fixedSize(horizontal: false, vertical: true)

            Link(destination: Self.project) {
                Label("View project on GitHub", systemImage: "arrow.up.right.square")
            }
        }
        .frame(width: 410, alignment: .leading)
        .padding(28)
    }
}
