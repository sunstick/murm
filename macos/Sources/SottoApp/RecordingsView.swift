import SwiftUI

@MainActor
private final class RecordingForm: ObservableObject {
    @Published var snapshot: SottoStore.StorageSnapshot?
    @Published var draft = RecordingPolicy()
    @Published var date = Date()
    @Published var pendingIDs = Set<Int64>()
    @Published var confirmDelete = false
    @Published var confirmLimit = false
    @Published var busy = false
    @Published var error: String?
}

struct RecordingsView: View {
    let store: SottoStore
    @StateObject private var form = RecordingForm()

    private func bytes(_ value: Int64) -> String {
        value == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: value, countStyle: .decimal)
    }

    private func refresh() async {
        let updated = await store.storageSnapshot()
        if form.snapshot == nil || form.draft == form.snapshot?.policy { form.draft = updated.policy }
        form.snapshot = updated
    }

    private func confirmDeletion(_ ids: Set<Int64>) {
        form.pendingIDs = ids
        form.confirmDelete = true
    }

    private func apply(delete ids: Set<Int64> = []) {
        form.busy = true
        form.error = nil
        Task {
            defer { form.busy = false }
            do {
                if ids.isEmpty {
                    try await store.updateRecordingPolicy(form.draft)
                } else {
                    try await store.deleteRecordings(ids: ids)
                }
            } catch {
                form.error = error.localizedDescription
            }
            await refresh()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let state = form.snapshot {
                Form {
                    Section {
                        Toggle("Save dictation audio on this Mac", isOn: $form.draft.enabled)
                            .toggleStyle(.switch)
                        LabeledContent("Recent recordings", value: "\(state.files.count) · \(bytes(state.bytes))")
                        ProgressView(value: min(Double(state.bytes) / Double(max(1, state.policy.maxBytes)), 1))
                        LabeledContent("Last recording", value: state.lastStatus)
                        LabeledContent("Archived audio", value: bytes(state.archivedBytes))
                        if let free = state.available {
                            LabeledContent("Disk space available", value: bytes(free))
                        }
                    } footer: {
                        Text("Turning off recording keeps existing files until they expire. Text history and archived copies are separate.")
                    }
                    Section("Retention") {
                        Stepper("Keep for \(form.draft.days) days", value: $form.draft.days, in: 1...max(3650, form.draft.days))
                        Picker("Audio limit", selection: $form.draft.maxMB) {
                            ForEach(Array(Set([250, 500, 1000, 1500, 2000, 3000, 5000, 10000, form.draft.maxMB])).sorted(), id: \.self) {
                                Text(bytes(Int64(min($0, Int.max / 1_000_000)) * 1_000_000)).tag($0)
                            }
                        }
                        LabeledContent("Keep free on disk", value: bytes(form.draft.reserveBytes))
                        if let cap = form.draft.maxFiles {
                            LabeledContent("Legacy limit · \(cap) files") {
                                Button("Remove file limit") { form.draft.maxFiles = nil }
                            }
                        }
                    }
                    cleanup(state.files)
                }
                .formStyle(.grouped)
                Divider()
                HStack {
                    Button("Refresh") { Task { await refresh() } }
                    Spacer()
                    if let error = form.error { Text(error).font(.caption).foregroundStyle(.red) }
                    Button("Revert") { form.draft = state.policy }.disabled(form.draft == state.policy)
                    Button("Save Changes") {
                        if form.draft.days < state.policy.days || form.draft.maxMB < state.policy.maxMB {
                            form.confirmLimit = true
                        } else { apply() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.draft == state.policy)
                }
                .padding(14)
            } else { ProgressView() }
        }
        .frame(width: 490, height: 620)
        .disabled(form.busy)
        .task { await refresh() }
        .alert("Apply shorter retention limits?", isPresented: $form.confirmLimit) {
            Button("Apply", role: .destructive) { apply() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Older recordings outside the new limits will be permanently deleted. Text history and archives are kept.")
        }
        .alert("Delete \(form.pendingIDs.count) recording(s)?", isPresented: $form.confirmDelete) {
            Button("Delete", role: .destructive) {
                let ids = form.pendingIDs
                if !ids.isEmpty { apply(delete: ids) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes the selected local WAV files. Text history and archived copies are kept.")
        }
    }

    private func cleanup(_ files: [SottoStore.Recording]) -> some View {
        let calendar = Calendar.current
        let matches = files.filter { calendar.isDate($0.date, inSameDayAs: form.date) }
        return Section("Manage recent recordings") {
            DatePicker("Date", selection: $form.date, in: ...Date(), displayedComponents: .date)
            if !matches.isEmpty {
                DisclosureGroup("Recordings on this date (\(matches.count))") {
                    ForEach(matches) { file in
                        HStack {
                            Text(file.date.formatted(date: .omitted, time: .standard))
                            Text(bytes(file.bytes)).foregroundStyle(.secondary)
                            Spacer()
                            Button("Delete…", role: .destructive) { confirmDeletion([file.id]) }
                        }
                    }
                }
            }
            HStack {
                Button("Delete Day…", role: .destructive) { confirmDeletion(Set(matches.map(\.id))) }
                    .disabled(matches.isEmpty)
                Spacer()
                Button("Delete All…", role: .destructive) { confirmDeletion(Set(files.map(\.id))) }
                    .disabled(files.isEmpty)
            }
        }
    }
}
