import SwiftUI

struct AdaptiveReorderStack<Item: Identifiable, Row: View>: View where Item.ID == UUID {
    @Binding var items: [Item]
    let reorderLabel: (Int) -> Text
    @ViewBuilder let row: (Item, Int, ReorderHandle) -> Row

    var body: some View {
        if #available(macOS 27, *) {
            VStack(spacing: 0) {
                rows(usesLegacyDrag: false).reorderable()
            }
            .reorderContainer(for: Item.self, isEnabled: items.count > 1) { difference in
                let sources = Set(difference.sources)
                let offsets = IndexSet(items.indices.filter { sources.contains(items[$0].id) })
                switch difference.destination.position {
                case .before(let id):
                    if let target = items.firstIndex(where: { $0.id == id }) {
                        items.move(fromOffsets: offsets, toOffset: target)
                    }
                case .end:
                    items.move(fromOffsets: offsets, toOffset: items.endIndex)
                }
            }
        } else {
            VStack(spacing: 0) { rows(usesLegacyDrag: true) }
        }
    }

    private func rows(usesLegacyDrag: Bool) -> some DynamicViewContent {
        ForEach(items) { item in
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                let allowsReordering = items.count > 1
                let handle = ReorderHandle(label: reorderLabel(index), isVisible: allowsReordering,
                                           legacyDragID: usesLegacyDrag ? item.id : nil,
                                           moveUp: { move(item.id, by: -1) },
                                           moveDown: { move(item.id, by: 1) })
                let content = row(item, index, handle).contentShape(Rectangle())
                if usesLegacyDrag && allowsReordering {
                    content.dropDestination(for: String.self) { values, _ in
                        guard let value = values.first, let id = UUID(uuidString: value),
                              let target = items.firstIndex(where: { $0.id == item.id }) else { return false }
                        return move(id, to: target)
                    }
                } else {
                    content
                }
            }
        }
    }

    private func move(_ id: UUID, by distance: Int) {
        guard let source = items.firstIndex(where: { $0.id == id }) else { return }
        _ = move(id, to: source + distance)
    }

    private func move(_ id: UUID, to target: Int) -> Bool {
        guard items.indices.contains(target), let source = items.firstIndex(where: { $0.id == id }),
              source != target else { return false }
        withAnimation {
            items.move(fromOffsets: IndexSet(integer: source), toOffset: target + (source < target ? 1 : 0))
        }
        return true
    }
}

struct ReorderHandle: View {
    let label: Text
    let isVisible: Bool
    let legacyDragID: UUID?
    let moveUp: () -> Void
    let moveDown: () -> Void

    var body: some View {
        if isVisible {
            let handle = Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .help("Drag to reorder")
                .accessibilityLabel(label)
                .accessibilityAction(named: Text("Move up"), moveUp)
                .accessibilityAction(named: Text("Move down"), moveDown)
            if let legacyDragID {
                handle.draggable(legacyDragID.uuidString)
            } else {
                handle
            }
        }
    }
}
