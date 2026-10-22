import Observation
import SwiftUI

@MainActor
@Observable
final class ConfigEditorModel {
    enum Notice: Equatable {
        case error(String)
        case success(String)
        case conflict
        case validationFailed(String)
    }

    private(set) var serviceName: String?
    private(set) var files: [String] = []
    private(set) var isLocating = false
    private(set) var selectedPath: String?
    private(set) var document: ConfigDocument?
    private(set) var loadGeneration = 0
    private(set) var isSaving = false
    private(set) var lastBackup: URL?
    var text = ""
    var notice: Notice?

    var isDirty: Bool {
        guard let document else { return false }
        return text != document.content
    }

    var documentID: String { "\(selectedPath ?? "")#\(loadGeneration)" }

    func load(service: BrewService, force: Bool = false) async {
        guard force || service.name != serviceName else { return }
        serviceName = service.name
        files = []
        selectedPath = nil
        document = nil
        text = ""
        notice = nil
        lastBackup = nil
        isLocating = true
        loadGeneration += 1

        let located = await Task.detached(priority: .userInitiated) {
            ConfigLocator.locate(for: service)
        }.value
        guard serviceName == service.name else { return }
        files = located
        isLocating = false
        if let first = located.first {
            await open(first)
        }
    }

    func open(_ path: String) async {
        selectedPath = path
        lastBackup = nil
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try ConfigFileStore.load(path)
            }.value
            guard selectedPath == path else { return }
            document = loaded
            text = loaded.content
            notice = nil
        } catch {
            guard selectedPath == path else { return }
            document = nil
            text = ""
            notice = .error("Couldn't open \((path as NSString).lastPathComponent): \(error.localizedDescription)")
        }
        loadGeneration += 1
    }

    func reloadFromDisk() async {
        guard let selectedPath else { return }
        await open(selectedPath)
    }

    func discardChanges() {
        guard let document else { return }
        text = document.content
        loadGeneration += 1
    }

    func restoreLastBackup() {
        guard let lastBackup, let data = try? Data(contentsOf: lastBackup),
            let content = String(data: data, encoding: .utf8)
        else { return }
        text = content
        notice = nil
    }

    @discardableResult
    func save(force: Bool = false) async -> Bool {
        guard let document, !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        let content = text
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try ConfigFileStore.save(content, over: document, force: force)
            }.value
            self.document = result.document
            lastBackup = result.backup
            notice = .success("Saved \((document.path as NSString).lastPathComponent).")
            return true
        } catch ConfigFileError.modifiedExternally {
            notice = .conflict
            return false
        } catch {
            notice = .error("Couldn't save: \(error.localizedDescription)")
            return false
        }
    }

    func saveAndRestart(service: BrewService, manager: BrewServiceManager) async {
        guard await save() else { return }

        if let validator = ServiceCatalog.configValidator(for: service, prefix: BrewCLI.brewPrefix) {
            do {
                let result = try await ProcessRunner.run(
                    validator[0], arguments: Array(validator.dropFirst()),
                    environment: BrewCLI.environment(), timeout: .seconds(20))
                guard result.status == 0 else {
                    let output = (result.stderrString + result.stdoutString)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    notice = .validationFailed(output)
                    return
                }
            } catch {
                notice = .validationFailed(error.localizedDescription)
                return
            }
        }

        await manager.restart(service: service)
        if manager.actionFailure?.serviceName != service.name {
            notice = .success("Saved and restarted \(service.name).")
        }
    }
}

struct ConfigEditorView: View {
    let service: BrewService
    let manager: BrewServiceManager
    @Bindable var model: ConfigEditorModel
    @State private var pendingPath: String?

    var body: some View {
        VStack(spacing: 0) {
            if model.isLocating {
                ProgressView("Looking for configuration files…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.files.isEmpty {
                emptyState
            } else {
                toolbar
                Divider()
                editor
                Divider()
                statusBar
            }
        }
        .alert(
            "Discard unsaved changes?",
            isPresented: Binding(get: { pendingPath != nil }, set: { if !$0 { pendingPath = nil } })
        ) {
            Button("Discard", role: .destructive) {
                if let path = pendingPath {
                    Task { await model.open(path) }
                }
                pendingPath = nil
            }
            Button("Cancel", role: .cancel) { pendingPath = nil }
        } message: {
            Text("Your edits to \((model.selectedPath as NSString?)?.lastPathComponent ?? "this file") will be lost.")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("No Configuration Files Detected")
                .font(.headline)
            Text(
                "Checked the launchd plist arguments and \(BrewCLI.brewPrefix)/etc, but found no configuration file for \(service.name)."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 40)
            Button("Scan Again") {
                Task { await model.load(service: service, force: true) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker(
                "File",
                selection: Binding(
                    get: { model.selectedPath ?? "" },
                    set: { path in
                        guard path != model.selectedPath else { return }
                        if model.isDirty {
                            pendingPath = path
                        } else {
                            Task { await model.open(path) }
                        }
                    })
            ) {
                ForEach(model.files, id: \.self) { path in
                    Text(displayName(for: path)).tag(path)
                }
            }
            .frame(maxWidth: 320)

            if let document = model.document, !document.isWritable {
                Badge(text: "Read-only", systemImage: "lock.fill", color: .orange)
                    .help("You don't have permission to write this file.")
            }

            Spacer()

            if let path = model.selectedPath {
                Button {
                    Desktop.reveal(path)
                } label: {
                    Label("Reveal", systemImage: "folder")
                }
                .help("Reveal in Finder")

                Button {
                    Desktop.openInTextEditor(path)
                } label: {
                    Label("Open in Editor", systemImage: "square.and.pencil")
                }
                .help("Open with your default text editor")

                Menu {
                    Button("Reload from Disk") {
                        Task { await model.reloadFromDisk() }
                    }
                    Button("Rescan Configuration Files") {
                        Task { await model.load(service: service, force: true) }
                    }
                    Divider()
                    Button("Show Backups in Finder") {
                        let directory = ConfigFileStore.backupDirectory(for: model.document?.resolvedPath ?? path)
                        Desktop.open(
                            FileManager.default.fileExists(atPath: directory.path)
                                ? directory.path : ConfigFileStore.defaultBackupRoot.path)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var editor: some View {
        ZStack(alignment: .top) {
            SyntaxTextView(
                text: $model.text,
                isEditable: model.document?.isWritable ?? false,
                documentID: model.documentID,
                language: ConfigLanguage.detect(path: model.selectedPath ?? "", serviceBaseName: service.baseName))

            if let notice = model.notice {
                noticeView(notice)
                    .padding(12)
                    .frame(maxWidth: 640)
                    .shadow(radius: 6, y: 2)
            }
        }
    }

    @ViewBuilder
    private func noticeView(_ notice: ConfigEditorModel.Notice) -> some View {
        switch notice {
        case .error(let message):
            Banner(style: .error, title: message, onDismiss: { model.notice = nil })
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        case .success(let message):
            Banner(
                style: .success, title: message,
                message: model.lastBackup.map { "Previous version backed up to \($0.path)" },
                onDismiss: { model.notice = nil })
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .task(id: message) {
                try? await Task.sleep(for: .seconds(4))
                if model.notice == notice { model.notice = nil }
            }
        case .conflict:
            Banner(
                style: .warning,
                title: "This file changed on disk since you opened it.",
                message: "Reload to see the new version (your edits will be lost), or overwrite it with yours.",
                onDismiss: { model.notice = nil },
                actions: AnyView(
                    HStack {
                        Button("Reload") { Task { await model.reloadFromDisk() } }
                        Button("Overwrite") { Task { await model.save(force: true) } }
                    }
                    .controlSize(.small)))
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        case .validationFailed(let output):
            Banner(
                style: .error,
                title: "Saved, but the configuration test failed — \(service.name) was not restarted.",
                message: output,
                onDismiss: { model.notice = nil },
                actions: model.lastBackup == nil
                    ? nil
                    : AnyView(
                        Button("Load Previous Version") { model.restoreLastBackup() }
                            .controlSize(.small)))
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var statusBar: some View {
        HStack(spacing: 10) {
            if model.isDirty {
                Label("Unsaved changes", systemImage: "circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .labelStyle(.titleAndIcon)
                    .imageScale(.small)
            } else if let document = model.document {
                Text(document.resolvedPath)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
            }

            Spacer()

            if model.isSaving {
                ProgressView()
                    .controlSize(.small)
            }

            Button("Revert") {
                model.discardChanges()
            }
            .disabled(!model.isDirty || model.isSaving)

            Button("Save") {
                Task { await model.save() }
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!model.isDirty || model.isSaving)

            Button(
                ServiceCatalog.configValidator(for: service, prefix: BrewCLI.brewPrefix) == nil
                    ? "Save & Restart" : "Save, Test & Restart"
            ) {
                Task { await model.saveAndRestart(service: service, manager: manager) }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .buttonStyle(.borderedProminent)
            .disabled(!model.isDirty || model.isSaving || manager.pendingServices.contains(service.name))
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func displayName(for path: String) -> String {
        guard let root = model.files.first else { return (path as NSString).lastPathComponent }
        let rootDir = (root as NSString).deletingLastPathComponent + "/"
        if path.hasPrefix(rootDir) {
            return String(path.dropFirst(rootDir.count))
        }
        return path
    }
}
