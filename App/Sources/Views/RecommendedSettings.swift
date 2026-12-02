import AgentCore
import AppKit
import SwiftUI

/// Settings → Plugins → Recommended (U9): `Recommended.all`, each added with one button. Nothing is bundled: Add writes
/// the MCP server into ~/.kurtkode/mcp.json, fetches the plugin, or runs the project setup after showing it.
struct RecommendedSection: View {
    @Environment(AppModel.self) private var app
    /// Changes after an add, so the rows read their state again; the plugin list below reloads with it.
    let changed: () -> Void
    @State private var refresh = 0
    @State private var busy: String?
    @State private var messages: [String: String] = [:]
    @State private var signInApp: Recommended?
    @State private var settingUp: Recommended?

    var body: some View {
        Section {
            ForEach(Recommended.all) { r in row(r).id("\(r.id)-\(refresh)") }
        } header: {
            Text("Recommended")
        } footer: {
            Text("A few add-ons that work well with kurtkode. None is bundled or added for you: Add puts an MCP server in your "
                 + "~/.kurtkode/mcp.json, fetches a plugin, or runs a setup in a project after showing you the command.")
                .foregroundStyle(.secondary)
        }
        .sheet(item: $signInApp) { r in
            SignInAppSheet(entry: r) { id, port in add(r, clientID: id, port: port) }
        }
        .sheet(item: $settingUp) { r in
            ProjectSetupSheet(entry: r, projects: app.mcpProjects) { done in
                if let done { messages[r.id] = done }
                refresh += 1
            }
        }
    }

    @ViewBuilder func row(_ r: Recommended) -> some View {
        let state = r.state()
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(r.title).font(.headline)
                    Text(r.kindLabel).font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(.quaternary, in: Capsule())
                }
                Text(r.summary).font(.callout).foregroundStyle(.secondary)
                Link(r.homepage, destination: URL(string: r.homepage)!).font(.caption)
                if case .added(let how) = state {
                    Label("Added: " + how, systemImage: "checkmark.circle").font(.caption).foregroundStyle(.secondary)
                }
                if let m = messages[r.id] {
                    Text(m).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if busy == r.id {
                ProgressView().controlSize(.small)
            } else {
                switch (r.kind, state) {
                case (_, .added):
                    Text("Added").foregroundStyle(.secondary)
                case (.projectSetup, _):
                    Button("Set Up in a Project…") { settingUp = r }
                case (.mcpServer, _) where r.id == "github":
                    Button("Add…") { signInApp = r }
                default:
                    Button("Add") { add(r, clientID: nil, port: nil) }
                }
            }
        }
        .disabled(busy != nil && busy != r.id)
    }

    func add(_ r: Recommended, clientID: String?, port: Int?) {
        busy = r.id
        Task {
            do {
                switch r.kind {
                case .mcpServer(let config):
                    let done = try Recommended.addServer(r.id, Recommended.withSignInApp(config, clientID: clientID, callbackPort: port))
                    for p in app.mcpProjects { await app.reloadMCP(p) }
                    messages[r.id] = done + " Next: " + r.next
                case .plugin(let source):
                    let i = try await Plugins.add(source)
                    messages[r.id] = "Added \(i.plugin.name): \(i.plugin.contents)."
                        + (i.warnings.isEmpty ? "" : " Warning: invisible characters in " + i.warnings.prefix(3).joined(separator: "; ") + ".")
                        + " Next: " + r.next
                case .projectSetup:
                    break
                }
            } catch {
                messages[r.id] = (error as? ToolFailure)?.message ?? error.localizedDescription
            }
            busy = nil
            refresh += 1
            changed()
        }
    }
}

/// GitHub's server: the OAuth app the user registered, optional (a token works too).
private struct SignInAppSheet: View {
    let entry: Recommended
    let add: (String?, Int?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var clientID = ""
    @State private var port = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add \(entry.title)").font(.headline)
            Text("GitHub doesn't let apps register themselves. To sign in with OAuth, register an OAuth app at "
                 + "github.com/settings/developers with the callback http://127.0.0.1:PORT/callback, and give its client id and "
                 + "port here. Or leave them empty and use a personal access token with Settings → MCP → Set Token….")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Client id (optional)", text: $clientID)
            TextField("Callback port (optional)", text: $port)
            if !port.isEmpty, Int(port).map({ !(1...65535).contains($0) }) ?? true {
                Text("The port is a number from 1 to 65535.").font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    add(clientID.isEmpty ? nil : clientID, Int(port))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!port.isEmpty && (Int(port).map { !(1...65535).contains($0) } ?? true))
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

/// A project setup (spec-kit): the folder, the command it runs there, and its output while it runs.
private struct ProjectSetupSheet: View {
    let entry: Recommended
    let projects: [String]
    let finished: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var folder: String?
    @State private var output = ""
    @State private var running: Task<Void, Never>?
    @State private var result: String?

    private var command: [String] {
        if case .projectSetup(let c, _) = entry.kind { return c }
        return []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Set up \(entry.title) in a project").font(.headline)
            HStack {
                Picker("Project", selection: $folder) {
                    Text("Choose…").tag(String?.none)
                    ForEach(Array(Set(projects + [folder].compactMap { $0 })).sorted(), id: \.self) {
                        Text(URL(fileURLWithPath: $0).lastPathComponent).tag(Optional($0)).help($0)
                    }
                }
                Button("Choose Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK, let url = panel.url { folder = url.path }
                }
            }
            .disabled(running != nil)
            if let folder {
                Text(folder).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                if case .added(let how) = entry.state(project: URL(fileURLWithPath: folder)), result == nil {
                    Text("\(entry.title) is \(how) already.").font(.callout)
                }
            }
            Text("This runs, in that folder:").font(.callout)
            Text(Recommended.display(command)).font(.caption.monospaced()).textSelection(.enabled)
                .padding(6).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.5))
            Text("It downloads \(entry.title) and runs it as you, outside the sandbox, and it writes into the project: .specify/ "
                 + "and .claude/skills/speckit-*.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !output.isEmpty || running != nil {
                ScrollView {
                    Text(output).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 80, maxHeight: 150)
            }
            if let result { Text(result).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if running != nil { ProgressView().controlSize(.small) }
                Spacer()
                if let running {
                    Button("Stop") { running.cancel() }
                } else {
                    Button(result == nil ? "Cancel" : "Close") { finished(result); dismiss() }.keyboardShortcut(.cancelAction)
                    if result == nil { Button("Run") { run() }.keyboardShortcut(.defaultAction).disabled(folder == nil) }
                }
            }
        }
        .padding(20)
        .frame(width: 620)
        // The first open chat's project, so the usual case is one click; the folder and the command show before Run.
        .onAppear { if folder == nil { folder = projects.first } }
    }

    func run() {
        guard let folder else { return }
        output = ""
        let project = URL(fileURLWithPath: folder)
        let command = command
        running = Task {
            do {
                let r = try await Recommended.runSetup(command, in: project) { text in
                    Task { @MainActor in output += text }
                }
                if !r.ok {
                    result = "\(entry.title)'s setup failed (\(r.ending)); see its output above."
                } else if case .added = entry.state(project: project) {
                    result = "\(entry.title) is set up in \(project.lastPathComponent). Next: \(entry.next)"
                } else {
                    result = "The setup finished, but its skills aren't where kurtkode looks (.claude/skills/speckit-*)."
                }
            } catch {
                result = (error as? ToolFailure)?.message ?? error.localizedDescription
            }
            running = nil
        }
    }
}
