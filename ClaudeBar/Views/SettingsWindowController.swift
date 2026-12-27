import AppKit
import SwiftUI

/// Manages a standalone Settings window for display options and the Admin API key.
final class SettingsWindowController: NSWindowController {
    private static var shared: SettingsWindowController?

    private init(state: AppState) {
        let view = SettingsView().environmentObject(state)
        // The window follows the view's size, so rows that appear later (Codex sign-in
        // progress, error messages) aren't clipped.
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        let size = host.view.fittingSize

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "ClaudeBar Settings"
        window.contentViewController = host
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError() }

    static func open(state: AppState) {
        if shared == nil { shared = SettingsWindowController(state: state) }
        shared?.showWindow(nil)
        shared?.window?.makeKeyAndOrderFront(nil)
        NSApp.activateCompat()
    }
}

extension NSApplication {
    /// `activate(ignoringOtherApps:)` is deprecated on macOS 14+.
    func activateCompat() {
        if #available(macOS 14.0, *) {
            activate()
        } else {
            activate(ignoringOtherApps: true)
        }
    }
}

// MARK: - SettingsView

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @State private var adminKey: String = KeychainService.shared.readAdminKey() ?? ""
    // Last persisted value — compared against instead of hitting the Keychain on every render
    @State private var storedKey: String = KeychainService.shared.readAdminKey() ?? ""
    @State private var saved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Settings")
                .font(.title2)
                .fontWeight(.semibold)

            VStack(alignment: .leading, spacing: 6) {
                Text("Display")
                    .font(.system(size: 13, weight: .medium))
                // At least one usage service stays on so the menu bar has something to show
                Toggle("Claude usage", isOn: $state.showClaude)
                    .disabled(state.showClaude && !state.showCodex)
                Toggle("Codex usage", isOn: $state.showCodex)
                    .disabled(state.showCodex && !state.showClaude)
                Toggle("API credit balance", isOn: $state.showBilling)
                Toggle("Debug log", isOn: $state.showLog)
            }

            Divider()

            if state.showCodex {
                CodexAccountSettings()
                Divider()
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ClaudeBar \(state.currentVersion)")
                        .font(.system(size: 13, weight: .medium))
                    if let update = state.availableUpdate {
                        Text("Version \(update.version) is available")
                            .font(.system(size: 11))
                            .foregroundStyle(.blue)
                    } else if let status = state.updateStatus {
                        Text(status)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if state.availableUpdate != nil {
                    Button("Install Update") { Task { await state.installUpdate() } }
                } else {
                    Button("Check for Updates") { Task { await state.checkForUpdates(userInitiated: true) } }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Anthropic Admin API Key")
                    .font(.system(size: 13, weight: .medium))
                Text("Optional. Enables 30-day token usage and cost reporting.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                SecureField("sk-ant-admin-…", text: $adminKey)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                if !adminKey.isEmpty {
                    Button("Clear") {
                        KeychainService.shared.deleteAdminKey()
                        adminKey = ""
                        storedKey = ""
                        saved = false
                    }
                    .foregroundStyle(.red)
                }
                Spacer()
                Button("Save") {
                    if adminKey.isEmpty {
                        KeychainService.shared.deleteAdminKey()
                    } else {
                        KeychainService.shared.saveAdminKey(adminKey)
                    }
                    storedKey = adminKey
                    saved = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(adminKey == storedKey)
            }

            if saved {
                Text("Saved. Refresh ClaudeBar to apply.")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

// MARK: - Codex account

/// Sign in, reconnect or sign out of Codex, and pick the Codex CLI if it isn't found.
/// The sign-in runs through the Codex CLI, which keeps the login where it always does.
struct CodexAccountSettings: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Codex Account")
                .font(.system(size: 13, weight: .medium))
            Text(statusText)
                .font(.system(size: 11))
                .foregroundStyle(statusIsProblem ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))

            if state.codexSigningIn {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Finish signing in in your browser…")
                        .font(.system(size: 11))
                    Spacer()
                    Button("Cancel") { state.cancelCodexSignIn() }
                }
            } else {
                HStack {
                    Button(state.isCodexSignedIn ? "Reconnect…" : "Sign In…") {
                        Task { await state.signInToCodex() }
                    }
                    .disabled(state.codexAccount == .cliMissing)
                    if state.isCodexSignedIn {
                        Button("Sign Out") { Task { await state.signOutOfCodex() } }
                            .help("Signs Codex out on this Mac, for the Codex CLI and app too")
                    }
                    Spacer()
                }
            }

            if let message = state.codexAuthMessage {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                Text("Codex CLI: \(state.codexCLIPath ?? "not found")")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose…") { chooseCLI() }
                if state.codexCLIPathIsCustom {
                    Button("Reset") { state.setCodexCLIPath(nil) }
                }
            }
            Text("Signing in runs the Codex CLI\u{2019}s own ChatGPT login, so Codex stores it as usual: in ~/.codex/auth.json, or in the macOS Keychain if Codex\u{2019}s config.toml sets cli_auth_credentials_store = \"keyring\".")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task { await state.refreshCodexAccount() }
    }

    private var statusText: String {
        switch state.codexAccount {
        case .signedIn(let email, let plan):
            let who = email ?? "Signed in"
            return plan.map { "\(who) · \($0.capitalized)" } ?? who
        case .apiKey: return "Codex uses an API key. Sign in with ChatGPT to see plan limits."
        case .signedOut: return "Not signed in"
        case .cliMissing: return "Codex CLI not found. Install it, or choose it below."
        case .unknown: return "Checking…"
        }
    }

    private var statusIsProblem: Bool {
        switch state.codexAccount {
        case .apiKey, .signedOut, .cliMissing: return true
        case .signedIn, .unknown: return false
        }
    }

    private func chooseCLI() {
        let panel = NSOpenPanel()
        panel.title = "Choose the Codex CLI"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = true
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        NSApp.activateCompat()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.setCodexCLIPath(url.path)
    }
}
