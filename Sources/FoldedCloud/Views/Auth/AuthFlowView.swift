import AppKit
import CoreImage.CIFilterBuiltins
import FoldedCore
import SwiftUI

struct AuthFlowView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme

    @Namespace private var modeSwitchNS

    @State private var authMode: AuthMode = .qr
    @State private var phoneInput: String = ""
    @State private var codeInput: String = ""
    @State private var passwordInput: String = ""
    @State private var showPassword: Bool = false
    @State private var manualAPIID: String = ""
    @State private var manualAPIHash: String = ""
    @State private var isBusy: Bool = false
    @FocusState private var focusedField: Field?

    enum AuthMode: String, CaseIterable {
        case qr
        case phone

        var title: String {
            switch self {
            case .qr: return L10n.tr("auth.method.qr")
            case .phone: return L10n.tr("auth.method.phone")
            }
        }

        var icon: String {
            switch self {
            case .qr: return "qrcode"
            case .phone: return "phone"
            }
        }
    }

    enum Field: Hashable {
        case phone, code, password, apiID, apiHash
    }

    private struct AuthSyncTrigger: Equatable {
        let mode: AuthMode
        let isWaitingPhone: Bool
        let isWaitingQR: Bool
    }

    private var syncTrigger: AuthSyncTrigger {
        let isWaitPhone: Bool
        let isWaitQR: Bool
        switch model.authState {
        case .waitingPhoneNumber:
            isWaitPhone = true
            isWaitQR = false
        case .waitingQRCode:
            isWaitPhone = false
            isWaitQR = true
        default:
            isWaitPhone = false
            isWaitQR = false
        }
        return AuthSyncTrigger(mode: authMode, isWaitingPhone: isWaitPhone, isWaitingQR: isWaitQR)
    }

    /// Stable visual phase key so SwiftUI only animates genuine screen transitions (never re-triggering on QR token refresh).
    private var authStageKey: String {
        switch model.authState {
        case .idle: return model.config.hasTelegramCredentials ? "idle" : "manual_api"
        case .waitingPhoneNumber, .waitingQRCode: return "entry_\(authMode.rawValue)"
        case .waitingCode: return "code"
        case .waitingPassword: return "password"
        case .confirmingSignIn: return "confirming"
        case .error: return "error"
        case .closed: return "closed"
        case .ready: return "ready"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Fixed top breathing room — brandHeader NEVER jumps vertically when switching modes or steps!
            brandHeader
                .padding(.top, 30)
                .padding(.bottom, 20)

            Group {
                if !model.config.hasTelegramCredentials, case .idle = model.authState {
                    credentialsSetupCard
                } else {
                    authCard
                }
            }

            Spacer(minLength: 14)

            capabilityStrip
                .padding(.bottom, 18)
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: syncTrigger) {
            if authMode == .qr && syncTrigger.isWaitingPhone {
                await model.requestQRCode()
            } else if authMode == .phone && syncTrigger.isWaitingQR {
                await model.switchToPhoneLogin()
            }
        }
    }

    // MARK: - Brand Header (Pinned Vertically)

    private var brandHeader: some View {
        VStack(spacing: 10) {
            Image("BrandLogo")
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.08), radius: 8, y: 3)

            VStack(spacing: 3) {
                Text("Folded Cloud")
                    .font(.system(size: 21, weight: .semibold))
                    .tracking(-0.3)

                Text(L10n.tr("auth.subtitle"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }

    // MARK: - Main Auth Card (Fixed Steady Height — Zero Layout Jump!)

    private var authCard: some View {
        let showSwitcher: Bool = {
            switch model.authState {
            case .waitingPhoneNumber, .waitingQRCode: return true
            default: return false
            }
        }()

        return VStack(spacing: 16) {
            if showSwitcher {
                modeSwitcher
                    .transition(.opacity)
            }

            ZStack {
                switch model.authState {
                case .idle:
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(L10n.tr("auth.connecting"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)

                case .waitingPhoneNumber, .waitingQRCode:
                    if authMode == .qr {
                        qrSection
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .scale(scale: 0.97)),
                                removal: .opacity
                            ))
                    } else {
                        phoneSection
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .scale(scale: 0.97)),
                                removal: .opacity
                            ))
                    }

                case .waitingCode(let hint):
                    codeVerificationSection(phoneHint: hint)
                        .transition(.asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        ))

                case .waitingPassword(let hint):
                    passwordVerificationSection(hint: hint)
                        .transition(.asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .leading).combined(with: .opacity)
                        ))

                case .error(let err):
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 26, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(err)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L10n.tr("common.retry")) {
                            Task { await model.switchToPhoneLogin() }
                        }
                        .buttonStyle(ApplePrimaryButtonStyle())
                    }
                    .transition(.opacity)

                case .closed:
                    VStack(spacing: 12) {
                        Text(L10n.tr("auth.sessionEnded"))
                            .font(.headline)
                        Button(L10n.tr("auth.signInAgain")) {
                            Task { await model.switchToPhoneLogin() }
                        }
                        .buttonStyle(ApplePrimaryButtonStyle())
                    }
                    .transition(.opacity)

                case .confirmingSignIn:
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text(L10n.tr("auth.confirmedTitle"))
                            .font(.system(size: 14.5, weight: .semibold))
                        Text(L10n.tr("auth.confirmedSubtitle"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)

                case .ready:
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text(L10n.tr("auth.connectingHubTitle"))
                            .font(.system(size: 14.5, weight: .semibold))
                        Text(L10n.tr("auth.connectingHubSubtitle"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 256, maxHeight: 256)
            .clipped()
        }
        .padding(20)
        .frame(width: 368)
        .background(cardSurface)
        .animation(.spring(response: 0.34, dampingFraction: 0.86), value: authStageKey)
    }

    private var cardSurface: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.04), radius: 12, y: 4)
    }

    // MARK: - Segmented Switcher (Smooth Apple Spring Pill)

    private var modeSwitcher: some View {
        HStack(spacing: 3) {
            ForEach(AuthMode.allCases, id: \.self) { mode in
                let isSelected = (authMode == mode)
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                        authMode = mode
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: mode.icon)
                            .font(.system(size: 12, weight: .medium))
                        Text(mode.title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .background {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(colorScheme == .dark ? Color.white.opacity(0.14) : Color(nsColor: .windowBackgroundColor))
                                .shadow(color: .black.opacity(colorScheme == .dark ? 0.2 : 0.06), radius: 2, y: 1)
                                .matchedGeometryEffect(id: "authModeThumb", in: modeSwitchNS)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
        )
    }

    // MARK: - Compact QR Section

    private var qrSection: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 170, height: 170)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5)
                    )

                if case .waitingQRCode(let link) = model.authState, let img = generateQRImage(from: link) {
                    ZStack {
                        Image(nsImage: img)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 146, height: 146)

                        Image("BrandLogo")
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fit)
                            .frame(width: 26, height: 26)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .padding(3)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                } else {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text(L10n.tr("auth.preparingQR"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.25), value: model.authState)

            VStack(alignment: .leading, spacing: 5) {
                stepRow(number: "1", text: L10n.tr("auth.qrStep1"))
                stepRow(number: "2", text: L10n.tr("auth.qrStep2"))
                stepRow(number: "3", text: L10n.tr("auth.qrStep3"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func stepRow(number: String, text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(number)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .background(Circle().fill(Color.primary.opacity(0.06)))
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Phone Section

    private var phoneSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("auth.phoneLabel"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)

                TextField("+1 555 000 0000", text: $phoneInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($focusedField, equals: .phone)
                    .onSubmit { sendPhone() }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(inputBackground(isFocused: focusedField == .phone))
            }

            Button {
                sendPhone()
            } label: {
                if isBusy {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Text(L10n.tr("common.continue"))
                }
            }
            .buttonStyle(ApplePrimaryButtonStyle())
            .disabled(phoneInput.trimmingCharacters(in: .whitespacesAndNewlines).count < 7 || isBusy)

            Text(L10n.tr("auth.phoneHint"))
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focusedField = .phone }
    }

    // MARK: - Code Verification Section

    private func codeVerificationSection(phoneHint: String?) -> some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)

            VStack(spacing: 4) {
                Text(L10n.tr("auth.codeLabel"))
                    .font(.system(size: 15.5, weight: .semibold))
                if let phoneHint, !phoneHint.isEmpty {
                    Text(L10n.tr("auth.codeSentTo", phoneHint))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            TextField("12345", text: $codeInput)
                .textFieldStyle(.plain)
                .font(.system(size: 21, weight: .semibold, design: .monospaced))
                .multilineTextAlignment(.center)
                .focused($focusedField, equals: .code)
                .onSubmit { submitCode() }
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(inputBackground(isFocused: focusedField == .code))

            Button {
                submitCode()
            } label: {
                if isBusy {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Text(L10n.tr("auth.confirm"))
                }
            }
            .buttonStyle(ApplePrimaryButtonStyle())
            .disabled(codeInput.trimmingCharacters(in: .whitespaces).isEmpty || isBusy)

            Button {
                codeInput = ""
                authMode = .phone
                Task { await model.switchToPhoneLogin() }
            } label: {
                Label(L10n.tr("auth.changePhone"), systemImage: "chevron.left")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focusedField = .code }
    }

    // MARK: - 2FA Password Section

    private func passwordVerificationSection(hint: String) -> some View {
        VStack(spacing: 14) {
            Spacer(minLength: 0)

            VStack(spacing: 4) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.bottom, 2)
                Text(L10n.tr("auth.cloudPassword"))
                    .font(.system(size: 15.5, weight: .semibold))
                if !hint.isEmpty {
                    Text(L10n.tr("auth.passwordHint", hint))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Group {
                    if showPassword {
                        TextField(L10n.tr("auth.enterPassword"), text: $passwordInput)
                    } else {
                        SecureField(L10n.tr("auth.enterPassword"), text: $passwordInput)
                    }
                }
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($focusedField, equals: .password)
                .onSubmit { submitPassword() }

                Button {
                    showPassword.toggle()
                } label: {
                    Image(systemName: showPassword ? "eye.slash" : "eye")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(inputBackground(isFocused: focusedField == .password))

            Button {
                submitPassword()
            } label: {
                if isBusy {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Text(L10n.tr("auth.signIn"))
                }
            }
            .buttonStyle(ApplePrimaryButtonStyle())
            .disabled(passwordInput.isEmpty || isBusy)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { focusedField = .password }
    }

    // MARK: - Manual API Credentials

    private var credentialsSetupCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.tr("auth.apiSetupTitle"))
                    .font(.system(size: 15.5, weight: .semibold))
                Text(L10n.tr("auth.apiSetupSubtitle"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            TextField("API ID", text: $manualAPIID)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .focused($focusedField, equals: .apiID)
                .background(inputBackground(isFocused: focusedField == .apiID))

            SecureField("API Hash", text: $manualAPIHash)
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .focused($focusedField, equals: .apiHash)
                .background(inputBackground(isFocused: focusedField == .apiHash))

            Button(L10n.tr("common.continue")) {
                guard let id = Int(manualAPIID.trimmingCharacters(in: .whitespaces)),
                      !manualAPIHash.isEmpty else { return }
                Task { await model.configureManualAPICredentials(apiID: id, apiHash: manualAPIHash) }
            }
            .buttonStyle(ApplePrimaryButtonStyle())
            .disabled(Int(manualAPIID) == nil || manualAPIHash.isEmpty)
        }
        .padding(20)
        .frame(width: 368)
        .background(cardSurface)
    }

    // MARK: - Compact Footer

    private var capabilityStrip: some View {
        HStack(spacing: 16) {
            Label("TDLib", systemImage: "bolt.shield")
            Label("Finder", systemImage: "folder")
            Label("AES-256", systemImage: "lock")
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.tertiary)
    }

    private func inputBackground(isFocused: Bool) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color(nsColor: .textBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isFocused ? Color.accentColor : Color.primary.opacity(0.14),
                        lineWidth: isFocused ? 1.5 : 1
                    )
            )
            .animation(.easeOut(duration: 0.15), value: isFocused)
    }

    // MARK: - Actions

    private func sendPhone() {
        let cleaned = phoneInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 7, !isBusy else { return }
        isBusy = true
        Task {
            await model.submitPhone(cleaned)
            isBusy = false
        }
    }

    private func submitCode() {
        let cleaned = codeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !isBusy else { return }
        isBusy = true
        Task {
            await model.submitCode(cleaned)
            isBusy = false
        }
    }

    private func submitPassword() {
        guard !passwordInput.isEmpty, !isBusy else { return }
        isBusy = true
        Task {
            await model.submitPassword(passwordInput)
            isBusy = false
        }
    }

    private func generateQRImage(from string: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "H"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 240, height: 240))
    }
}

private struct ApplePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13.5, weight: .medium))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor)
                    .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1.0) : 0.38)
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.spring(response: 0.2, dampingFraction: 0.8), value: configuration.isPressed)
    }
}

// MARK: - Native Apple Startup & Workspace Loading Splash

/// Minimal, serene macOS launch & workspace-connection screen.
/// Replaces the old login-card spinner box so returning users never see misleading sign-in
/// headers or jarring window jumps while TDLib restores the session and mounts Finder.
struct StartupSplashView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme

    @State private var appeared = false
    @State private var breathing = false
    @State private var pillSweep = false

    private var stageCopy: (key: String, title: String, subtitle: String?) {
        switch model.authState {
        case .confirmingSignIn:
            return (
                "confirming",
                L10n.tr("auth.confirmedTitle"),
                L10n.tr("auth.confirmedSubtitle")
            )
        case .ready:
            let subtitle = model.hasSavedSession
                ? L10n.tr("startup.preparingDriveSubtitle")
                : L10n.tr("auth.connectingHubSubtitle")
            return (
                "preparing_\(model.hasSavedSession)",
                L10n.tr("auth.connectingHubTitle"),
                subtitle
            )
        default:
            return (
                "connecting",
                L10n.tr("auth.connecting"),
                nil
            )
        }
    }

    var body: some View {
        let copy = stageCopy

        ZStack {
            Color(nsColor: .windowBackgroundColor)

            // Subtle ambient studio glow centered behind the icon
            RadialGradient(
                colors: [
                    Color.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.085),
                    Color.accentColor.opacity(0.0)
                ],
                center: UnitPoint(x: 0.5, y: 0.42),
                startRadius: 10,
                endRadius: 230
            )
            .allowsHitTesting(false)

            VStack(spacing: 22) {
                // Hero App Icon with soft breathing aura
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.24 : 0.16))
                        .frame(width: 96, height: 96)
                        .blur(radius: 26)
                        .scaleEffect(breathing ? 1.14 : 0.90)
                        .opacity(breathing ? 0.95 : 0.65)
                        .animation(
                            .easeInOut(duration: 2.1).repeatForever(autoreverses: true),
                            value: breathing
                        )

                    Image("BrandLogo")
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 17, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(colorScheme == .dark ? 0.22 : 0.55),
                                            Color.primary.opacity(0.08)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    ),
                                    lineWidth: 0.75
                                )
                        )
                        .shadow(color: Color.accentColor.opacity(colorScheme == .dark ? 0.30 : 0.18), radius: 18, y: 8)
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.08), radius: 4, y: 2)
                }

                VStack(spacing: 14) {
                    Text("Folded Cloud")
                        .font(.system(size: 22, weight: .semibold))
                        .tracking(-0.35)

                    // Sleek Apple-style indeterminate capsule progress track
                    ZStack {
                        Capsule()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.13 : 0.085))
                            .frame(width: 176, height: 4)

                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.accentColor.opacity(0.25),
                                        Color.accentColor,
                                        Color.accentColor.opacity(0.25)
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: 66, height: 4)
                            .offset(x: pillSweep ? 56 : -56)
                            .animation(
                                .easeInOut(duration: 1.05).repeatForever(autoreverses: true),
                                value: pillSweep
                            )
                    }
                    .frame(width: 176, height: 4)
                    .clipShape(Capsule())

                    // Fixed-height status slot so stage text cross-fades with zero vertical shift
                    VStack(spacing: 4) {
                        Text(copy.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.82))
                            .lineLimit(1)

                        if let subtitle = copy.subtitle {
                            Text(subtitle)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                        }
                    }
                    .id(copy.key)
                    .transition(.opacity)
                    .animation(.easeInOut(duration: 0.22), value: copy.key)
                    .frame(maxWidth: 320, minHeight: 38, alignment: .top)
                }
            }
            .padding(32)
            .scaleEffect(appeared ? 1.0 : 0.96)
            .opacity(appeared ? 1.0 : 0.0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                appeared = true
            }
            DispatchQueue.main.async {
                breathing = true
                pillSweep = true
            }
        }
    }
}
