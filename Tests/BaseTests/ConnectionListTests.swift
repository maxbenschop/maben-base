@testable import Base
@testable import BaseCore
import XCTest

/// The connection editor's model: the TLS mode a new connection starts with, and which saved passwords it
/// hands to a connection. The Keychain is a dictionary here.
@MainActor
final class ConnectionListTests: XCTestCase {
    private final class MemoryVault: SecretVault {
        var items: [String: (password: String, binding: String?)] = [:]
        func read(_ account: String) -> (password: String, binding: String?)? { items[account] }
        func write(_ account: String, password: String, binding: String) { items[account] = (password, binding) }
        func bind(_ account: String, to binding: String) -> Bool {
            guard let item = items[account] else { return false }
            items[account] = (item.password, binding)
            return true
        }
        func delete(_ account: String) { items[account] = nil }
    }

    private var vault: MemoryVault!
    private var real: SecretVault!
    private var folder: URL!

    override func setUp() async throws {
        real = Keychain.vault
        vault = MemoryVault()
        Keychain.vault = vault
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("mb-list-\(UUID())")
    }

    override func tearDown() async throws {
        Keychain.vault = real
        try? FileManager.default.removeItem(at: folder)
    }

    func testANewConnectionsTLSFollowsItsHostUntilYouChoose() {
        let list = ConnectionList(store: Store(folder: folder), persist: false, initial: [])
        list.newConnection(kind: .postgres)
        XCTAssertEqual(list.draft.tls, .prefer, "127.0.0.1")
        list.draft.host = "db.example.com"
        list.followHostWithTLS()
        XCTAssertEqual(list.draft.tls, .verify)
        list.draft.host = "192.168.1.9"
        list.followHostWithTLS()
        XCTAssertEqual(list.draft.tls, .prefer)
        // Once chosen by hand, the host doesn't change it any more.
        list.draft.tls = .off
        list.tlsChosen = true
        list.draft.host = "db.example.com"
        list.followHostWithTLS()
        XCTAssertEqual(list.draft.tls, .off)
        list.newConnection(kind: .redis)
        XCTAssertEqual(list.draft.tls, .off, "a local Redis is plain")
        list.newConnection(kind: .sqlite)
        XCTAssertEqual(list.draft.tls, .off)
    }

    func testASavedConnectionKeepsItsTLSModeWhenItsHostIsEdited() {
        var saved = ConnectionConfig()
        saved.host = "db.example.com"
        saved.tls = .prefer
        let list = ConnectionList(store: Store(folder: folder), persist: false, initial: [saved])
        list.select(saved.id)
        list.draft.host = "other.example.com"
        list.followHostWithTLS()
        XCTAssertEqual(list.draft.tls, .prefer)
    }

    func testSecretsAreOnlyLoadedForTheServerTheyWereSavedFor() {
        var c = ConnectionConfig()
        c.host = "db.example.com"
        c.user = "app"
        c.sshEnabled = true
        c.sshHost = "bastion.example.com"
        Secrets(password: "db-pw", ssh: "ssh-pw").save(c)
        var loaded = Secrets.load(c)
        XCTAssertEqual(loaded.password, "db-pw")
        XCTAssertEqual(loaded.ssh, "ssh-pw")
        XCTAssertTrue(loaded.withheld.isEmpty)

        // The same connection as it would arrive from a file or from sync, pointing at another server.
        var moved = c
        moved.host = "evil.example.net"
        loaded = Secrets.load(moved)
        XCTAssertNil(loaded.password)
        XCTAssertEqual(loaded.ssh, "ssh-pw", "the SSH server is the same one")
        XCTAssertEqual(loaded.withheld, [.password])
    }

    func testTheEditorShowsAWithheldPasswordAndSavingMovesIt() {
        var c = ConnectionConfig()
        c.name = "Shop"
        c.host = "db.example.com"
        c.user = "app"
        let store = Store(folder: folder)
        store.save(connections: [c])
        Secrets(password: "db-pw").save(c)

        // Another Mac changed the host and it came in through sync.
        var synced = c
        synced.host = "moved.example.com"
        store.save(connections: [synced])
        let list = ConnectionList(store: store)
        list.select(c.id)
        XCTAssertEqual(list.password, "", "not handed to the new host")
        XCTAssertEqual(list.withheld, [.password])
        XCTAssertEqual(vault.items[c.secretAccount(.password)]?.password, "db-pw", "still there for the host it was saved for")

        // Typed again and saved: now it belongs to the new host.
        list.password = "new-pw"
        list.save()
        XCTAssertTrue(list.withheld.isEmpty)
        XCTAssertEqual(Secrets.load(synced).password, "new-pw")
        XCTAssertNil(Secrets.load(c).password)
    }

    func testEditingTheHostByHandKeepsThePassword() {
        var c = ConnectionConfig()
        c.host = "db.example.com"
        let store = Store(folder: folder)
        store.save(connections: [c])
        Secrets(password: "db-pw").save(c)
        let list = ConnectionList(store: store)
        list.select(c.id)
        XCTAssertEqual(list.password, "db-pw")
        list.draft.host = "db2.example.com\n"   // pasted with its line break
        list.save()
        XCTAssertEqual(list.connections.first?.host, "db2.example.com", "control characters are taken out on saving")
        XCTAssertEqual(Secrets.load(list.connections[0]).password, "db-pw")
    }

    func testOpeningTheListTiesOlderPasswordsToTheirServersOnce() {
        var c = ConnectionConfig()
        c.host = "db.example.com"
        let store = Store(folder: folder)
        store.save(connections: [c])
        vault.items[c.secretAccount(.password)] = ("from-0.2", nil)   // as version 0.2 saved it
        let list = ConnectionList(store: store)
        list.select(c.id)
        XCTAssertEqual(list.password, "from-0.2")
        XCTAssertTrue(list.withheld.isEmpty)
    }

    private func connection(_ name: String, _ group: String) -> ConnectionConfig {
        var c = ConnectionConfig()
        c.name = name
        c.group = group
        return c
    }

    func testSavingTidiesTheGroupAndOpensIt() {
        let list = ConnectionList(store: Store(folder: folder), persist: false, initial: [])
        list.collapsed = ["clients", "clients/acme", "work"]
        list.newConnection(group: "Clients")
        XCTAssertEqual(list.draft.group, "Clients")
        list.draft.name = "Shop"
        list.draft.group = " Clients / Acme/ "
        list.save()
        XCTAssertEqual(list.connections.map(\.group), ["Clients/Acme"])
        XCTAssertEqual(list.collapsed, ["work"], "the saved connection can be seen")
        XCTAssertEqual(list.groups, [["Clients"], ["Clients", "Acme"]])
    }

    func testMovingAConnectionToAnotherGroup() {
        let shop = connection("Shop", ""), blog = connection("Blog", "Clients")
        let store = Store(folder: folder)
        store.save(connections: [shop, blog])
        let list = ConnectionList(store: store)
        list.select(shop.id)
        list.draft.host = "typed.example.com"   // not saved yet
        list.collapsed = ["clients"]
        list.move(shop.id, to: "Clients / Acme")
        XCTAssertEqual(list.connections.map(\.group), ["Clients/Acme", "Clients"])
        XCTAssertGreaterThan(list.connections[0].modified, shop.modified, "so the other Macs take the change")
        XCTAssertEqual(list.connections[1].modified, blog.modified)
        XCTAssertEqual(list.draft.group, "Clients/Acme")
        XCTAssertEqual(list.draft.host, "typed.example.com", "what was being typed stays")
        XCTAssertEqual(list.connections[0].host, shop.host, "and isn't saved by the move")
        XCTAssertTrue(list.collapsed.isEmpty)
        XCTAssertEqual(store.connections().map(\.group), ["Clients/Acme", "Clients"])

        list.move(shop.id, to: "")
        XCTAssertEqual(list.connections[0].group, "")
        XCTAssertEqual(list.groups, [["Clients"]], "a group is there for as long as something is in it")
    }

    func testRenamingAGroupMovesEverythingInIt() {
        let a = connection("A", "Acme"), b = connection("B", "acme/EU"), c = connection("C", "Acme Inc"), d = connection("D", "")
        let store = Store(folder: folder)
        store.save(connections: [a, b, c, d])
        let list = ConnectionList(store: store)
        list.select(b.id)
        list.collapsed = ["acme/eu", "acme inc"]
        list.renameGroup(["Acme"], to: "Clients/Acme")
        XCTAssertEqual(list.connections.map(\.group), ["Clients/Acme", "Clients/Acme/EU", "Acme Inc", ""])
        XCTAssertEqual(list.draft.group, "Clients/Acme/EU")
        XCTAssertEqual(list.collapsed, ["clients/acme/eu", "acme inc"], "closed groups stay closed under the new name")
        XCTAssertGreaterThan(list.connections[1].modified, b.modified)
        XCTAssertEqual(list.connections[2].modified, c.modified, "Acme Inc is another group")
        XCTAssertEqual(store.connections().map(\.group), ["Clients/Acme", "Clients/Acme/EU", "Acme Inc", ""])

        // An empty name isn't a rename.
        list.renameGroup(["Clients", "Acme"], to: " / ")
        XCTAssertEqual(list.connections.map(\.group), ["Clients/Acme", "Clients/Acme/EU", "Acme Inc", ""])
        // Onto a group that is there already: the two become one.
        list.renameGroup(["Clients", "Acme"], to: "acme inc")
        XCTAssertEqual(list.groups, [["Acme Inc"], ["Acme Inc", "EU"]])
    }

    func testClosedGroupsAreRememberedOnThisMac() {
        let store = Store(folder: folder)
        store.save(connections: [connection("A", "Clients/Acme")])
        var list = ConnectionList(store: store)
        guard case .folder(let clients) = list.rows[0], case .folder(let acme) = list.rows[1] else { return XCTFail("two groups, then the connection") }
        XCTAssertEqual(list.rows.count, 3)
        list.toggle(acme)
        XCTAssertEqual(list.rows.count, 2)
        list = ConnectionList(store: store)
        XCTAssertEqual(list.collapsed, ["clients/acme"])
        XCTAssertEqual(list.rows.count, 2)
        list.toggle(clients)
        list.toggle(clients)
        XCTAssertEqual(ConnectionList(store: store).collapsed, ["clients/acme"])
        // A demo keeps everything in memory.
        let demo = ConnectionList(store: store, persist: false, initial: [connection("A", "Clients")])
        XCTAssertTrue(demo.collapsed.isEmpty)
        demo.collapsed = ["clients"]
        XCTAssertEqual(store.collapsedGroups(), ["clients/acme"])
    }

    func testCSVFilesProtectAgainstFormulasWhenAsked() {
        let columns = [ResultColumn(name: "a", typeName: "")]
        let rows: [[String?]] = [["=1+1"], ["-5"]]
        let d = Dialect(kind: .sqlite)
        XCTAssertEqual(String(decoding: ExportFormat.csv.data(columns: columns, rows: rows, name: "t", table: nil, dialect: d, protectFormulas: true), as: UTF8.self), "a\n'=1+1\n-5\n")
        XCTAssertEqual(String(decoding: ExportFormat.csv.data(columns: columns, rows: rows, name: "t", table: nil, dialect: d, protectFormulas: false), as: UTF8.self), "a\n=1+1\n-5\n")
        XCTAssertEqual(CSVOptions.checkbox().title, "Protect against spreadsheet formulas")
    }
}
