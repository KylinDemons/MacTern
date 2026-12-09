import SwiftUI

struct ContainerNetworkList: View {
    private struct Request: Equatable {
        let target: ContainerTarget
        let revision: UUID
    }

    let model: ContainerWorkspaceModel
    let target: ContainerTarget
    let inspect: (ManagedContainerNetwork) -> Void
    let remove: (ManagedContainerNetwork) -> Void
    @State private var inventory: (Request, Result<[ManagedContainerNetwork], Error>)?

    var body: some View {
        let request = Request(target: target, revision: model.refreshID)
        Group {
            if let (loaded, result) = inventory, loaded == request {
                switch result {
                case .success(let networks) where networks.isEmpty:
                    ContentUnavailableView("No Networks", systemImage: "network")
                case .success(let networks):
                    table(networks)
                case .failure(let error):
                    ContentUnavailableView {
                        Label("Networks Unavailable", systemImage: "exclamationmark.circle")
                    } description: {
                        Text(error.localizedDescription).textSelection(.enabled)
                    }
                }
            } else {
                ProgressView("Loading Networks…")
                    .frame(maxHeight: .infinity)
            }
        }
        .task(id: request) {
            let result: Result<[ManagedContainerNetwork], Error>
            do {
                result = .success(try await model.listNetworks(on: request.target))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            inventory = (request, result)
        }
    }

    private func table(_ networks: [ManagedContainerNetwork]) -> some View {
        Table(networks) {
            TableColumn("Network") { network in
                VStack(alignment: .leading, spacing: 3) {
                    Text(network.name).lineLimit(1).help(network.name)
                    Text(network.id.prefix(12))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .help(network.id)
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .contextMenu { actions(for: network) }
            }
            .width(min: 145, ideal: 300)
            TableColumn("Driver", value: \.driver)
                .width(min: 75, ideal: 110)
            TableColumn("Network Access") { network in
                if network.isInternal {
                    Text("Internal")
                } else {
                    Text("Standard")
                }
            }
            .width(min: 75, ideal: 110)
            TableColumn("") { network in
                Menu {
                    actions(for: network)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Actions for \(network.name)")
                .help("Network Actions")
            }
            .width(32)
        }
        .alternatingRowBackgrounds(.disabled)
        .accessibilityIdentifier("container-network-table")
    }

    @ViewBuilder private func actions(for network: ManagedContainerNetwork) -> some View {
        Button("Inspect Configuration…", systemImage: "doc.text.magnifyingglass") { inspect(network) }
        if network.canRemove(on: target.engine) {
            Button("Remove Network…", systemImage: "trash", role: .destructive) { remove(network) }
                .disabled(!model.canManageNetworks)
        }
    }
}
