import SwiftUI
import UniformTypeIdentifiers

// MARK: - Column drag-reorder helper (shared across Details/AppHistory/Services)
// Pattern copied from FluentProcessTable: NSItemProvider plainText, move-before-target.

/// Generic column-order store backed by a comma-separated @AppStorage string.
/// Conforming enums must be `String`-backed and `CaseIterable`.
struct ColumnOrder<K: RawRepresentable & CaseIterable & Equatable> where K.RawValue == String {

    @Binding var raw: String
    let allCases: [K]

    init(raw: Binding<String>, allCases: [K]) {
        self._raw = raw
        self.allCases = allCases
    }

    /// Current order: persisted keys (filtered to known) followed by any missing cases.
    var order: [K] {
        let persisted = raw.split(separator: ",").compactMap { K(rawValue: String($0)) }
        let seen = Set<String>(persisted.map(\.rawValue))
        var result = persisted
        for c in allCases where !seen.contains(c.rawValue) {
            result.append(c)
        }
        return result
    }

    /// Move `source` before `target`. Persists via the backing string.
    func move(source: K, beforeTarget target: K) {
        guard source != target else { return }
        var cols = order
        cols.removeAll { $0 == source }
        if let idx = cols.firstIndex(of: target) {
            cols.insert(source, at: idx)
        } else {
            cols.append(source)
        }
        raw = cols.map(\.rawValue).joined(separator: ",")
    }
}

/// View modifier: attaches `.onDrag` / `.onDrop` to a header cell.
struct ReorderableHeader<K: RawRepresentable & CaseIterable & Equatable>: ViewModifier
where K.RawValue == String {

    let column: K
    @Binding var dropTarget: K?
    @Binding var rawOrder: String
    let allCases: [K]

    func body(content: Content) -> some View {
        content
            .onDrag {
                NSItemProvider(object: column.rawValue as NSString)
            }
            .onDrop(
                of: [UTType.text],
                isTargeted: Binding(
                    get: { dropTarget == column },
                    set: { dropTarget = $0 ? column : nil }
                )
            ) { providers in
                guard let provider = providers.first else { return false }
                provider.loadObject(ofClass: NSString.self) { object, _ in
                    guard let raw = object as? String,
                          let draggedKey = K(rawValue: raw),
                          draggedKey != column else { return }
                    DispatchQueue.main.async {
                        ColumnOrder<K>(raw: $rawOrder, allCases: allCases)
                            .move(source: draggedKey, beforeTarget: column)
                    }
                }
                return true
            }
    }
}

extension View {
    /// Convenience: make a header cell draggable/droppable for column reorder.
    func reorderableColumn<K: RawRepresentable & CaseIterable & Equatable>(
        _ column: K,
        dropTarget: Binding<K?>,
        rawOrder: Binding<String>,
        allCases: [K]
    ) -> some View where K.RawValue == String {
        modifier(ReorderableHeader(column: column, dropTarget: dropTarget, rawOrder: rawOrder, allCases: allCases))
    }
}