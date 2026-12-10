@testable import Base
@testable import BaseCore
import XCTest

/// Folders for tables in a connection's sidebar, on a real SQLite database: they are kept in the app's own
/// data, and the database is never written to.
@MainActor
final class WorkspaceFolderTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mb-workspace-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func open(_ config: ConnectionConfig, store: Store) async throws -> Workspace {
        let workspace = Workspace(session: try await Session.open(config, secrets: Secrets()), store: store)
        await workspace.reloadObjects()
        return workspace
    }

    func testFoldersStayOnThisMacAndLeaveTheDatabaseAlone() async throws {
        var config = ConnectionConfig()
        config.kind = .sqlite
        config.tls = .off
        config.filePath = dir.appendingPathComponent("shop.sqlite").path
        XCTAssertTrue(FileManager.default.createFile(atPath: config.filePath, contents: nil))
        let setup = try await Session.open(config, secrets: Secrets())
        _ = try await setup.run { try $0.execute("create table invoices (id integer primary key)") }
        _ = try await setup.run { try $0.execute("create table payments (id integer primary key)") }
        _ = try await setup.run { try $0.execute("create view totals as select count(*) as n from invoices") }
        setup.close()
        let before = try Data(contentsOf: URL(fileURLWithPath: config.filePath))
        // Read-only: making folders must still work, because nothing is written to the database.
        config.safeMode = .readOnly

        let store = Store(folder: dir.appendingPathComponent("data"))
        var workspace = try await open(config, store: store)
        let invoices = try XCTUnwrap(workspace.objects.first { $0.name == "invoices" })
        let totals = try XCTUnwrap(workspace.objects.first { $0.name == "totals" })
        workspace.editFolders(.table) { $0.closed = ["billing"] }
        workspace.move(invoices, to: " Billing / 2026 ")
        XCTAssertEqual(workspace.folderList(.table).folder(of: "invoices"), "Billing/2026")
        XCTAssertTrue(workspace.folderList(.table).closed.isEmpty, "the folder it went to is opened")
        workspace.move(totals, to: "Reports")
        XCTAssertEqual(workspace.folderList(.view).paths, [["Reports"]], "views have their own folders")
        XCTAssertEqual(workspace.folderList(.table).paths, [["Billing"], ["Billing", "2026"]])
        workspace.session.close()

        // Opened again: the folders are there, read from the app's data.
        workspace = try await open(config, store: store)
        XCTAssertEqual(workspace.folderList(.table).folder(of: "invoices"), "Billing/2026")
        XCTAssertEqual(workspace.folderList(.view).folder(of: "totals"), "Reports")
        XCTAssertEqual(workspace.objects.map(\.name).sorted(), ["invoices", "payments", "totals"])
        workspace.move(invoices, to: "")
        workspace.editFolders(.table) { $0.remove(["Billing"]) }
        workspace.editFolders(.view) { $0.remove(["Reports"]) }
        XCTAssertTrue(store.folders(for: config.id).isEmpty)
        workspace.session.close()

        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: config.filePath)), before, "the database file is byte for byte what it was")
    }
}
