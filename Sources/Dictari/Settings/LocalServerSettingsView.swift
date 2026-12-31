// LocalServerSettingsView.swift
// Dictari — the user's own transcription server: address, model name, optional key, a test.

import SwiftUI

/// Under "Advanced", away from the list of models: those are measured and verified by Dictari,
/// this one is neither, and the card says so before the button that turns it on.
struct LocalServerCard: View {
    @Environment(AppCoordinator.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft = LocalServerDraft()
    @State private var check = Check.idle
    @State private var checkTask: Task<Void, Never>?

    private enum Check: Equatable {
        case idle, running
        case passed(Duration)
        case failed(String)
    }

    /// What the fields edit. An answer about the old values says nothing about the new ones.
    private var form: Binding<LocalServerDraft> {
        Binding(get: { draft }, set: { edited in
            guard edited != draft else { return }
            draft = edited
            checkTask?.cancel()
            check = .idle
        })
    }
    private var saved: LocalServerConfiguration? { app.settings.data.localServer }
    private var isActive: Bool { app.settings.data.usesLocalServer }
    private var isEdited: Bool { draft != LocalServerDraft(saved) }
    private var isIncomplete: Bool {
        [draft.address, draft.model].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
    private var hasSavedKey: Bool { draft.keepsKey(of: saved) }

    /// Why the server in use could not be loaded, or why switching to it failed.
    private var loadFailure: String? {
        if let failure = app.modelDownloadState.failure(for: ModelDescriptor.localServerID) { return failure.message }
        if isActive, case .failed(let reason) = app.modelState { return reason }
        return nil
    }

    var body: some View {
        SettingsCard(title: "Local server") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("Use a model of your own, through a program on this Mac that accepts OpenAI transcription requests. The text appears when you finish speaking.")
                        .font(Typo.secondary)
                        .foregroundStyle(Mono.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if isActive {
                        ModelBadge(text: LocalizedStringResource("ACTIVE", comment: "Model badge: the model in use"),
                                   filled: true)
                            .transition(.opacity)
                    }
                }

                field("Address") { TextField(text: form.address) { Text(verbatim: "127.0.0.1:8765") } }
                field("Model name") {
                    TextField(text: form.model) { Text("The name the server uses", comment: "Placeholder of the model name field") }
                }
                field("Key (optional)") {
                    HStack(spacing: 8) {
                        SecureField(text: form.newKey) {
                            hasSavedKey ? Text("Saved in the Keychain", comment: "Placeholder: a server key is already stored")
                                : Text("Only if the server asks for one", comment: "Placeholder of the server key field")
                        }
                        if hasSavedKey, draft.newKey.isEmpty {
                            Button("Remove") { form.wrappedValue.removesKey = true }
                                .buttonStyle(MonoActionButtonStyle(.secondary, size: .small))
                                .accessibilityLabel("Remove the saved key")
                        }
                    }
                }

                SettingsNotice("Dictari does not check how accurate this model is, or what the program does with your audio. It could store it or send it elsewhere.",
                               systemImage: "exclamationmark.triangle")

                result

                HStack(spacing: 8) {
                    if check == .running {
                        ProgressView().controlSize(.small).tint(Mono.secondaryText)
                            .accessibilityLabel("Testing the server")
                    }
                    Spacer(minLength: 0)
                    Button(String(localized: "Test", comment: "Button: check that the local server answers")) { run(activate: false) }
                        .buttonStyle(MonoActionButtonStyle(.secondary, size: .small))
                        .help("Sends one second of silence to the server")
                    if !isActive || isEdited || loadFailure != nil {
                        Button(String(localized: "Use", comment: "Button: switch to this transcription model")) { run(activate: true) }
                            .buttonStyle(MonoActionButtonStyle(.primary, size: .small))
                            .accessibilityLabel("Use the local server")
                    }
                }
                .disabled(isIncomplete || check == .running || app.modelDownloadState.isInProgress)
            }
            .padding(Metrics.cardPadding)
            .monoAnimation(Motion.reveal, value: check)
            .monoAnimation(Motion.snap, value: isActive)
        }
        .onAppear { draft = LocalServerDraft(saved) }
        .onDisappear { checkTask?.cancel() }
    }

    @ViewBuilder
    private var result: some View {
        switch check {
        case .passed(let elapsed):
            let time = elapsed.formatted(.units(allowed: [.seconds], width: .abbreviated,
                                                fractionalPart: .show(length: 1)))
            SettingsNotice("The server answered in \(time). Dictate something to judge the text.",
                           systemImage: "checkmark.circle")
                .transition(.monoReveal(reduceMotion: reduceMotion))
        case .failed(let reason):
            SettingsNotice(reason, systemImage: "exclamationmark.circle")
                .transition(.monoReveal(reduceMotion: reduceMotion))
        case .idle, .running:
            if let loadFailure {
                SettingsNotice(loadFailure, systemImage: "exclamationmark.circle")
            }
        }
    }

    private func field(_ label: LocalizedStringKey, @ViewBuilder control: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingsSectionLabel(label)
            control()
                .textFieldStyle(.plain)
                .font(Typo.body)
                .foregroundStyle(Mono.primaryText)
                .autocorrectionDisabled()
                .accessibilityLabel(label)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                        .fill(Mono.fieldFill)
                )
        }
    }

    private func run(activate: Bool) {
        let tried = draft
        check = .running
        checkTask = Task {
            do {
                let elapsed = try await app.checkLocalServer(tried, activate: activate)
                guard !Task.isCancelled else { return }
                // The typed key is in the Keychain now; do not keep it in the form.
                if activate, app.settings.data.usesLocalServer { draft = LocalServerDraft(saved) }
                check = .passed(elapsed)
            } catch {
                guard !Task.isCancelled else { return }
                check = .failed(error.localizedDescription)
            }
        }
    }
}
