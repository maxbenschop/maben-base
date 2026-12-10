import AppKit
import BaseCore
import SwiftUI

/// The saved connections, and the editor for one.
@MainActor
final class ConnectionList: ObservableObject {
    @Published var connections: [ConnectionConfig]
    @Published var selected: UUID?
    @Published var draft = ConnectionConfig()
    @Published var password = ""
    @Published var sshSecret = ""
    @Published var certificatePassword = ""
    /// Secrets that are saved for the selected connection but for another server: shown as a note, not used.
    @Published var withheld: Set<SecretSlot> = []
    /// A new connection's TLS mode follows its host (Verify for a server out on the internet, Prefer nearby)
    /// until you choose one yourself. A saved connection keeps the mode it has.
    var tlsChosen = true
    var secrets: Secrets { Secrets(password: password, ssh: sshSecret, certificate: certificatePassword) }
    @Published var filter = ""
    /// The groups that are closed in the list, by `ConnectionConfig.groupKey`.
    @Published var collapsed: Set<String> = [] {
        didSet { if persist, collapsed != oldValue { store.save(collapsedGroups: collapsed) } }
    }
    @Published var busy: String?
    @Published var testResult: (ok: Bool, text: String)?
    let store: Store
    /// Demo mode keeps everything in memory.
    let persist: Bool

    init(store: Store, persist: Bool = true, initial: [ConnectionConfig]? = nil) {
        self.store = store
        self.persist = persist
        // Passwords saved by an older version get tied to the server they are for, before anything reads them.
        if persist { store.adoptSavedPasswords() }
        connections = initial ?? store.connections()
        if persist { collapsed = store.collapsedGroups() }
        if let first = connections.first { select(first.id) }
    }

    func select(_ id: UUID?) {
        selected = id
        testResult = nil
        if let id, let c = connections.first(where: { $0.id == id }) {
            draft = c
            tlsChosen = true
            let s = persist ? Secrets.load(c) : Secrets()
            password = s.password ?? ""
            sshSecret = s.ssh ?? ""
            certificatePassword = s.certificate ?? ""
            withheld = s.withheld
        }
    }

    func newConnection(kind: DatabaseKind = .postgres, group: String = "") {
        var c = ConnectionConfig()
        c.kind = kind
        c.group = group
        c.port = kind.defaultPort
        c.user = kind == .postgres ? NSUserName() : kind == .mysql ? "root" : ""
        c.tls = ConnectionConfig.defaultTLS(kind: kind, host: c.host)
        draft = c
        tlsChosen = false
        password = ""
        sshSecret = ""
        certificatePassword = ""
        withheld = []
        selected = nil
        testResult = nil
    }

    var isNew: Bool { !connections.contains { $0.id == draft.id } }

    /// Call when the host or the engine of the draft changed.
    func followHostWithTLS() {
        if isNew && !tlsChosen { draft.tls = ConnectionConfig.defaultTLS(kind: draft.kind, host: draft.host) }
    }

    /// The list as it is shown: groups, the groups inside them, and their connections.
    var rows: [ConnectionTree.Row] { ConnectionTree.rows(connections, filter: filter, collapsed: collapsed) }

    /// Every group there is, for the Move to menu.
    var groups: [[String]] { ConnectionTree.groups(connections) }

    func toggle(_ group: ConnectionTree.Group) {
        if collapsed.contains(group.key) { collapsed.remove(group.key) } else { collapsed.insert(group.key) }
    }

    /// Opens a group and the groups it is inside, so that what was just put there can be seen.
    private func reveal(_ path: [String]) {
        collapsed.subtract(path.indices.map { ConnectionConfig.groupKey(Array(path.prefix($0 + 1))) })
    }

    /// Puts a saved connection in another group ("" for none). The group is made if it isn't there yet.
    func move(_ id: UUID, to group: String) {
        let group = ConnectionConfig.tidyGroup(group)
        guard let i = connections.firstIndex(where: { $0.id == id }), connections[i].group != group else { return }
        connections[i].group = group
        connections[i].modified = Date()
        // The editor may hold changes that aren't saved yet: only its group follows.
        if draft.id == id { draft.group = group; draft.modified = connections[i].modified }
        reveal(connections[i].groupPath)
        persistAll()
    }

    /// Renames a group, or moves it when the new name has a slash: "Acme" to "Clients/Acme" puts Acme, and
    /// everything in it, inside Clients.
    func renameGroup(_ path: [String], to name: String) {
        let to = ConnectionConfig.groupPath(ConnectionConfig.tidyGroup(name))
        guard !path.isEmpty, !to.isEmpty, to != path else { return }
        let now = Date()
        for i in connections.indices {
            guard let group = ConnectionTree.moved(connections[i].group, from: path, to: to) else { continue }
            connections[i].group = group
            connections[i].modified = now
            if draft.id == connections[i].id { draft.modified = now }
        }
        if let group = ConnectionTree.moved(draft.group, from: path, to: to) { draft.group = group }
        // Groups that were closed stay closed under the new name.
        let old = ConnectionConfig.groupKey(path), new = ConnectionConfig.groupKey(to)
        collapsed = Set(collapsed.map { $0 == old ? new : $0.hasPrefix(old + "/") ? new + $0.dropFirst(old.count) : $0 })
        reveal(Array(to.dropLast()))
        persistAll()
    }

    func save() {
        // A pasted value can carry a line break or another control character; no field needs one.
        draft.stripControlCharacters()
        draft.group = ConnectionConfig.tidyGroup(draft.group)
        if draft.name.trimmingCharacters(in: .whitespaces).isEmpty { draft.name = draft.displayName }
        if connections.first(where: { $0.id == draft.id }) != draft { draft.modified = Date() }
        if let i = connections.firstIndex(where: { $0.id == draft.id }) { connections[i] = draft } else { connections.append(draft) }
        selected = draft.id
        reveal(draft.groupPath)
        // Saved for what the connection points at now: this is the one place a password moves to a new host.
        if persist { secrets.save(draft) }
        withheld = []
        persistAll()
    }

    func delete(_ id: UUID) {
        connections.removeAll { $0.id == id }
        if persist {
            store.forget(connection: id)
            var deleted = ConnectionSync.deletedLocally
            deleted[id] = Date()
            ConnectionSync.deletedLocally = deleted
        }
        persistAll()
        if let first = connections.first { select(first.id) } else { newConnection() }
    }

    func duplicate(_ id: UUID) {
        guard var c = connections.first(where: { $0.id == id }) else { return }
        let s = persist ? Secrets.load(c) : Secrets()
        c.id = UUID()
        c.name += " copy"
        c.modified = Date()
        connections.append(c)
        if persist { s.save(c) }
        persistAll()
        select(c.id)
    }

    func test() {
        let config = draft, secrets = secrets
        busy = "Testing…"
        testResult = nil
        Task {
            do {
                let session = try await Session.open(config, secrets: secrets)
                let version = session.serverVersion
                session.close()
                testResult = (true, "Connected · \(config.kind.shortTitle) \(version.split(separator: " ").first ?? "")")
            } catch {
                testResult = (false, error.localizedDescription)
            }
            busy = nil
        }
    }

    func connect(window: NSWindow?) {
        save()
        let config = draft, secrets = secrets
        busy = "Connecting…"
        testResult = nil
        Task {
            do {
                let session = try await Session.open(config, secrets: secrets)
                busy = nil
                WorkspaceWindowController(session: session, store: store).show()
                ConnectionsWindowController.shared.close()
            } catch {
                busy = nil
                testResult = (false, error.localizedDescription)
            }
        }
    }
}

@MainActor
final class ConnectionsWindowController: NSWindowController, NSWindowDelegate {
    /// --demo puts its own list here. Until it has, the list is empty, so a demo never reads your saved
    /// connections or asks the Keychain for their passwords.
    static var shared = ConnectionsWindowController(list: CommandLine.arguments.contains("--demo")
        ? ConnectionList(store: Store(), persist: false, initial: [])
        : ConnectionList(store: Store()))
    let list: ConnectionList

    init(list: ConnectionList) {
        self.list = list
        let window = makeMabenWindow(size: NSSize(width: 900, height: 600), autosave: "MabenBaseConnections")
        window.minSize = NSSize(width: 760, height: 520)
        window.title = "Maben Base"
        super.init(window: window)
        window.delegate = self
        window.setContent(ConnectionsView(list: list, window: { [weak window] in window }), size: NSSize(width: 900, height: 600),
                          autosave: "MabenBaseConnections")
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func newConnection(_ sender: Any?) { list.newConnection() }
}

struct ConnectionsView: View {
    @ObservedObject var list: ConnectionList
    let window: () -> NSWindow?

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 280).background(MB.sidebar)
            Hairline(vertical: true)
            ConnectionEditor(list: list, window: window).frame(maxWidth: .infinity)
        }
        .background(MB.bg)
        .tint(MB.accent)
        .ignoresSafeArea()
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                MBWordmark(size: 15)
                Spacer()
            }
            .padding(.leading, 84).padding(.trailing, 14)
            .frame(height: 52)
            Hairline()
            MBSearchField(placeholder: "Search connections", text: $list.filter).padding(10)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(list.rows) { row in
                        switch row {
                        case .group(let group):
                            GroupRow(group: group) { list.toggle(group) }
                                .contextMenu {
                                    Button("New connection in \(group.name)") { list.newConnection(group: group.path.joined(separator: "/")) }
                                    Button("Rename or move…") { rename(group) }
                                }
                        case .connection(let c, let depth):
                            ConnectionRow(config: c, selected: list.selected == c.id)
                                // Inside a first group nothing steps in, as before; each group inside one does.
                                .padding(.leading, GroupRow.step * CGFloat(max(depth - 1, 0)))
                                .onTapGesture(count: 2) { list.select(c.id); list.connect(window: window()) }
                                .onTapGesture { list.select(c.id) }
                                .contextMenu {
                                    Button("Connect") { list.select(c.id); list.connect(window: window()) }
                                    Button("Duplicate") { list.duplicate(c.id) }
                                    Menu("Move to") {
                                        Button("No group") { list.move(c.id, to: "") }.disabled(c.groupPath.isEmpty)
                                        ForEach(list.groups, id: \.self) { path in
                                            Button(path.joined(separator: "/")) { list.move(c.id, to: path.joined(separator: "/")) }
                                                .disabled(ConnectionConfig.groupKey(path) == ConnectionConfig.groupKey(c.groupPath))
                                        }
                                        Divider()
                                        Button("New group…") { moveToNewGroup(c) }
                                    }
                                    Button("Export…") { list.exportConnections([c.id]) }
                                    Divider()
                                    Button("Delete…") {
                                        Task {
                                            if await confirm("Delete \(c.displayName)?", detail: "The connection, its saved password, history and saved queries are removed. The database itself isn't touched.",
                                                             button: "Delete", window: window()) { list.delete(c.id) }
                                        }
                                    }
                                }
                        }
                    }
                    if list.connections.isEmpty {
                        Text("No connections yet").font(.system(size: 12)).foregroundStyle(MB.dim).padding(16)
                    }
                }
                .padding(.vertical, 4)
            }
            Hairline()
            HStack {
                Menu {
                    ForEach(DatabaseKind.allCases, id: \.self) { k in Button(k.title) { list.newConnection(kind: k) } }
                    Divider()
                    Button("Import connections…") { list.importConnections() }
                    Button("Import from URLs…") { list.importURLs() }
                    Button("Export connections…") { list.exportConnections() }
                } label: {
                    Label("New connection", systemImage: "plus")
                } primaryAction: {
                    list.newConnection()
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer()
            }
            .padding(.horizontal, 14).frame(height: 44)
        }
    }

    private func rename(_ group: ConnectionTree.Group) {
        let path = group.path.joined(separator: "/")
        guard let name = ask("Rename \(group.name)", detail: "A slash puts it inside another group: Clients/\(group.name) moves it, and everything in it, into Clients.",
                             placeholder: "Group", value: path, button: "Rename") else { return }
        list.renameGroup(group.path, to: name)
    }

    private func moveToNewGroup(_ c: ConnectionConfig) {
        // Starting from the group it is in, so a group inside it only needs a name.
        guard let name = ask("Move \(c.displayName) to a new group", detail: "A slash makes a group inside another: Clients/Acme is Acme inside Clients.",
                             placeholder: "Group", value: c.group.isEmpty ? "" : c.group + "/", button: "Move") else { return }
        list.move(c.id, to: name)
    }
}

/// A group's header in the connections list: click to open or close it.
struct GroupRow: View {
    /// How far a group inside another steps in.
    static let step: CGFloat = 14
    let group: ConnectionTree.Group
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(group.open ? 90 : 0))
                Text(group.name.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.4).lineLimit(1)
                Text("\(group.count)").font(.system(size: 10.5)).foregroundStyle(MB.dim.opacity(0.7))
                Spacer(minLength: 0)
            }
            .foregroundStyle(MB.dim)
            .padding(.leading, 16 + Self.step * CGFloat(group.depth)).padding(.trailing, 12)
            .frame(height: 28).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, group.depth == 0 ? 6 : 0)
        .accessibilityLabel("\(group.name), group, \(group.count) connection\(group.count == 1 ? "" : "s")")
        .accessibilityValue(group.open ? "open" : "closed")
    }
}

struct ConnectionRow: View {
    let config: ConnectionConfig
    let selected: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7).fill(MB.wash(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(MB.line))
                Image(systemName: config.kind.symbol).font(.system(size: 12)).foregroundStyle(MB.muted)
            }
            .frame(width: 30, height: 30)
            .overlay(alignment: .bottomTrailing) {
                Circle().fill(config.environment.color).frame(width: 8, height: 8)
                    .overlay(Circle().strokeBorder(MB.sidebar, lineWidth: 1.5)).offset(x: 2, y: 2)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(config.displayName).font(.system(size: 13, weight: .medium)).foregroundStyle(MB.text).lineLimit(1)
                Text(config.summary).font(.system(size: 11)).foregroundStyle(MB.dim).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(selected ? MB.selected : hovering ? MB.hover : .clear))
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

struct ConnectionEditor: View {
    @ObservedObject var list: ConnectionList
    let window: () -> NSWindow?
    @State private var url = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(list.isNew ? "New connection" : list.draft.displayName)
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(MB.text).lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 24).frame(height: 52)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    row("Type") {
                        Picker("", selection: kindBinding) {
                            ForEach(DatabaseKind.allCases, id: \.self) { k in Label(k.title, systemImage: k.symbol).tag(k) }
                        }
                        .labelsHidden().frame(width: 240)
                    }
                    row("Name") { MBField(placeholder: list.draft.displayName, text: $list.draft.name) }
                    row("Tag") {
                        MBSegmented(options: ConnectionConfig.Environment.allCases, selection: Binding(get: { list.draft.environment }, set: { e in
                            // Tagging a connection production makes it ask before writes, unless you chose something stricter.
                            if e == .production && list.draft.safeMode == .off { list.draft.safeMode = .confirmWrites }
                            list.draft.environment = e
                        }),
                                    label: { $0.title }, tint: { $0.color })
                    }
                    row("Group") { MBField(placeholder: "Optional, e.g. Clients, or Clients/Acme for a group inside it", text: $list.draft.group) }
                    Hairline()
                    if list.draft.kind.isFile {
                        row("File") {
                            HStack(spacing: 8) {
                                MBField(placeholder: list.draft.kind == .duckdb ? "~/data.duckdb, or empty for in-memory" : "~/path/to/database.sqlite",
                                        text: $list.draft.filePath, mono: true)
                                Button("Choose…") { chooseFile() }.buttonStyle(.mbQuiet)
                            }
                        }
                        if list.draft.kind == .duckdb { toolRow("duckdb", install: "brew install duckdb") }
                    } else if list.draft.kind.isCloudAPI {
                        cloudFields
                    } else {
                        row("URL") {
                            HStack(spacing: 8) {
                                MBField(placeholder: "Paste postgres://user:pass@host:5432/db to fill in", text: $url, mono: true)
                                    .onSubmit(applyURL)
                                Button("Fill in") { applyURL() }.buttonStyle(.mbQuiet).disabled(url.isEmpty)
                            }
                        }
                        row(list.draft.kind == .libsql ? "URL" : "Host") {
                            HStack(spacing: 8) {
                                MBField(placeholder: hostPlaceholder, text: hostBinding, mono: true)
                                Text("Port").font(.system(size: 12)).foregroundStyle(MB.dim)
                                MBField(placeholder: "\(list.draft.kind.defaultPort)", text: portBinding, mono: true).frame(width: 80)
                            }
                        }
                        if list.draft.kind != .libsql {
                            row("User") { MBField(placeholder: list.draft.kind == .redis ? "Optional (ACL user)" : "user", text: $list.draft.user, mono: true) }
                        }
                        row(list.draft.kind == .libsql ? "Token" : "Password") {
                            MBField(placeholder: list.draft.kind == .libsql ? "Auth token (empty for a local sqld); stored in your Keychain" : "Stored in your Keychain",
                                    text: $list.password, secure: true)
                        }
                        withheldNote(.password)
                        if list.draft.kind != .libsql {
                            row(databaseLabel) { MBField(placeholder: databasePlaceholder, text: $list.draft.database, mono: true) }
                        }
                        if list.draft.kind == .oracle { toolRow("sqlplus", install: "Oracle Instant Client (Basic and SQL*Plus)") }
                        if list.draft.kind == .mongodb {
                            row("Auth source") { MBField(placeholder: "admin", text: option("authSource"), mono: true) }
                            row("") {
                                Toggle("mongodb+srv (look the servers up in DNS, as Atlas does)", isOn: flag("srv")).toggleStyle(.checkbox)
                                    .font(.system(size: 12.5)).foregroundStyle(MB.text)
                            }
                        }
                        if list.draft.kind == .sqlserver {
                            row("") {
                                Toggle("Strict encryption (TDS 8: TLS from the start, SQL Server 2022 / Azure SQL)", isOn: flag("strict")).toggleStyle(.checkbox)
                                    .font(.system(size: 12.5)).foregroundStyle(MB.text)
                            }
                        }
                        row("TLS") {
                            VStack(alignment: .leading, spacing: 6) {
                                MBSegmented(options: ConnectionConfig.TLS.allCases, selection: tlsBinding) { $0.title }
                                Text(list.draft.tls.help(for: list.draft.kind)).font(.system(size: 11.5))
                                    .foregroundStyle(list.draft.tls == .off && !HostScope.isLocal(list.draft.host) ? MB.orange : MB.dim)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if list.draft.tls != .off {
                            row("CA file") {
                                HStack(spacing: 8) {
                                    MBField(placeholder: "Optional: your own CA certificate (.pem, .crt)", text: $list.draft.caFile, mono: true)
                                    Button("Choose…") { choose(\.caFile, message: "Choose the CA certificate") }.buttonStyle(.mbQuiet)
                                }
                            }
                            row("Client cert") {
                                HStack(spacing: 8) {
                                    MBField(placeholder: "Optional: certificate and key as .p12", text: $list.draft.clientCertFile, mono: true)
                                    Button("Choose…") { choose(\.clientCertFile, message: "Choose the client certificate (.p12)") }.buttonStyle(.mbQuiet)
                                }
                            }
                            if !list.draft.clientCertFile.isEmpty {
                                row(".p12 password") { MBField(placeholder: "Stored in your Keychain", text: $list.certificatePassword, secure: true) }
                                withheldNote(.certificate)
                            }
                        }
                        Hairline()
                        row("SSH") {
                            Toggle("Connect through an SSH tunnel", isOn: $list.draft.sshEnabled).toggleStyle(.checkbox)
                                .font(.system(size: 12.5)).foregroundStyle(MB.text)
                        }
                        if list.draft.sshEnabled {
                            row("SSH host") {
                                HStack(spacing: 8) {
                                    MBField(placeholder: "server or ~/.ssh/config alias", text: $list.draft.sshHost, mono: true)
                                    Text("Port").font(.system(size: 12)).foregroundStyle(MB.dim)
                                    MBField(placeholder: "22", text: sshPortBinding, mono: true).frame(width: 64)
                                }
                            }
                            row("SSH user") { MBField(placeholder: "Optional, from ~/.ssh/config", text: $list.draft.sshUser, mono: true) }
                            row("Sign in with") {
                                MBSegmented(options: [false, true], selection: $list.draft.sshUsePassword) { $0 ? "Password" : "Key or agent" }
                            }
                            if list.draft.sshUsePassword {
                                row("SSH password") { MBField(placeholder: "Stored in your Keychain", text: $list.sshSecret, secure: true) }
                            } else {
                                row("Key file") {
                                    HStack(spacing: 8) {
                                        MBField(placeholder: "Optional; your ssh agent is used otherwise", text: $list.draft.sshKeyPath, mono: true)
                                        Button("Choose…") { chooseKey() }.buttonStyle(.mbQuiet)
                                    }
                                }
                                row("Passphrase") { MBField(placeholder: "Only if the key has one; stored in your Keychain", text: $list.sshSecret, secure: true) }
                            }
                            withheldNote(.ssh)
                            row("") {
                                Text("Host and port above are as seen from the SSH server, often 127.0.0.1. Your ~/.ssh/config, agent and known hosts are used as in Terminal.")
                                    .font(.system(size: 11.5)).foregroundStyle(MB.dim).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    Hairline()
                    row("Safe mode") {
                        Picker("", selection: $list.draft.safeMode) {
                            ForEach(ConnectionConfig.SafeMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .labelsHidden().frame(width: 240)
                    }
                    row("") {
                        Text(safeModeHelp).font(.system(size: 11.5)).foregroundStyle(list.draft.safeMode == .off ? MB.dim : MB.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(24)
                .frame(maxWidth: 640, alignment: .leading)
            }
            Hairline()
            footer
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let busy = list.busy {
                ProgressView().controlSize(.small).scaleEffect(0.8)
                Text(busy).font(.system(size: 12)).foregroundStyle(MB.muted)
            } else if let r = list.testResult {
                Image(systemName: r.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(r.ok ? MB.green : MB.red).font(.system(size: 12))
                Text(r.text).font(.system(size: 12)).foregroundStyle(r.ok ? MB.muted : MB.red).lineLimit(3)
                    .textSelection(.enabled).help(r.text)
            }
            Spacer()
            Button("Test") { list.test() }.buttonStyle(.mbQuiet).disabled(list.busy != nil)
            Button("Save") { list.save() }.buttonStyle(.mbQuiet).disabled(list.busy != nil)
            Button("Connect") { list.connect(window: window()) }.buttonStyle(.mbPrimary).disabled(list.busy != nil)
                .keyboardShortcut(.return, modifiers: .command)
        }
        .padding(.horizontal, 20).frame(height: 54)
        .background(MB.bar)
    }

    private var hostPlaceholder: String {
        switch list.draft.kind {
        case .libsql: "https://your-db.turso.io, or 127.0.0.1"
        case .mongodb: "127.0.0.1, or a,b,c for a replica set"
        default: "127.0.0.1, or a socket like /tmp"
        }
    }

    private var databaseLabel: String {
        switch list.draft.kind {
        case .redis: "DB number"
        case .cassandra: "Keyspace"
        case .oracle: "Service"
        default: "Database"
        }
    }

    private var databasePlaceholder: String {
        switch list.draft.kind {
        case .postgres: "Defaults to the user name"
        case .redis: "0"
        case .oracle: "FREEPDB1, ORCLPDB1, …"
        case .sqlserver: "master"
        case .clickhouse: "default"
        case .mongodb: "test"
        default: "Optional"
        }
    }

    private func option(_ key: String) -> Binding<String> {
        Binding(get: { list.draft.options[key] ?? "" }, set: { list.draft.options[key] = $0.isEmpty ? nil : $0 })
    }

    private func flag(_ key: String) -> Binding<Bool> {
        Binding(get: { list.draft.options[key] == "1" }, set: { list.draft.options[key] = $0 ? "1" : nil })
    }

    @ViewBuilder private func toolRow(_ name: String, install: String) -> some View {
        row("Tool") {
            VStack(alignment: .leading, spacing: 4) {
                MBField(placeholder: ToolFinder.find(name, configured: nil).map { "Found: \(($0 as NSString).abbreviatingWithTildeInPath)" } ?? "Path to \(name)",
                        text: $list.draft.localToolPath, mono: true)
                Text(ToolFinder.find(name, configured: list.draft.localToolPath) == nil ? "\(name) isn't installed. Install \(install)." :
                        "Maben Base runs your \(name) to talk to the database. This path stays on this Mac: it isn't synced or exported.")
                    .font(.system(size: 11.5)).foregroundStyle(ToolFinder.find(name, configured: list.draft.localToolPath) == nil ? MB.orange : MB.dim)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// BigQuery, Snowflake and D1: reached over HTTPS with their own sign-in.
    @ViewBuilder private var cloudFields: some View {
        switch list.draft.kind {
        case .bigquery:
            row("Project ID") { MBField(placeholder: "my-project-123", text: $list.draft.host, mono: true) }
            row("Dataset") { MBField(placeholder: "Optional default dataset", text: $list.draft.database, mono: true) }
            row("Key file") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        MBField(placeholder: "Service account key (.json); empty uses your gcloud login", text: $list.draft.filePath, mono: true)
                        Button("Choose…") { choose(\.filePath, message: "Choose the service account key (.json)") }.buttonStyle(.mbQuiet)
                    }
                }
            }
            row("Endpoint") { MBField(placeholder: "Optional, for an emulator: http://127.0.0.1:9050", text: option("endpoint"), mono: true) }
        case .snowflake:
            row("Account") { MBField(placeholder: "orgname-accountname, or xy12345.eu-west-1", text: $list.draft.host, mono: true) }
            row("User") { MBField(placeholder: "user", text: $list.draft.user, mono: true) }
            row("Token") { MBField(placeholder: "Programmatic access token; stored in your Keychain", text: $list.password, secure: true) }
            withheldNote(.password)
            row("Key file") {
                HStack(spacing: 8) {
                    MBField(placeholder: "Or: key-pair sign-in with an unencrypted .p8 key", text: $list.draft.filePath, mono: true)
                    Button("Choose…") { choose(\.filePath, message: "Choose the private key (.p8)") }.buttonStyle(.mbQuiet)
                }
            }
            row("Database") { MBField(placeholder: "Optional", text: $list.draft.database, mono: true) }
            row("Warehouse") { MBField(placeholder: "Optional", text: option("warehouse"), mono: true) }
            row("Role") { MBField(placeholder: "Optional", text: option("role"), mono: true) }
        default:
            row("Account ID") { MBField(placeholder: "Cloudflare account ID", text: $list.draft.host, mono: true) }
            row("Database ID") { MBField(placeholder: "The D1 database's UUID", text: $list.draft.database, mono: true) }
            row("API token") { MBField(placeholder: "A token with D1 edit permission; stored in your Keychain", text: $list.password, secure: true) }
            withheldNote(.password)
        }
    }

    private var safeModeHelp: String {
        switch list.draft.safeMode {
        case .off: "Queries and edits run right away."
        case .confirmWrites: "Asks before saving edits, changing structure, or running statements that change data."
        case .confirmAll: "Asks before every query you run, and before saving edits."
        case .authenticate: "Asks for Touch ID or your Mac password before anything that changes data."
        case .readOnly: "Never writes: editing is off and statements that change data don't run."
        }
    }

    private func choose(_ field: WritableKeyPath<ConnectionConfig, String>, message: String) {
        let panel = NSOpenPanel()
        panel.message = message
        panel.showsHiddenFiles = true
        guard let w = window() else { return }
        panel.beginSheetModal(for: w) { r in
            guard r == .OK, let url = panel.url else { return }
            list.draft[keyPath: field] = (url.path as NSString).abbreviatingWithTildeInPath
        }
    }

    /// Shown under a secret's field when one is saved for this connection but for another server or user
    /// (the connection changed in a file or through sync): it isn't used until it is typed again here.
    @ViewBuilder private func withheldNote(_ slot: SecretSlot) -> some View {
        if list.withheld.contains(slot) {
            row("") {
                Text("The one saved on this Mac is for a different server or user, so it isn't used. Type it again to save it for this one.")
                    .font(.system(size: 11.5)).foregroundStyle(MB.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var hostBinding: Binding<String> {
        Binding(get: { list.draft.host }, set: { list.draft.host = $0; list.followHostWithTLS() })
    }

    private var tlsBinding: Binding<ConnectionConfig.TLS> {
        Binding(get: { list.draft.tls }, set: { list.draft.tls = $0; list.tlsChosen = true })
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(label).font(.system(size: 12.5)).foregroundStyle(MB.muted).frame(width: 80, alignment: .trailing)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var kindBinding: Binding<DatabaseKind> {
        Binding(get: { list.draft.kind }, set: { k in
            if list.draft.port == list.draft.kind.defaultPort || list.draft.port == 0 { list.draft.port = k.defaultPort }
            list.draft.kind = k
            list.followHostWithTLS()
        })
    }

    private var portBinding: Binding<String> {
        Binding(get: { list.draft.port == 0 ? "" : "\(list.draft.port)" },
                set: { list.draft.port = Int($0.filter(\.isNumber)) ?? 0 })
    }

    private var sshPortBinding: Binding<String> {
        Binding(get: { "\(list.draft.sshPort)" }, set: { list.draft.sshPort = Int($0.filter(\.isNumber)) ?? 22 })
    }

    private func applyURL() {
        var c = list.draft
        let r = c.apply(url: url)
        guard r.ok else {
            list.testResult = (false, "That isn't a postgres://, mysql:// or sqlite:// URL.")
            return
        }
        list.draft = c
        // The URL said how to connect, or left it to the host: either way the mode is set now.
        list.tlsChosen = true
        if let pw = r.password { list.password = pw }
        url = ""
        list.testResult = nil
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a SQLite database file"
        guard let w = window() else { return }
        panel.beginSheetModal(for: w) { r in
            guard r == .OK, let url = panel.url else { return }
            list.draft.filePath = (url.path as NSString).abbreviatingWithTildeInPath
            if list.draft.name.isEmpty { list.draft.name = url.deletingPathExtension().lastPathComponent }
        }
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
        panel.showsHiddenFiles = true
        guard let w = window() else { return }
        panel.beginSheetModal(for: w) { r in
            guard r == .OK, let url = panel.url else { return }
            list.draft.sshKeyPath = (url.path as NSString).abbreviatingWithTildeInPath
        }
    }
}
