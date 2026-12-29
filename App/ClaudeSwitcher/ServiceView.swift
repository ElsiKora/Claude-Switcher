import AppKit
import SwiftUI
import SwitcherCore

/// Service mode: every account that needs a new sign-in, one after another in
/// a Chrome window of its own, while Claude keeps working and nothing
/// switches on its own.
struct ServiceView: View {
    @Environment(AppModel.self) private var model

    private var others: [Account] {
        model.accounts(in: .needsYou).filter { !model.needsNewSignIn($0) && model.signingIn[$0.id] == nil }
    }

    var body: some View {
        let queue = model.serviceQueue
        Form {
            Section {
                intro(queue.count)
                if let id = model.service?.current, let account = model.state.account(id) {
                    CurrentSignIn(account: account)
                }
            }
            let waiting = queue.filter { $0.id != model.service?.current }
            if !waiting.isEmpty {
                Section("To Sign In") {
                    ForEach(waiting) { account in
                        row(account) {
                            if model.signingIn[account.id] != nil {
                                ProgressView().controlSize(.small)
                            } else {
                                Button("Sign In…") { model.service == nil ? model.signIn(account) : model.signInForService(account) }
                            }
                        }
                    }
                }
            }
            if let service = model.service {
                let skipped = model.accounts.filter { service.skipped.contains($0.id) }
                if !skipped.isEmpty {
                    Section("Skipped") {
                        ForEach(skipped) { account in
                            row(account) { Button("Sign In…") { model.signInForService(account) } }
                        }
                    }
                }
                let done = service.done.compactMap(model.state.account)
                if !done.isEmpty {
                    Section("Signed In Again") {
                        ForEach(done) { account in
                            row(account) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        }
                    }
                }
            }
            if !others.isEmpty {
                Section {
                    ForEach(others) { account in
                        row(account) {
                            if account.asksForKYC {
                                Button("Verify in Chrome") { Task { await model.openInChrome(account, page: .home) } }
                                    .disabled(model.chromeApp == nil || !model.hasSignIn(account))
                            } else {
                                Button("Check Again") { Task { await model.sync(account) } }
                                    .disabled(model.isBusy || model.syncing.contains(account.id))
                            }
                        }
                    }
                } header: {
                    Text("Something Else")
                } footer: {
                    Text("A new sign-in doesn\u{2019}t help these.")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Service Mode")
    }

    private func intro(_ left: Int) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: left == 0 && model.service?.current == nil ? "checkmark.seal.fill" : "wrench.and.screwdriver.fill")
                .font(.system(size: 28))
                .foregroundStyle(left == 0 && model.service?.current == nil ? Color.green : Color.blue)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(title(left)).font(.title3.weight(.semibold))
                Text("Chrome opens a window for one account after another. Sign in there; the window closes on its own and the next one opens. Claude keeps working in its own account, and nothing switches until you press Done, for 2 hours at most.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if model.service != nil {
                Button("Done") { model.endService() }
                    .controlSize(.large)
            } else {
                Button("Start") { model.startService() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(left == 0 || model.chromeApp == nil)
                    .help(model.chromeApp == nil ? "Google Chrome isn\u{2019}t installed" : "")
            }
        }
        .padding(.vertical, 6)
    }

    private func title(_ left: Int) -> String {
        if let service = model.service {
            return left == 0
                ? String(localized: "All through: \(service.done.count) signed in")
                : String(localized: "\(service.done.count) signed in, \(left) to go")
        }
        return left == 0 ? String(localized: "Every account is signed in") : String(localized: "\(left) accounts need a new sign-in")
    }

    private func row(_ account: Account, @ViewBuilder action: () -> some View) -> some View {
        HStack(spacing: 10) {
            Avatar(account: account, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(account.displayName)
                if model.service?.done.contains(account.id) == true {
                    Text(account.email).font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    StatusLine(account: account)
                }
            }
            Spacer(minLength: 12)
            action()
        }
        .contextMenu { AccountUpkeepItems(account: account) }
    }
}

/// The account being signed in now: who to sign in as, and how far it is.
private struct CurrentSignIn: View {
    @Environment(AppModel.self) private var model
    let account: Account

    var body: some View {
        let error = model.signInErrors[account.id]
        HStack(alignment: .center, spacing: 14) {
            Avatar(account: account, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(account.displayName).font(.headline)
                if !account.email.isEmpty {
                    HStack(spacing: 6) {
                        Text(account.email).textSelection(.enabled)
                        Button("Copy Email", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(account.email, forType: .string)
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Copy the email")
                    }
                }
                HStack(spacing: 6) {
                    if model.signingIn[account.id] != nil { ProgressView().controlSize(.mini) }
                    Text(error ?? step)
                        .foregroundStyle(error == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
            }
            Spacer(minLength: 12)
            if model.signingIn[account.id] == nil {
                Button("Try Again") { model.signInForService(account) }
                    .buttonStyle(.borderedProminent)
            }
            Button("Skip") { model.skipInService() }
                .disabled(model.signingIn[account.id] == .saving)
        }
        .padding(.vertical, 6)
    }

    private var step: String {
        switch model.signingIn[account.id] {
        case .opening: String(localized: "Opening claude.ai in Chrome…")
        case .waiting: String(localized: "Sign in with this email in the Chrome window.")
        case .saving: String(localized: "Saving the new sign-in…")
        case nil: String(localized: "Not signed in yet.")
        }
    }
}
