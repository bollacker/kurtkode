import AgentCore
import AppKit
import SwiftUI

/// Sign in with ChatGPT in the app (CACHING_PLAN.md 3.4): the endpoint's panel in Settings → Endpoints, with OpenAI's
/// wording ("Continue with ChatGPT", "Manage usage") and the one-time notice its guidelines ask for.
extension AppModel {
    /// Signs in (or again) through the browser and keeps the credentials; adds the "ChatGPT" endpoint the first time.
    /// Returns the endpoint and whether this was the first sign-in with plan use (for the one-time notice).
    func signInWithChatGPT() async throws -> (Endpoint, firstUse: Bool) {
        let existing = endpoints.first { $0.kind == .chatgpt }
        let e = existing ?? Endpoint(name: "ChatGPT", kind: .chatgpt, baseURL: ChatGPTPlan.baseURL)
        let store = ChatGPTPlan.defaultStore
        let previous = store.load(e.id.uuidString)
        let support = endpointStore.fileURL.deletingLastPathComponent()
        let c = try await ChatGPTPlan.signIn(hostID: ChatGPTPlan.hostID(in: support), previous: previous) { url in
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
        }
        try store.save(c, account: e.id.uuidString)
        if existing == nil {
            endpoints.append(e)
            saveEndpoints()
        }
        await refreshModels(e.id)
        return (e, c.usesPlan && previous?.usesPlan != true)
    }
}

struct ChatGPTPlanPanel: View {
    @Environment(AppModel.self) private var app
    let endpoint: Endpoint
    @State private var credentials: ChatGPTPlan.Credentials?
    @State private var working = false
    @State private var message: String?
    @State private var firstUse = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Account", value: credentials.flatMap { $0.accessToken.isEmpty ? nil : ($0.email ?? "signed in") } ?? "not signed in")
                LabeledContent("Plan use", value: planUse)
                if let c = credentials, !c.accessToken.isEmpty {
                    LabeledContent("Client", value: c.clientID).textSelection(.enabled)
                }
            } header: {
                Text("ChatGPT plan")
            } footer: {
                Text("Requests on this endpoint use your ChatGPT plan (Go, Plus or Pro) instead of an API key, and count toward "
                     + "its Codex usage; Plus shares a five-hour limit with ChatGPT and Codex. kurtkode records them at $0, "
                     + "with what OpenAI's API would have charged beside it. When the plan's limit is reached, a run goes on "
                     + "with the pool's next main model, at its price.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button(credentials?.usesPlan == true ? "Sign In Again" : "Continue with ChatGPT") { signIn() }
                        .disabled(working)
                    if credentials?.accessToken.isEmpty == false {
                        Button("Sign Out") { signOut() }.disabled(working)
                    }
                    Spacer()
                    Link("Manage usage", destination: ChatGPTPlan.manageUsageURL)
                }
                if working { ProgressView("Waiting for the browser…").controlSize(.small) }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .onAppear { credentials = ChatGPTPlan.defaultStore.load(endpoint.id.uuidString) }
        .alert("You're using your ChatGPT plan", isPresented: $firstUse) {
            Button("Got it") {}
        } message: {
            Text("Eligible requests in kurtkode use your ChatGPT plan. Manage usage in your ChatGPT settings.")
        }
    }

    private var planUse: String {
        guard let c = credentials, !c.accessToken.isEmpty else { return "off" }
        return c.usesPlan ? "allowed" : "not allowed (sign in again and allow it)"
    }

    private func signIn() {
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                let (e, first) = try await app.signInWithChatGPT()
                credentials = ChatGPTPlan.defaultStore.load(e.id.uuidString)
                message = credentials?.usesPlan == true ? "Signed in. Pick a model on \(e.name) to use your plan."
                    : "Signed in without plan use: kurtkode won't send requests through it."
                firstUse = first
            } catch {
                message = "Not signed in: \(error.localizedDescription)"
            }
        }
    }

    private func signOut() {
        working = true
        Task {
            defer { working = false }
            message = await ChatGPTPlan.signOut(account: endpoint.id.uuidString, store: ChatGPTPlan.defaultStore) ?? "Signed out."
            credentials = ChatGPTPlan.defaultStore.load(endpoint.id.uuidString)
        }
    }
}

/// "Using ChatGPT plan · Manage usage", by the model picker when the chat's model is on the plan.
struct ChatGPTPlanBadge: View {
    var body: some View {
        HStack(spacing: 4) {
            Text("Using ChatGPT plan").font(.caption).foregroundStyle(.secondary)
            Link("Manage usage", destination: ChatGPTPlan.manageUsageURL).font(.caption)
        }
    }
}
