import SwiftUI
#if os(iOS)
    import UIKit
#endif

extension KIDStrings {
    func permissionName(_ name: String) -> String { permissions[name]?.name ?? name }
}

enum VerifyAgeStep: Equatable {
    case verify, email, sending
}

/// Where a Verify age row goes once its own request returns. A failure puts it back to its button with the error, so
/// the player starts over; without an email, `invalidRequest` is the age check asking for the player's email instead.
func verifyAgeStep(after res: KIDResult, sentEmail: Bool) -> (step: VerifyAgeStep, failed: KIDErrorCode?) {
    if res.ok { return (.verify, nil) }
    let code = res.error?.code ?? .unavailable
    if !sentEmail && code == .invalidRequest { return (.email, nil) }
    return (.verify, code)
}

/// Whether the grownup ask button takes a press: never while an ask from it is still sending, and while a request
/// waits, only to retry its failed email.
func grownupAskEnabled(inFlight: Bool, retryEmail: Bool, asking: Bool, emailInvalid: Bool) -> Bool {
    !asking && (!inFlight || retryEmail) && !emailInvalid
}

/// Whether the ask on screen is a grownup ask rather than a Verify age row's own age check: by its kind, or before
/// the kind is known, by its permissions, which a grownup ask only has guardian-managed.
func isGrownupAsk(_ challenge: SettingsChallengeState, permissions: [Permission]) -> Bool {
    if let kind = challenge.challengeKind { return kind == .parentalConsent }
    return !challenge.permissions.isEmpty
        && challenge.permissions.allSatisfy { name in
            permissions.contains { $0.permissionName == name && $0.managedBy == .guardian }
        }
}

func ageCheckFailed(_ challenge: SettingsChallengeState, for name: PermissionName) -> Bool {
    challenge.status == .fail && challenge.challengeKind == .ageAssurance && challenge.permissions.contains(name)
}

enum GrownupFailure: Equatable {
    case ownAsk, declined
}

func stillOff(_ names: [PermissionName], in permissions: [Permission]) -> [PermissionName] {
    let enabled = Set(permissions.filter(\.enabled).map(\.permissionName))
    return names.filter { !enabled.contains($0) }
}

/// A failed ask's permissions, staged again so a retry sends the same list: a grownup ask whose own request failed, or
/// one the challenge settled as fail. A resumed ask that failed before its kind was known is not staged.
func restagesFailedAsk(_ challenge: SettingsChallengeState, permissions: [Permission]) -> Bool {
    (challenge.status == .error && isGrownupAsk(challenge, permissions: permissions))
        || (challenge.status == .fail && challenge.challengeKind == .parentalConsent)
}

/// The grownup form's failure while any permission it asked for is still off: a settled ask, or the controller's
/// `askError` for a send that failed. A failed ask whose kind is still unknown is shown as the grownup's.
func grownupFailure(_ challenge: SettingsChallengeState, askError: Bool, permissions: [Permission]) -> GrownupFailure? {
    let grownup =
        isGrownupAsk(challenge, permissions: permissions) || (challenge.challengeKind == nil && challenge.status == .fail)
    let failed = challenge.status == .error || challenge.status == .fail || askError
    guard grownup, failed, !stillOff(challenge.permissions, in: permissions).isEmpty else { return nil }
    return challenge.status == .fail ? .declined : .ownAsk
}

extension View {
    /// Reads the message out as it appears, like a web `role="alert"`.
    func announced(_ message: String) -> some View {
        onAppear {
            #if os(iOS)
                UIAccessibility.post(notification: .announcement, argument: message)
            #endif
        }
    }
}

private struct PlayerRow: View {
    @EnvironmentObject private var core: KIDCoreContext
    @EnvironmentObject private var settings: SettingsController
    let permission: Permission
    @State private var busy = false
    @State private var failed = false

    private func toggle(_ enabled: Bool) async {
        busy = true
        failed = false
        if !(await settings.change(permission.permissionName, enabled: enabled)).ok { failed = true }
        busy = false
    }

    var body: some View {
        let t = core.strings.settings
        let a = core.appearance
        let name = format(t.enabledLabel, ["permission": core.strings.permissionName(permission.name)])
        HStack(spacing: 12) {
            Text(name).kidElement(a, .label)
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Toggle(
                    isOn: Binding(get: { permission.enabled }, set: { value in Task { await toggle(value) } })
                ) {
                    Text(permission.enabled ? t.on : t.off).kidElement(a, .muted)
                }
                .fixedSize()
                .tint(a.variables.colorPrimary)
                .disabled(busy)
                .accessibilityLabel(name)
                if failed {
                    Text(t.error).kidElement(a, .danger).announced(t.error)
                }
            }
            .kidElement(a, .controlColumn)
        }
        .kidElement(a, .row)
    }
}

private struct VerifyAgeRow: View {
    @EnvironmentObject private var core: KIDCoreContext
    @EnvironmentObject private var settings: SettingsController
    let permission: Permission
    let disabled: Bool
    @State private var step = VerifyAgeStep.verify
    @State private var failedCode: KIDErrorCode?
    @State private var email = ""

    private func request(email playerEmail: String?) async -> KIDResult {
        step = .sending
        failedCode = nil
        let res = await settings.upgrade([permission.permissionName], approverEmail: playerEmail)
        (step, failedCode) = verifyAgeStep(after: res, sentEmail: playerEmail != nil)
        return res
    }

    var body: some View {
        let strings = core.strings
        let t = strings.settings
        let a = core.appearance
        let name = format(t.enabledLabel, ["permission": strings.permissionName(permission.name)])
        let challenge = settings.permissionSettings.challenge
        let mine = challenge.challengeKind == .ageAssurance && challenge.permissions.contains(permission.permissionName)
        if step == .sending || (mine && challenge.status == .pending) {
            HStack(spacing: 12) {
                Text(name).kidElement(a, .label)
                Spacer()
                Text(step == .sending ? strings.verifyAge.submitting : t.verifying).kidElement(a, .muted)
            }
            .kidElement(a, .row)
        } else if step == .email {
            ChallengeEmailForm(
                strings: \.verifyAge,
                element: .verifyAge,
                setEmail: { email = $0 },
                send: { await request(email: email) },
                onSent: nil
            )
        } else {
            HStack(spacing: 12) {
                Text(name).kidElement(a, .label)
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Button {
                        Task { _ = await request(email: nil) }
                    } label: {
                        Text(strings.verifyAge.title).kidElement(a, .pill, .pillAsk)
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                    .accessibilityLabel("\(strings.verifyAge.title) \(name)")
                    if let failedCode {
                        let message = failedCode == .invalidRequest ? strings.verifyAge.invalidEmail : strings.verifyAge.error
                        Text(message).kidElement(a, .danger).announced(message)
                    } else if ageCheckFailed(challenge, for: permission.permissionName) {
                        Text(t.ageCheckFailed).kidElement(a, .danger).announced(t.ageCheckFailed)
                    }
                }
                .kidElement(a, .controlColumn)
            }
            .kidElement(a, .row)
        }
    }
}

private struct GuardianRow: View {
    @EnvironmentObject private var core: KIDCoreContext
    let permission: Permission
    let added: Bool
    let disabled: Bool
    let onToggle: () -> Void

    var body: some View {
        let t = core.strings.settings
        let a = core.appearance
        let name = format(t.enabledLabel, ["permission": core.strings.permissionName(permission.name)])
        HStack(spacing: 12) {
            Text(name).kidElement(a, .label)
            Spacer()
            if permission.enabled {
                Text(t.granted).kidElement(a, .muted)
            } else {
                Button(action: onToggle) {
                    Text(added ? t.added : t.ask).kidElement(a, .pill, added ? .pillAdded : .pillAsk)
                }
                .buttonStyle(.plain)
                .disabled(disabled)
                .accessibilityLabel("\(added ? t.added : t.ask) \(name)")
            }
        }
        .kidElement(a, .row)
    }
}

public struct KIDPermissionSettings: View {
    @EnvironmentObject private var core: KIDCoreContext
    @EnvironmentObject private var settings: SettingsController
    @State private var staged: [PermissionName] = []
    @State private var approverEmail = ""
    @State private var codeEmail = ""
    // The ask this form is sending, so its button shows it and takes no second press.
    @State private var asking = false

    public init() {}

    // Seed the editable set from a failed batch so a retry edits and submits the same list, never a subset.
    private func reseed(_ challenge: SettingsChallengeState, _ permissions: [Permission]) {
        if restagesFailedAsk(challenge, permissions: permissions) && staged.isEmpty {
            staged = stillOff(challenge.permissions, in: permissions)
        }
    }

    // The ask's failure, like the rest of it, is the controller's (`askError`): a result that returns late never lands
    // here.
    private func ask(hasApproverEmail: Bool, retryEmail: Bool) async {
        let names = retryEmail ? settings.state.challenge.permissions : staged
        guard !names.isEmpty, !asking else { return }
        staged = []
        asking = true
        await settings.upgrade(names, approverEmail: hasApproverEmail || approverEmail.isEmpty ? nil : approverEmail)
        asking = false
    }

    public var body: some View {
        let strings = core.strings
        let t = strings.settings
        let a = core.appearance
        let s = settings.permissionSettings
        let inFlight = s.challenge.status == .sending || s.challenge.status == .pending
        let needsEmail = !s.hasApproverEmail && !inFlight
        let waiting = s.challenge.status == .pending && s.challenge.challengeKind != .ageAssurance
        // A request whose email to the linked grownup failed keeps its code; the button retries that email.
        let retryEmail = waiting && s.challenge.parentCode != nil && s.hasApproverEmail && !settings.state.askEmailed
        let askError = settings.state.askError
        let failure = grownupFailure(s.challenge, askError: askError != nil, permissions: s.permissions)
        Group {
            if s.error != nil && !s.isLoaded {
                Text(t.error).kidElement(a, .danger).announced(t.error)
            } else if s.isLoaded {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(s.permissions.filter { $0.managedBy != .prohibited }, id: \.name) { p in
                        let name = p.permissionName
                        if p.managedBy == .guardian {
                            GuardianRow(
                                permission: p,
                                added: inFlight ? s.challenge.permissions.contains(name) : staged.contains(name),
                                disabled: inFlight
                            ) {
                                staged = staged.contains(name) ? staged.filter { $0 != name } : staged + [name]
                            }
                        } else if p.verifiedAgeThreshold != nil && !p.enabled {
                            VerifyAgeRow(permission: p, disabled: inFlight || !staged.isEmpty)
                        } else {
                            PlayerRow(permission: p)
                        }
                    }
                    if !staged.isEmpty || asking || waiting {
                        VStack(alignment: .leading, spacing: 12) {
                            if needsEmail {
                                Text(strings.askAnAdult.title).kidElement(a, .label)
                                Text(strings.askAnAdult.description).kidElement(a, .muted)
                                emailField(strings.askAnAdult.emailPlaceholder).kidElement(a, .input)
                            }
                            Button {
                                Task { await ask(hasApproverEmail: s.hasApproverEmail, retryEmail: retryEmail) }
                            } label: {
                                Text(asking ? t.asking : waiting && !retryEmail ? t.waiting : t.askGrownup)
                                .frame(maxWidth: .infinity)
                                .kidElement(a, .button)
                            }
                            .buttonStyle(.plain)
                            .disabled(
                                !grownupAskEnabled(
                                    inFlight: inFlight, retryEmail: retryEmail, asking: asking,
                                    emailInvalid: needsEmail && !approverEmail.isEmpty && !isValidEmail(approverEmail)))
                        }
                        .kidElement(a, .askForm)
                    }
                    if waiting, let parentCode = s.challenge.parentCode {
                        // Keyed by request, so a card's or form's own result never lands on a newer request's view.
                        ParentCodeCard(parentCode: parentCode, refresh: { await settings.refreshParentCode() })
                            .id(s.challenge.challengeId)
                        // Once the ask is emailed, from here or anywhere else, the form gives way to the waiting
                        // button alone.
                        if !s.hasApproverEmail, !settings.state.askEmailed {
                            OrDivider()
                            ChallengeEmailForm(
                                strings: \.askAnAdult,
                                element: .askAnAdult,
                                setEmail: { codeEmail = $0 },
                                send: { await settings.upgrade(s.challenge.permissions, approverEmail: codeEmail) },
                                onSent: nil
                            )
                            .id(s.challenge.challengeId)
                        }
                    }
                    if failure == .declined {
                        Text(t.grownupDeclined).kidElement(a, .danger).announced(t.grownupDeclined)
                    } else if failure == .ownAsk {
                        let message =
                            s.hasApproverEmail
                            ? t.error
                            : askError?.code == .invalidRequest ? strings.askAnAdult.invalidEmail : strings.askAnAdult.error
                        Text(message).kidElement(a, .danger).announced(message)
                    }
                }
            }
        }
        .onAppear { reseed(s.challenge, s.permissions) }
        .onChange(of: s.challenge) { reseed($0, s.permissions) }
        .onChange(of: s.permissions) { staged = stillOff(staged, in: $0) }
    }
}

extension KIDPermissionSettings {
    @ViewBuilder
    private func emailField(_ placeholder: String) -> some View {
        #if os(iOS)
            TextField(placeholder, text: $approverEmail)
                .keyboardType(.emailAddress)
                .textContentType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        #else
            TextField(placeholder, text: $approverEmail)
        #endif
    }
}

public struct KIDSettings: View {
    @EnvironmentObject private var core: KIDCoreContext

    public init() {}

    public var body: some View {
        let a = core.appearance
        VStack(alignment: .leading, spacing: 12) {
            Text(core.strings.settings.title).kidElement(a, .title)
            KIDPermissionSettings()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .kidElement(a, .card, .settings)
    }
}
