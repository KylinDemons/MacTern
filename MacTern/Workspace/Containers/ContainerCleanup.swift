import Foundation

enum ContainerCleanup: String, CaseIterable, Identifiable {
    case containers, images, volumes

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .containers: "Prune Containers"
        case .images: "Prune Images"
        case .volumes: "Prune Volumes"
        }
    }

    var icon: String {
        switch self {
        case .containers: "shippingbox"
        case .images: "square.stack.3d.up"
        case .volumes: "externaldrive"
        }
    }

    var warning: LocalizedStringResource {
        switch self {
        case .containers: "Cleanup deletes stopped containers and their writable layers."
        case .images: "Cleanup removes the listed image tags and unused local image data."
        case .volumes: "Cleanup deletes unused volumes and all data stored in them."
        }
    }

    var expandedScope: LocalizedStringResource? {
        switch self {
        case .containers: nil
        case .images: "Include All Unused Images"
        case .volumes: "Include Named Volumes"
        }
    }
}

struct ContainerCleanupPlan {
    struct Item: Identifiable {
        let id: String
        let name: String
        let detail: String
        let identity: String
    }

    let kind: ContainerCleanup
    let includesMore: Bool
    let items: [Item]

    static func load(_ kind: ContainerCleanup, target: ContainerTarget, includesMore: Bool,
                     run: (String) async throws -> String) async throws -> Self {
        let items: [Item]
        switch kind {
        case .containers:
            let output = try await read(target.containersCommand, run: run)
            let containers = try ContainerOutput.rows(output, columns: 8, map: ManagedContainer.init)
            items = try containers.filter { $0.state.canStart || $0.state == .dead }.map { item in
                let id = try fullID(item.id)
                return Item(id: id, name: item.name, detail: [String(id.prefix(12)), item.image]
                    .filter { !$0.isEmpty }.joined(separator: " · "), identity: id)
            }
        case .images:
            items = try await unusedImages(target, includeTagged: includesMore, run: run)
        case .volumes:
            items = try await unusedVolumes(target, includeNamed: includesMore, run: run)
        }
        var byID: [String: Item] = [:]
        for item in items {
            if let previous = byID.updateValue(item, forKey: item.id), previous.identity != item.identity {
                throw inventoryError()
            }
        }
        return Self(kind: kind, includesMore: includesMore, items: byID.values.sorted {
            let comparison = $0.name.localizedStandardCompare($1.name)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        })
    }

    func matches(_ current: Self) -> Bool {
        let byID = Dictionary(uniqueKeysWithValues: current.items.map { ($0.id, $0) })
        return items.allSatisfy { item in
            guard let candidate = byID[item.id] else { return false }
            return item.identity == candidate.identity && item.name == candidate.name
        }
    }

    func removalCommands(on target: ContainerTarget) -> [String] {
        Self.batches(items, size: 24).map { items in
            let commands = items.map { removal(for: $0, on: target) }.joined(separator: "\n")
            // Stop after the first failed batch, but try each reviewed item in that batch.
            return "/bin/sh -c " + DockerComposeShell.quote("failed=0\n" + commands + "\nexit \"$failed\"") + " 2>&1"
        }
    }

    private func removal(for item: Item, on target: ContainerTarget) -> String {
        let command: String
        let check: String
        let expected: String
        switch kind {
        case .containers:
            return target.command(["container", "rm", "--", item.id]) + " || failed=1"
        case .images:
            command = target.command(["image", "rm", "--no-prune", "--", item.id])
            let idField = target.engine == .docker ? ".Id" : ".ID"
            // An image selected by ID must still be untagged when it is removed.
            let untagged = (try? Self.fullID(item.id)) == item.identity
            let tagCount = untagged ? "/{{len .RepoTags}}" : ""
            check = target.command(["image", "inspect", "--format", "{{\(idField)}}\(tagCount)", "--", item.id])
            let prefix = target.engine == .docker ? "sha256:" : ""
            expected = prefix + item.identity + (untagged ? "/0" : "")
        case .volumes:
            command = target.command(["volume", "rm", "--", item.id])
            check = target.command(["volume", "inspect", "--format", "{{.CreatedAt}}", "--", item.id])
            expected = item.identity
        }
        let skipped = DockerComposeShell.quote(String(localized: "\(item.name) changed and was skipped."))
        return """
        if actual=$(\(check)) && [ "$actual" = \(DockerComposeShell.quote(expected)) ]; then
            \(command) || failed=1
        else
            printf '%s\\n' \(skipped)
            failed=1
        fi
        """
    }

    private static func unusedImages(_ target: ContainerTarget, includeTagged: Bool,
                                     run: (String) async throws -> String) async throws -> [Item] {
        let dangling = try await read(target.imagesCommand(danglingOnly: true), run: run)
        var images = try ContainerOutput.rows(dangling, columns: 5, map: ManagedImage.init).filter { $0.reference == nil }
        if includeTagged {
            // Docker can omit dangling entries from the default image listing.
            let tagged = try await read(target.imagesCommand, run: run)
            images += try ContainerOutput.rows(tagged, columns: 5, map: ManagedImage.init).filter { $0.reference != nil }
        }
        guard !images.isEmpty else { return [] }

        let idsCommand = target.inventoryCommand(["ps", "--all", "--no-trunc"], fields: ["ID"])
        let idsOutput = try await read(idsCommand, run: run)
        let ids = try ContainerOutput.rows(idsOutput, columns: 1) { $0[0] }.map(fullID)
        var used: Set<String> = []
        for batch in batches(ids, size: 128) {
            let command = target.inventoryCommand(["container", "inspect"], fields: ["Image"], operands: Array(batch))
            let inspected = try await read(command, run: run)
            let ids = try ContainerOutput.rows(inspected, columns: 1) { $0[0] }.map(fullID)
            guard ids.count == batch.count else { throw inventoryError() }
            used.formUnion(ids)
        }
        return try images.compactMap { image in
            let identity = try fullID(image.imageID)
            guard !used.contains(identity) else { return nil }
            let detail = [image.shortID, image.size].filter { !$0.isEmpty }.joined(separator: " · ")
            return Item(id: image.reference ?? image.imageID,
                        name: image.reference ?? String(localized: "Untagged Image"), detail: detail, identity: identity)
        }
    }

    private static func unusedVolumes(_ target: ContainerTarget, includeNamed: Bool,
                                      run: (String) async throws -> String) async throws -> [Item] {
        var arguments = ["volume", "ls", "--filter", "dangling=true"]
        if !includeNamed {
            arguments += ["--filter", target.engine == .docker ? "label=com.docker.volume.anonymous" : "anonymous=true"]
        }
        let output = try await read(target.inventoryCommand(arguments, fields: ["Name"]), run: run)
        let names = try ContainerOutput.rows(output, columns: 1) { $0[0] }
        var items: [Item] = []
        for batch in batches(names, size: 128) {
            let command = target.inventoryCommand(["volume", "inspect"], fields: ["Name", "Driver", "CreatedAt"],
                                                  operands: Array(batch))
            let inspected = try await read(command, run: run)
            let rows = try ContainerOutput.rows(inspected, columns: 3) { $0 }
            guard Set(rows.map { $0[0] }) == Set(batch), rows.allSatisfy({ !$0[2].isEmpty }) else {
                throw inventoryError()
            }
            items += rows.map { Item(id: $0[0], name: $0[0], detail: $0[1], identity: $0[2]) }
        }
        return items
    }

    private static func read(_ command: String, run: (String) async throws -> String) async throws -> String {
        // Require the footer before using an inventory that may have reached the SSH output limit.
        let footer = "\nMacTern cleanup inventory complete\n"
        let output = try await run(command + " && printf %s " + DockerComposeShell.quote(footer))
        guard output.hasSuffix(footer) else { throw inventoryError() }
        return String(output.dropLast(footer.count))
    }

    private static func fullID(_ value: String) throws -> String {
        let hash = value.hasPrefix("sha256:") ? value.dropFirst(7) : value[...]
        guard hash.wholeMatch(of: #/[0-9a-f]{64}/#) != nil else { throw inventoryError() }
        return String(hash)
    }

    private static func inventoryError() -> MacTernError {
        MacTernError(message: String(localized: "The container engine returned an incomplete cleanup inventory."))
    }

    private static func batches<Value>(_ values: [Value], size: Int) -> [ArraySlice<Value>] {
        stride(from: 0, to: values.count, by: size).map { values[$0..<min($0 + size, values.count)] }
    }
}
