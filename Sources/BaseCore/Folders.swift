import Foundation

/// A folder inside a folder is written with slashes: "Clients/Acme" is Acme inside Clients. Connection
/// groups and the folders that tables are kept in both work this way.
public enum FolderPath {
    /// How deep folders go. A name from a file or the synced list can have any number of parts; past this
    /// level the rest stays one name, so a list never steps in without end.
    public static let maxDepth = 6

    /// The parts, outermost first. Spaces around a part and empty parts don't count, so "Clients / Acme/"
    /// is the same folder.
    public static func parts(_ text: String) -> [String] {
        let parts = text.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard parts.count > maxDepth else { return parts }
        return parts.prefix(maxDepth - 1) + [parts.dropFirst(maxDepth - 1).joined(separator: "/")]
    }

    /// A folder as it is saved: "Clients/Acme", without control characters.
    public static func tidy(_ text: String) -> String {
        parts(String(String.UnicodeScalarView(text.unicodeScalars.filter { !ConnectionConfig.isControl($0) }))).joined(separator: "/")
    }

    /// What tells folders apart. Capitals don't: "clients" and "Clients" are one.
    public static func key(_ path: [String]) -> String { path.map { $0.lowercased() }.joined(separator: "/") }

    /// Whether `folder` is `path` or a folder inside it.
    public static func isInside(_ folder: String, _ path: [String]) -> Bool {
        let own = parts(folder)
        return own.count >= path.count && key(Array(own.prefix(path.count))) == key(path)
    }

    /// A folder after `path` was renamed or moved to `to`: what was inside it stays inside it. Nil when the
    /// folder isn't `path` or inside it.
    public static func moved(_ folder: String, from path: [String], to: [String]) -> String? {
        guard !path.isEmpty, isInside(folder, path) else { return nil }
        return tidy((to + parts(folder).dropFirst(path.count)).joined(separator: "/"))
    }
}

/// A list with folders, as rows from top to bottom.
public enum FolderTree {
    public struct Folder: Hashable, Sendable {
        /// Outermost first; the last part is the folder's own name.
        public let path: [String]
        /// What is in it and in the folders inside it.
        public let count: Int
        public let open: Bool
        public var name: String { path.last ?? "" }
        public var key: String { FolderPath.key(path) }
        public var depth: Int { path.count - 1 }
    }

    public enum Row<Item> {
        case folder(Folder)
        /// `depth` is how many folders it is inside.
        case item(Item, depth: Int)
    }

    private final class Node<Item> {
        var name: String
        var items: [Item] = []
        var children: [String: Node] = [:]
        init(name: String) { self.name = name }
        var count: Int { children.values.reduce(items.count) { $0 + $1.count } }
    }

    /// - Parameters:
    ///   - folders: folders to show even when nothing is in them.
    ///   - foldersFirst: folders above the items beside them, or below.
    ///   - collapsed: the keys of the folders that are closed.
    ///   - openAll: every folder open, whatever `collapsed` says (a search, so what it finds is never hidden).
    ///   - before: the order of items in one folder; without it they stay in the order given.
    public static func rows<Item>(_ items: [Item], folders: [[String]] = [], foldersFirst: Bool = false, collapsed: Set<String> = [],
                                  openAll: Bool = false, path: (Item) -> [String], before: ((Item, Item) -> Bool)? = nil) -> [Row<Item>] {
        let root = Node<Item>(name: "")
        func node(at path: [String]) -> Node<Item> {
            var node = root
            for part in path {
                let key = part.lowercased()
                if let child = node.children[key] {
                    // Two spellings of one folder: always show the same one.
                    if part < child.name { child.name = part }
                    node = child
                } else {
                    let child = Node<Item>(name: part)
                    node.children[key] = child
                    node = child
                }
            }
            return node
        }
        for folder in folders { _ = node(at: folder) }
        for item in items { node(at: path(item)).items.append(item) }

        var rows: [Row<Item>] = []
        func add(_ node: Node<Item>, path: [String]) {
            let own: [Row<Item>] = (before.map { node.items.sorted(by: $0) } ?? node.items).map { .item($0, depth: path.count) }
            if !foldersFirst { rows += own }
            let keys = node.children.keys.sorted { a, b in
                let order = a.localizedStandardCompare(b)
                return order != .orderedSame ? order == .orderedAscending : a < b
            }
            for key in keys {
                let child = node.children[key]!
                let folder = Folder(path: path + [child.name], count: child.count, open: openAll || !collapsed.contains(FolderPath.key(path + [child.name])))
                rows.append(.folder(folder))
                if folder.open { add(child, path: folder.path) }
            }
            if foldersFirst { rows += own }
        }
        add(root, path: [])
        return rows
    }
}

extension FolderTree.Row: Identifiable where Item: Identifiable {
    public var id: String {
        switch self {
        case .folder(let f): "folder:" + f.key
        case .item(let item, _): "item:\(item.id)"
        }
    }
}

/// The folders of one list in a connection's sidebar, and what is in them. Unlike a connection's group, a
/// folder here is made by hand and stays when it is empty.
public struct FolderList: Codable, Equatable, Sendable {
    /// Every folder, as "Billing" or "Billing/Archive", each after the folder it is inside.
    public private(set) var folders: [String] = []
    /// The folder a table (or view, or function) is in, by its name. One that isn't here is in no folder.
    public private(set) var items: [String: String] = [:]
    /// The keys of the folders that are closed.
    public var closed: Set<String> = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The file is on this Mac, but nothing read from a file is trusted to be tidy.
        for folder in try c.decodeIfPresent([String].self, forKey: .folders) ?? [] { add(folder) }
        for (name, folder) in (try c.decodeIfPresent([String: String].self, forKey: .items) ?? [:]).sorted(by: { $0.key < $1.key }) { move(name, to: folder) }
        closed = Set(try c.decodeIfPresent([String].self, forKey: .closed) ?? [])
    }

    private enum CodingKeys: String, CodingKey { case folders, items, closed }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(folders, forKey: .folders)
        try c.encode(items, forKey: .items)
        try c.encode(closed.sorted(), forKey: .closed)
    }

    public var isEmpty: Bool { folders.isEmpty && items.isEmpty }

    public func folder(of name: String) -> String { items[name] ?? "" }

    /// Every folder and the folders they are inside, in the order of the list.
    public var paths: [[String]] {
        FolderTree.rows([String](), folders: folders.map(FolderPath.parts), path: { _ in [] }).compactMap { if case .folder(let f) = $0 { f.path } else { nil } }
    }

    /// Makes a folder, unless it is there already (in any capitals). The folders it is inside are made
    /// with it, so they stay when it is renamed or removed.
    public mutating func add(_ folder: String) {
        let path = FolderPath.parts(FolderPath.tidy(folder))
        var known = Set(folders.map { FolderPath.key(FolderPath.parts($0)) })
        for i in path.indices {
            let part = Array(path.prefix(i + 1))
            if known.insert(FolderPath.key(part)).inserted { folders.append(part.joined(separator: "/")) }
        }
    }

    /// Puts a table in a folder, making the folder when it isn't there; "" takes it out of its folder.
    public mutating func move(_ name: String, to folder: String) {
        let folder = FolderPath.tidy(folder)
        items[name] = folder.isEmpty ? nil : folder
        add(folder)
    }

    /// Renames a folder, or moves it when the new name has a slash. What is inside it goes along.
    public mutating func rename(_ path: [String], to name: String) {
        let to = FolderPath.parts(FolderPath.tidy(name))
        guard !path.isEmpty, !to.isEmpty, to != path else { return }
        let old = folders
        folders = []
        for folder in old { add(FolderPath.moved(folder, from: path, to: to) ?? folder) }
        add(to.joined(separator: "/"))
        items = items.mapValues { FolderPath.moved($0, from: path, to: to) ?? $0 }
        // Folders that were closed stay closed under the new name.
        let from = FolderPath.key(path), new = FolderPath.key(to)
        closed = Set(closed.map { $0 == from ? new : $0.hasPrefix(from + "/") ? new + $0.dropFirst(from.count) : $0 })
    }

    /// Takes a folder away, with the folders inside it. What was in them goes to the folder it was in
    /// (or to no folder): nothing but the folder is removed.
    public mutating func remove(_ path: [String]) {
        guard !path.isEmpty else { return }
        let parent = path.dropLast().joined(separator: "/")
        folders.removeAll { FolderPath.isInside($0, path) }
        for (name, folder) in items where FolderPath.isInside(folder, path) { items[name] = parent.isEmpty ? nil : parent }
        let key = FolderPath.key(path)
        closed = closed.filter { $0 != key && !$0.hasPrefix(key + "/") }
    }

    /// The list as rows: folders first, then what is in no folder. `searching` leaves out empty folders
    /// and opens the others.
    public func rows<Item>(_ items: [Item], name: (Item) -> String, searching: Bool = false) -> [FolderTree.Row<Item>] {
        FolderTree.rows(items, folders: searching ? [] : folders.map(FolderPath.parts), foldersFirst: true, collapsed: closed, openAll: searching,
                        path: { FolderPath.parts(folder(of: name($0))) })
    }
}

/// A connection's folders for tables, views and functions: one `FolderList` for each list the sidebar can
/// show. This is how the sidebar looks on this Mac. Nothing about it is in the database, and nothing here
/// is ever sent to one.
public struct ObjectFolders: Codable, Equatable, Sendable {
    /// One kind of thing (tables, views, …) in one schema of one database.
    public struct Scope: Codable, Hashable, Sendable {
        public var database: String
        public var schema: String
        public var kind: String
        public init(database: String?, schema: String?, kind: DBObject.Kind) {
            self.database = database ?? ""
            self.schema = schema ?? ""
            self.kind = kind.rawValue
        }
    }

    private struct Saved: Codable {
        var scope: Scope
        var list: FolderList
    }

    private var lists: [Scope: FolderList] = [:]

    public init() {}

    public init(from decoder: Decoder) throws {
        for saved in try decoder.singleValueContainer().decode([Saved].self) where !saved.list.isEmpty { lists[saved.scope] = saved.list }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(lists.map { Saved(scope: $0.key, list: $0.value) }
            .sorted { ($0.scope.database, $0.scope.schema, $0.scope.kind) < ($1.scope.database, $1.scope.schema, $1.scope.kind) })
    }

    public var isEmpty: Bool { lists.isEmpty }

    public subscript(scope: Scope) -> FolderList {
        get { lists[scope] ?? FolderList() }
        set { lists[scope] = newValue.isEmpty ? nil : newValue }
    }
}
