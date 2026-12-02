import AgentCore
import AppKit
import SwiftUI

/// Settings → Plugins (U8): Claude Code plugins, installed for you under ~/.kurtkode/plugins.
struct PluginSettings: View {
    @Environment(AppModel.self) private var app
    @State private var plugins: [Plugin] = []
    @State private var source = ""
    @State private var busy = false
    @State private var message: String?
    @State private var reviewing: Plugin?
    @State private var removing: Plugin?

    var body: some View {
        Form {
            RecommendedSection(changed: reload)
            Section {
                HStack {
                    TextField("Add", text: $source, prompt: Text("A git URL, owner/repo on GitHub, or a folder"))
                        .onSubmit(add)
                    Button("Choose Folder…", action: chooseFolder).disabled(busy)
                    Button("Add", action: add).disabled(source.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                }
                if busy { ProgressView().controlSize(.small) }
                if let message { Text(message).font(.callout).textSelection(.enabled) }
            } footer: {
                Text("A plugin bundles skills, commands, agents, hooks and MCP servers in Claude Code's format, for every project. "
                     + "Nothing in it runs when it's added. Its skills, commands and agents load at once; its hooks and MCP servers, "
                     + "which run on your Mac as you outside the sandbox, only after you approve them. An update that changes them "
                     + "asks again.")
                    .foregroundStyle(.secondary)
            }
            if plugins.isEmpty {
                Text("No plugins.").foregroundStyle(.secondary)
            }
            ForEach(plugins) { p in
                Section { row(p) }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .sheet(item: $reviewing) { p in
            PluginApprovalSheet(plugin: p) {
                act { try Plugins.approve(p); return "Approved \(p.name)'s hooks and servers. They start with the next chat." }
            }
        }
        .confirmationDialog("Remove \(removing?.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button("Remove", role: .destructive) {
                if let p = removing { act { try Plugins.remove(p.name); return "Removed \(p.name) and its data." } }
            }
        } message: {
            Text("Its files and its data folder are deleted.")
        }
    }

    @ViewBuilder func row(_ p: Plugin) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(p.name + (p.version.map { " " + $0 } ?? "")).font(.headline)
                if !p.description.isEmpty { Text(p.description).font(.callout).foregroundStyle(.secondary) }
                Text(p.contents).font(.caption).foregroundStyle(.secondary)
                if p.record.enabled, p.needsApproval {
                    Label(p.isApproved ? "Hooks and servers approved" : "Hooks and servers wait for your approval",
                          systemImage: p.isApproved ? "checkmark.shield" : "exclamationmark.shield")
                        .font(.caption).foregroundStyle(p.isApproved ? Color.secondary : Color.orange)
                }
                ForEach(p.problems, id: \.self) { Text($0).font(.caption).foregroundStyle(.red) }
                if !Plugins.invisibleCharacters(in: p.root).isEmpty {
                    Label("Invisible characters in its files: kurtkode plugin info \(p.name) lists them", systemImage: "eye.slash")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            Toggle("On", isOn: Binding(get: { p.record.enabled }, set: { on in act { try Plugins.setEnabled(p.name, on); return nil } }))
                .toggleStyle(.switch).labelsHidden()
        }
        HStack {
            if p.needsApproval {
                Button(p.isApproved ? "Show Hooks and Servers…" : "Review and Approve…") { reviewing = p }
            }
            Button("Update") {
                run { let (i, changed) = try await Plugins.update(p.name)
                      return "\(p.name): " + (changed ? "updated" : "no new commit") + (i.approvalNeeded ? "; its hooks or servers changed: review them." : ".") }
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([p.root]) }
            Spacer()
            Button("Remove…", role: .destructive) { removing = p }
        }
        .disabled(busy)
    }

    func reload() { plugins = Plugins.installed() }

    func act(_ body: () throws -> String?) {
        do { if let m = try body() { message = m } } catch { message = (error as? ToolFailure)?.message ?? error.localizedDescription }
        reload()
    }

    func run(_ body: @escaping () async throws -> String) {
        busy = true
        Task {
            do { message = try await body() } catch { message = (error as? ToolFailure)?.message ?? error.localizedDescription }
            busy = false
            reload()
        }
    }

    func add() {
        let s = source.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, !busy else { return }
        run {
            let i = try await Plugins.add(s)
            source = ""
            var text = "Added \(i.plugin.name): \(i.plugin.contents)."
            if !i.warnings.isEmpty { text += " Warning: invisible characters in " + i.warnings.prefix(3).joined(separator: "; ") }
            if i.approvalNeeded { text += " Its hooks and servers wait for your approval." }
            return text
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url { source = url.path }
    }
}

/// What a plugin's approval covers: every hook command and MCP server, as they'd run.
struct PluginApprovalSheet: View {
    let plugin: Plugin
    let approve: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(plugin.name)'s hooks and MCP servers").font(.headline)
            Text("These run on your Mac as you, outside the sandbox, while kurtkode works. Approve them only if you trust "
                 + "the plugin and its source (\(plugin.record.source)).")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                Text(plugin.approvalLines.joined(separator: "\n"))
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 320)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if !plugin.isApproved {
                    Button("Approve") { approve(); dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}
