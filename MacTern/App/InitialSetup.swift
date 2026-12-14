import Foundation

enum MacTernData {
    static let directory = URL.applicationSupportDirectory.appendingPathComponent("MacTern", isDirectory: true)
}

struct InitialSetup {
    let directory: URL

    init(directory: URL = MacTernData.directory) {
        self.directory = directory
    }

    private var completionFile: URL { directory.appendingPathComponent("InitialSetupComplete") }

    var isComplete: Bool {
        FileManager.default.fileExists(atPath: completionFile.path)
    }

    func markComplete() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: completionFile, options: .atomic)
    }
}
