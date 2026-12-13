import SwiftUI

#if canImport(TranscriberCore)
import TranscriberCore
#endif

struct SpeakerReviewView: View {
    @ObservedObject var vm: TranscriberViewModel
    let meeting: Meeting
    let references: SummarySpeakerReferences

    @State private var choosing: MeetingSpeakerReference?
    @State private var selectedProfile: UUID?
    @State private var search = ""
    @State private var renaming: VoiceProfile?
    @State private var name = ""

    private var reviews: [SpeakerReview] { vm.voiceProfiles.pendingReviews(for: meeting) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !reviews.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(reviews) { review in reviewRow(review) }
                    }
                    .padding(.top, 8)
                } label: {
                    Label("Identify speakers · \(reviews.count) to review", systemImage: "person.crop.circle.badge.questionmark")
                }
            }
            let speakers = references.labels.keys.sorted()
            let linked = speakers.filter { vm.voiceProfiles.linkedProfile(for: reference($0)) != nil }
            let editable = linked + speakers.filter {
                vm.voiceProfiles.canUndoLink(reference($0)) && !linked.contains($0)
            }
            if !editable.isEmpty {
                Text("Speakers").font(.headline)
                ForEach(editable, id: \.self) { id in
                    let key = reference(id)
                    let profile = vm.voiceProfiles.linkedProfile(for: key)
                    Menu(profile?.displayName ?? references.labels[id] ?? "Speaker") {
                        if let profile {
                            Button("Rename profile…") {
                                name = profile.displayName
                                renaming = profile
                            }
                        }
                        Button("Change speaker for this meeting…") { choose(key) }
                        if profile != nil {
                            Button("Unlink from this meeting") { vm.changeSpeaker(key, profileID: nil) }
                        }
                        if vm.voiceProfiles.canUndoLink(key) {
                            Button("Undo last speaker change") { vm.undoSpeakerLink(key) }
                        }
                    }
                    .fixedSize()
                }
            }
            if let error = vm.voiceProfileError {
                Text(error).font(.callout).foregroundStyle(.orange)
            }
        }
        .sheet(item: $choosing) { key in chooser(key) }
        .sheet(item: $renaming) { profile in renameForm(profile) }
        .onAppear { vm.expireVoiceReviews() }
    }

    private func reference(_ id: Int) -> MeetingSpeakerReference {
        MeetingSpeakerReference(meetingID: meeting.id, summaryRevision: references.revision, speakerID: id)
    }

    private func reviewRow(_ review: SpeakerReview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(references.labels[review.id.speakerID] ?? "Speaker").font(.subheadline.bold())
            let suggested = review.suggestedProfileID.flatMap { vm.voiceProfiles.profile($0) }
            if let suggested {
                Text("Possible match to \(suggested.displayName)").foregroundStyle(.secondary)
            } else {
                let related = vm.voiceProfiles.relatedMeetingCount(for: review)
                if related == 1 {
                    Text("Possible same voice in one other meeting").foregroundStyle(.secondary)
                } else if related > 1 {
                    Text("Possible same voice in \(related) other meetings").foregroundStyle(.secondary)
                }
            }
            ForEach(Array(review.excerpts.enumerated()), id: \.offset) { _, excerpt in
                Text("“\(excerpt)”").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if let suggested {
                    Button("Confirm match") { vm.changeSpeaker(review.id, profileID: suggested.id) }
                }
                Button("Choose a profile…") { choose(review.id) }
                Button("Dismiss") { vm.dismissSpeakerReview(review.id) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func choose(_ reference: MeetingSpeakerReference) {
        selectedProfile = vm.voiceProfiles.linkedProfile(for: reference)?.id
        search = ""
        choosing = reference
    }

    private func chooser(_ reference: MeetingSpeakerReference) -> some View {
        let profiles = vm.voiceProfiles.availableProfiles.filter {
            search.isEmpty || $0.displayName.localizedCaseInsensitiveContains(search)
        }
        let canCreate = reviews.first { $0.id == reference }?.canCreateProfile == true
        return VStack(alignment: .leading, spacing: 12) {
            Text("Choose a voice profile").font(.headline)
            Text("This changes the speaker in this meeting.").foregroundStyle(.secondary)
            TextField("Find a profile", text: $search)
            if profiles.isEmpty {
                Text(search.isEmpty ? "No saved profiles yet." : "No profiles match your search.")
                    .foregroundStyle(.secondary)
            } else {
                List(selection: $selectedProfile) {
                    ForEach(profiles) { profile in Text(profile.displayName).tag(profile.id) }
                }
                .frame(minHeight: 120, idealHeight: 180)
            }
            HStack {
                Button("Cancel", role: .cancel) { choosing = nil }
                Spacer()
                if canCreate {
                    Button("Create unnamed profile") {
                        vm.createVoiceProfile(for: reference)
                        if vm.voiceProfileError == nil { choosing = nil }
                    }
                }
                Button("Link profile") {
                    guard let selectedProfile else { return }
                    vm.changeSpeaker(reference, profileID: selectedProfile)
                    if vm.voiceProfileError == nil { choosing = nil }
                }
                .disabled(selectedProfile == nil)
                .keyboardShortcut(.defaultAction)
            }
            if let error = vm.voiceProfileError { Text(error).foregroundStyle(.orange) }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func renameForm(_ profile: VoiceProfile) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename voice profile").font(.headline)
            let count = vm.voiceProfiles.linkedMeetingCount(for: profile.id)
            Text("This updates the name in \(count) saved \(count == 1 ? "meeting" : "meetings").")
                .foregroundStyle(.secondary)
            TextField("Profile name", text: $name)
            Text("Leave the name blank to use the profile number.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Cancel", role: .cancel) { renaming = nil }
                Spacer()
                Button("Save name") {
                    vm.renameVoiceProfile(profile.id, to: name)
                    if vm.voiceProfileError == nil { renaming = nil }
                }
                .keyboardShortcut(.defaultAction)
            }
            if let error = vm.voiceProfileError { Text(error).foregroundStyle(.orange) }
        }
        .padding(20)
        .frame(width: 400)
    }
}

/// Profile maintenance lives in Settings so it remains available after a
/// meeting is deleted.
struct VoiceProfileSettings: View {
    @ObservedObject var vm: TranscriberViewModel
    @State private var deleting: VoiceProfile?
    @State private var merging: VoiceProfile?
    @State private var mergeTarget: UUID?

    var body: some View {
        ForEach(vm.voiceProfiles.availableProfiles) { profile in
            HStack {
                Text(profile.displayName)
                Spacer()
                Menu {
                    if vm.voiceProfiles.availableProfiles.count > 1 {
                        Button("Same person as another profile…") { merging = profile; mergeTarget = nil }
                    }
                    ForEach(vm.voiceProfiles.mergedProfiles(into: profile.id)) { previous in
                        Button("Undo merge of \(previous.displayName)") { vm.undoVoiceProfileMerge(previous.id) }
                    }
                    Button("Delete profile…", role: .destructive) { deleting = profile }
                } label: {
                    Image(systemName: "ellipsis.circle").accessibilityLabel("Manage \(profile.displayName)")
                }
                .fixedSize()
            }
        }
        .confirmationDialog("Delete this voice profile?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { profile in
            Button("Delete profile", role: .destructive) { vm.deleteVoiceProfile(profile.id) }
        } message: { profile in
            Text("Saved meetings will use their local speaker labels in place of \(profile.displayName).")
        }
        .sheet(item: $merging) { source in
            VStack(alignment: .leading, spacing: 14) {
                Text("Combine voice profiles").font(.headline)
                Text("Keep the selected name in meetings linked to \(source.displayName).")
                Picker("Keep profile", selection: $mergeTarget) {
                    Text("Choose a profile").tag(UUID?.none)
                    ForEach(vm.voiceProfiles.availableProfiles.filter { $0.id != source.id }) {
                        Text($0.displayName).tag(Optional($0.id))
                    }
                }
                HStack {
                    Button("Cancel", role: .cancel) { merging = nil }
                    Spacer()
                    Button("Combine") {
                        if let mergeTarget {
                            vm.mergeVoiceProfiles(source.id, into: mergeTarget)
                            if vm.voiceProfileError == nil { merging = nil }
                        }
                    }
                    .disabled(mergeTarget == nil)
                    .keyboardShortcut(.defaultAction)
                }
                if let error = vm.voiceProfileError { Text(error).foregroundStyle(.orange) }
            }
            .padding(20)
            .frame(width: 430)
        }
    }
}
