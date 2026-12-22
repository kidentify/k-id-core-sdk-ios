import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

#if canImport(UIKit)
    import UIKit
#endif

/// The QR code of `url`, one pixel per module, or nil when it can't be drawn.
func qrCodeImage(_ url: String) -> CGImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(url.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    return CIContext().createCGImage(output, from: output.extent)
}

/// Where a successful code refresh sends VoiceOver: to the new code when it was still on the refresh button,
/// otherwise nowhere, and the new code is announced.
enum RefreshedCodeFocus: Equatable {
    case focus, announce

    init(focusOnButton: Bool) { self = focusOnButton ? .focus : .announce }
}

struct ParentCodeCard: View {
    @EnvironmentObject private var core: KIDCoreContext
    let parentCode: ParentCode
    let refresh: () async -> KIDResult
    @State private var busy = false
    @State private var failed = false
    @State private var afterRefresh: RefreshedCodeFocus?
    @State private var now = Date()
    @AccessibilityFocusState private var buttonFocused: Bool
    @AccessibilityFocusState private var codeFocused: Bool

    private func getNewCode() async {
        guard !busy else { return }
        busy = true
        failed = false
        let ok = (await refresh()).ok
        if ok { afterRefresh = RefreshedCodeFocus(focusOnButton: buttonFocused) }
        failed = !ok
        busy = false
    }

    private func settleFocus(_ codeText: String) {
        guard let next = afterRefresh else { return }
        afterRefresh = nil
        switch next {
        case .focus:
            codeFocused = true
        case .announce:
            #if canImport(UIKit)
                UIAccessibility.post(notification: .announcement, argument: codeText)
            #endif
        }
    }

    // Re-renders when the code expires. TimelineView can't do this: an explicit schedule renders its first entry's
    // date up front, which would show a fresh code as already expired.
    private func renderAtExpiry() async {
        now = Date()
        guard let expiresAt = parentCode.expiresAt, expiresAt > now else { return }
        try? await Task.sleep(nanoseconds: UInt64(expiresAt.timeIntervalSince(now) * 1_000_000_000))
        now = Date()
    }

    var body: some View {
        let t = core.strings.askAnAdult
        let a = core.appearance
        let codeText = "\(t.codeLabel): \(parentCode.code)"
        // The expired view stays up until the refresh answers, so the button keeps its focus meanwhile.
        let showExpired = busy || parentCode.expiresAt.map { now >= $0 } ?? false
        VStack(alignment: .leading, spacing: 12) {
            Text(t.codeTitle).kidElement(a, .title)
            if showExpired {
                Text(t.codeExpiredDescription).kidElement(a, .muted)
                Button {
                    Task { await getNewCode() }
                } label: {
                    Text(busy ? t.refreshingCode : t.refreshCode).frame(maxWidth: .infinity).kidElement(a, .button)
                }
                .buttonStyle(.plain)
                .accessibilityFocused($buttonFocused)
                if failed {
                    Text(t.refreshCodeError).kidElement(a, .danger).announced(t.refreshCodeError)
                }
            } else {
                Text(t.codeDescription).kidElement(a, .muted)
                if let image = qrCodeImage(parentCode.url) {
                    // Dark on light in every theme: scanners expect it.
                    Image(decorative: image, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 176, height: 176)
                        .padding(8)
                        .background(Color.white)
                        .accessibilityElement()
                        .accessibilityLabel(t.qrCodeScreenReaderLabel)
                        .accessibilityAddTraits(.isImage)
                        .frame(maxWidth: .infinity)
                }
                Text(format(t.codeWebsite, ["website": parentCode.website])).kidElement(a, .muted)
                ParentCodeText(code: parentCode.code, label: t.codeLabel, variables: a.variables)
                    .accessibilityFocused($codeFocused)
                    .onAppear { settleFocus(codeText) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: parentCode.expiresAt) { await renderAtExpiry() }
        .preference(key: ShownParentCodeKey.self, value: showExpired ? nil : parentCode.code)
        .kidElement(a, .card, .askAnAdult)
    }
}

/// The code, large and spaced like the VPC widget's, read out as "Code, K7M4XP".
struct ParentCodeText: View {
    let code: String
    let label: String
    let variables: AppearanceVariables

    private static let size: CGFloat = 32

    var body: some View {
        Text(code)
            .tracking(Self.size * 0.2)
            .font(variables.font(size: Self.size, weight: .medium))
            .foregroundColor(variables.colorPrimary)
            .frame(maxWidth: .infinity)
            .accessibilityLabel("\(label): \(code)")
    }
}

struct OrDivider: View {
    @EnvironmentObject private var core: KIDCoreContext

    var body: some View {
        let line = Rectangle().fill(core.appearance.variables.colorBorder).frame(height: 1)
        HStack(spacing: 12) {
            line
            Text(core.strings.askAnAdult.or).kidElement(core.appearance, .muted).fixedSize()
            line
        }
    }
}

/// The code the card shows, or nil while it shows the expired state.
struct ShownParentCodeKey: PreferenceKey {
    static let defaultValue: String? = nil
    static func reduce(value: inout String?, nextValue: () -> String?) { value = value ?? nextValue() }
}
