import AVFoundation
import SwiftUI

struct FirstLaunchContent: View {
    @ObservedObject var flow: OnboardingFlow
    let controller: DictationController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if flow.checkingLaunch {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(FireAppearance.page)
            } else if let step = flow.page.step {
                OnboardingPage(
                    step: step, microphone: flow.permissions.microphone,
                    busy: flow.busy, message: flow.message, reduceMotion: reduceMotion,
                    confirmed: flow.page.confirmed,
                    perform: { perform(step) }, refresh: flow.refresh,
                    history: controller.errors)
            } else {
                SettingsView(
                    settings: controller.settings, controller: controller,
                    initialPage: flow.opensSettings ? .settings : .dictionary)
            }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .easeInOut(duration: 0.32),
            value: flow.page.step)
    }

    private func perform(_ step: OnboardingStep) {
        switch step {
        case .welcome: flow.begin()
        case .microphone: Task { await flow.requestMicrophone() }
        case .accessibility: PermissionStatus.openPrivacy("Accessibility")
        case .keychain: Task { await flow.accessKeychain() }
        }
    }
}

struct OnboardingPage: View {
    let step: OnboardingStep
    let microphone: AVAuthorizationStatus
    let busy: Bool
    let message: String?
    var reduceMotion = false
    var confirmed = false
    let perform: () -> Void
    let refresh: () -> Void
    var history: ErrorHistory?
    @Namespace private var mark
    @AccessibilityFocusState private var titleFocused: Bool

    private var title: String {
        switch step {
        case .welcome: "Welcome to Fire Voice"
        case .microphone: "Microphone access"
        case .accessibility: "Insert text in other apps"
        case .keychain: "Keychain access"
        }
    }

    private var detail: String {
        switch step {
        case .welcome: "Dictate into the app you’re using."
        case .microphone:
            switch microphone {
            case .denied: "In Privacy & Security → Microphone, turn on Fire Voice."
            case .restricted:
                "Microphone access is restricted on this Mac. Contact your administrator to enable it."
            default: "Fire Voice uses your microphone while you dictate."
            }
        case .accessibility:
            "Allow Fire Voice in Privacy & Security → Accessibility to use your dictation shortcut"
                + " and insert words at the cursor. If it’s missing, add it with the + button."
        case .keychain:
            "Fire Voice stores the API key for your transcription service in Keychain. "
                + "macOS may ask for your keychain password."
        }
    }

    private var buttonTitle: String {
        switch step {
        case .welcome: "Get started"
        case .microphone:
            switch microphone {
            case .restricted: "Check again"
            case .denied: "Open Microphone Settings"
            default: "Allow microphone access"
            }
        case .accessibility: "Open Accessibility Settings"
        case .keychain: message == nil ? "Access Keychain" : "Try again"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                if step != .welcome { flame(size: 23) }
                Text("Fire Voice").font(.system(size: 15, weight: .semibold))
                Spacer()
                progress
            }
            .padding(.leading, 86).padding(.trailing, 32).frame(height: 60)
            Divider()
            Spacer(minLength: 12)
            illustration.frame(height: 128)
            VStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 36, weight: .semibold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                Text(detail).font(.system(size: 15)).foregroundStyle(.secondary)
                    .frame(maxWidth: 460).multilineTextAlignment(.center).fixedSize(
                        horizontal: false, vertical: true)
            }
            .padding(.horizontal, 32).padding(.top, 20)
            .id(step)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12)))
            Spacer(minLength: 10)
            if let message, step == .keychain {
                Text(message).font(.callout).foregroundStyle(FireAppearance.accent)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
            }
            Divider().padding(.top, 10)
            HStack {
                if confirmed {
                    Label("Access granted", systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(FireAppearance.accent)
                } else if step == .accessibility || (step == .microphone && microphone == .denied) {
                    Button("Check again", action: refresh).disabled(busy || confirmed)
                }
                if let history { OnboardingErrorsButton(history: history) }
                Spacer()
                Button(action: perform) {
                    HStack(spacing: 9) {
                        if busy { ProgressView().controlSize(.small) }
                        Text(buttonTitle)
                        Image(
                            systemName: step == .accessibility
                                || (step == .microphone && microphone == .denied)
                                ? "arrow.up.right" : "arrow.right")
                    }
                    .padding(.horizontal, 5).padding(.vertical, 3)
                }.buttonStyle(FireActionStyle()).disabled(busy || confirmed)
            }.padding(.horizontal, 32).frame(height: 72)
        }
        .frame(minWidth: 650, maxWidth: .infinity, minHeight: 440, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .top)
        .background(FireAppearance.page)
        .onAppear { titleFocused = true }
        .onChange(of: step) { _ in titleFocused = true }
    }

    private var progress: some View {
        HStack(spacing: 5) {
            ForEach(OnboardingStep.allCases, id: \.self) { item in
                Capsule().fill(item == step ? FireAppearance.accent : FireAppearance.rule)
                    .frame(width: item == step ? 22 : 7, height: 5)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \((OnboardingStep.allCases.firstIndex(of: step) ?? 0) + 1) of 4")
    }

    private func flame(size: CGFloat) -> some View {
        Image(systemName: FireAppearance.flameSymbol)
            .font(.system(size: size, weight: .medium))
            .foregroundStyle(Color(nsColor: FireAppearance.flameColor))
            .matchedGeometryEffect(id: "flame", in: mark, properties: reduceMotion ? [] : .frame)
            .accessibilityHidden(true)
    }

    private var illustration: some View {
        HStack(spacing: 16) {
            switch step {
            case .welcome:
                flame(size: 88)
                VoiceBars(animated: !reduceMotion)
            case .microphone:
                Image(systemName: "mic.fill").font(.system(size: 48, weight: .medium))
                VoiceBars(animated: false)
            case .accessibility:
                InsertionSample(animated: !reduceMotion)
            case .keychain:
                Image(systemName: "key.horizontal.fill").font(.system(size: 54, weight: .medium))
            }
        }
        .foregroundStyle(Color(nsColor: FireAppearance.flameColor))
        .padding(.horizontal, 24).frame(height: step == .welcome ? 120 : 96)
        .background(
            LinearGradient(
                colors: [Color(white: 0.24), Color(white: 0.105)],
                startPoint: .topLeading, endPoint: .bottomTrailing), in: Capsule()
        )
        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1))
        .shadow(color: FireAppearance.accent.opacity(0.16), radius: 16, y: 7)
        .accessibilityHidden(true)
    }
}

private struct VoiceBars: View {
    let animated: Bool
    @State private var settled = false
    var body: some View {
        HStack(spacing: 5) {
            ForEach(Array([17, 29, 48, 34, 20].enumerated()), id: \.offset) { index, height in
                Capsule().fill(.white.opacity(0.9)).frame(width: 6, height: CGFloat(height))
                    .scaleEffect(x: 1, y: settled || !animated ? 1 : 0.35)
                    .animation(
                        animated ? .easeOut(duration: 0.32).delay(Double(index) * 0.05) : nil,
                        value: settled)
            }
        }.onAppear { settled = true }
    }
}

private struct InsertionSample: View {
    let animated: Bool
    @State private var letters = 0

    var body: some View {
        HStack(spacing: 3) {
            Text(animated ? String("Hello".prefix(letters)) : "Hello")
                .font(.system(size: 36, weight: .medium)).foregroundStyle(.white)
            Capsule().frame(width: 3, height: 38)
        }
        .frame(width: 110, alignment: .leading)
        .task {
            guard animated else { return }
            for count in 1...5 {
                try? await Task.sleep(for: .milliseconds(95))
                guard !Task.isCancelled else { return }
                letters = count
            }
        }
    }
}

private struct OnboardingErrorsButton: View {
    @ObservedObject var history: ErrorHistory
    @State private var showsErrors = false

    var body: some View {
        if history.storageUnavailable || !history.entries.isEmpty {
            Button("Errors…") { showsErrors = true }
                .accessibilityIdentifier("onboarding.errors")
                .sheet(isPresented: $showsErrors) {
                    VStack(alignment: .trailing, spacing: 0) {
                        ErrorsView(history: history)
                            .frame(
                                maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        Button("Done") { showsErrors = false }
                            .keyboardShortcut(.cancelAction).padding([.bottom, .trailing], 20)
                    }
                    .frame(width: 520, height: 380)
                    .background(FireAppearance.page)
                }
        }
    }
}
