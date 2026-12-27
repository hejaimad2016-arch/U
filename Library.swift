import Foundation
#if canImport(UIKit)
import UIKit
#endif

// Reads what Goodnotes' library grid is showing, using Swift's own reflection.
// Read-only: nothing here writes to Goodnotes.
@objc(GSCData)
public final class GSCData: NSObject {

    /// [section][item] -> ["id": folder ID or "", "name": folder name or ""], plus "add" on the
    /// New cell. nil if unrecognised.
    @objc(gscSections:)
    public static func sections(_ view: NSObject) -> [[[String: String]]]? {
        return rawSections(view)?.map { $0.map(describe) }
    }

    /// For each item, the position to draw it in. nil when nothing moves.
    @objc(gscSlots:order:)
    public static func slots(_ ids: [String], order: [String]) -> [Int]? {
        let folders = ids.filter { !$0.isEmpty }
        guard Set(folders).count == folders.count else { return nil }
        var rank: [String: Int] = [:]
        for (position, id) in order.enumerated() { rank[id] = position }
        // Only ranked folders trade places; everything else stays where Goodnotes put it.
        let ranked = ids.indices.filter { rank[ids[$0]] != nil }
        let sorted = ranked.sorted { rank[ids[$0], default: 0] < rank[ids[$1], default: 0] }
        var slots = Array(ids.indices)
        for (slot, item) in zip(ranked, sorted) { slots[item] = slot }
        return slots == Array(ids.indices) ? nil : slots
    }

    /// The new saved order after dropping `moving` before or after `target`.
    @objc(gscMoved:to:after:drawn:order:)
    public static func moved(_ moving: String, to target: String, after: Bool,
                             drawn: [String], order: [String]) -> [String]? {
        guard moving != target, drawn.contains(moving), Set(drawn).count == drawn.count else { return nil }
        var list = drawn.filter { $0 != moving }
        guard let index = list.firstIndex(of: target) else { return nil }
        list.insert(moving, at: index + (after ? 1 : 0))
        let onScreen = Set(list)
        return order.filter { !onScreen.contains($0) } + list
    }

    /// Structure of what's on screen, for fixing the reader if Goodnotes differs.
    @objc(gscDump:)
    public static func dump(_ view: NSObject) -> String {
        var out = ""
        guard let sections = rawSections(view) else {
            out = "sections not found\n"
            if let calculator = children(view).first(where: { $0.label == "diffCalculator" }) {
                outline(calculator.value, "diffCalculator", 0, &out)
            }
            return out
        }
        for (s, items) in sections.enumerated() {
            for (i, item) in items.prefix(80).enumerated() {
                let info = describe(item)
                let kind = Mirror(reflecting: item).children.first?.label ?? "\(item)"
                out += "[\(s),\(i)] \(kind) id=\(info["id", default: ""]) name=\(info["name", default: ""])\n"
            }
        }
        if let first = sections.joined().first(where: {
            Mirror(reflecting: $0).children.first?.label == "folderItem"
        }) {
            outline(first, "first item", 0, &out)
        }
        return out
    }

    // MARK: - Reflection

    private static func children(_ value: Any) -> [Mirror.Child] {
        var result: [Mirror.Child] = []
        var mirror: Mirror? = Mirror(reflecting: value)
        while let current = mirror {
            result.append(contentsOf: current.children)
            mirror = current.superclassMirror
        }
        return result
    }

    private static func unwrapped(_ value: Any) -> Any? {
        let mirror = Mirror(reflecting: value)
        guard mirror.displayStyle == .optional else { return value }
        return mirror.children.first.flatMap { unwrapped($0.value) }
    }

    private static func typeName(_ value: Any) -> String {
        return String(reflecting: type(of: value))
    }

    private static func isView(_ value: Any) -> Bool {
        #if canImport(UIKit)
        return value is UIView
        #else
        return false
        #endif
    }

    // The grid's diff calculator (Dwifft) holds what is on screen as [(section, [item])].
    private static func rawSections(_ view: NSObject) -> [[Any]]? {
        guard let calculator = children(view).first(where: { $0.label == "diffCalculator" }) else { return nil }
        return pairs(in: calculator.value, depth: 0)
    }

    private static func pairs(in value: Any, depth: Int) -> [[Any]]? {
        guard let value = unwrapped(value) else { return nil }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .collection {
            var sections: [[Any]] = []
            for element in mirror.children {
                let parts = Array(Mirror(reflecting: element.value).children)
                guard parts.count == 2 else { return nil }
                let items = Mirror(reflecting: parts[1].value)
                guard items.displayStyle == .collection else { return nil }
                sections.append(items.children.map { $0.value })
            }
            return sections.isEmpty ? nil : sections
        }
        if depth >= 4 || isView(value) { return nil }
        for child in children(value) {
            if let found = pairs(in: child.value, depth: depth + 1) { return found }
        }
        return nil
    }

    private static func describe(_ item: Any) -> [String: String] {
        let none = ["id": "", "name": ""]
        let mirror = Mirror(reflecting: item)
        guard mirror.displayStyle == .enum else { return none }
        let kind = mirror.children.first?.label ?? "\(item)"
        if kind == "add" { return ["id": "", "name": "", "add": "1"] }  // the New cell
        guard kind == "folderItem", let payload = mirror.children.first,
              let wrapped = content(of: payload.value, depth: 0),
              isFolder(wrapped) else { return none }
        return ["id": text(wrapped, ["_id", "id", "_folderID", "folderID"]),
                "name": text(wrapped, ["_name", "name", "_title", "title"])]
    }

    // Goodnotes 6.7.21 has one flat Schema.FolderItem for folders and documents; _type says which.
    // The separate Schema.Folder type is still accepted.
    private static func isFolder(_ value: Any) -> Bool {
        let name = typeName(value)
        if name == "Schema.Folder" { return true }
        guard name == "Schema.FolderItem",
              let type = property(value, "_type", depth: 0) else { return false }
        return String(describing: type) == "folder"
    }

    // The value inside a library item that carries the folder's or document's fields.
    private static func content(of value: Any, depth: Int) -> Any? {
        guard let value = unwrapped(value), !(value is Data) else { return nil }
        let name = typeName(value)
        if name == "Schema.FolderItem" || name == "Schema.Folder" || name == "Schema.Document" { return value }
        if depth >= 6 { return nil }
        for child in children(value) {
            if let found = content(of: child.value, depth: depth + 1) { return found }
        }
        return nil
    }

    // A string property, possibly inside a last-writer-wins wrapper.
    private static func text(_ value: Any, _ labels: [String]) -> String {
        for label in labels {
            guard let found = property(value, label, depth: 0) else { continue }
            if let string = found as? String, !string.isEmpty { return string }
            let inner = children(found).first { $0.label == "value" || $0.label == "_value" }
            if let string = inner?.value as? String, !string.isEmpty { return string }
        }
        return ""
    }

    private static func property(_ value: Any, _ label: String, depth: Int) -> Any? {
        guard let value = unwrapped(value) else { return nil }
        let all = children(value)
        if let match = all.first(where: { $0.label == label }) { return unwrapped(match.value) }
        if depth >= 1 { return nil }
        for child in all {
            if let found = property(child.value, label, depth: depth + 1) { return found }
        }
        return nil
    }

    private static func outline(_ value: Any, _ label: String, _ depth: Int, _ out: inout String) {
        guard out.utf8.count < 40_000 else { return }
        let all = children(value)
        var line = String(repeating: " ", count: depth) + "\(label): \(typeName(value))"
        if all.isEmpty { line += " = " + String("\(value)".prefix(60)) }
        out += line + "\n"
        if depth >= 8 { return }
        for child in all.prefix(40) { outline(child.value, child.label ?? "-", depth + 1, &out) }
    }
}
