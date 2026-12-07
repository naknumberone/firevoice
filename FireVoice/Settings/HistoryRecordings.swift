import Darwin
import Foundation

/// A pending WAV has a private metadata sidecar so a crash before its database commit is recoverable.
struct HistoryRecordings {
    let directory: URL
    private let files = FileManager.default

    func audio(for id: UUID) -> URL { file(id, extension: "wav") }

    func stage(_ entry: HistoryEntry, source: URL) throws {
        let marker = file(entry.id, extension: "pending")
        let destination = audio(for: entry.id)
        if files.fileExists(atPath: marker.path), files.fileExists(atPath: destination.path) {
            return
        }
        let attributes = try files.attributesOfItem(atPath: source.path)
        try JSONEncoder().encode(entry).write(to: marker, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
        try sync(marker)
        try sync(directory)

        // WaveRecording owns a finalized, owner-only file and will unlink its temporary name.
        // Linking preserves it immediately. On another volume, publish the completed copy by rename.
        let permissions = attributes[.posixPermissions] as? NSNumber
        if permissions?.intValue != 0o600 || link(source.path, destination.path) != 0 {
            let partial = file(entry.id, extension: "partial")
            try removeIfPresent(partial)
            defer { try? removeIfPresent(partial) }
            try files.copyItem(at: source, to: partial)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: partial.path)
            try sync(partial)
            try files.moveItem(at: partial, to: destination)
        }
        try sync(destination)
        try sync(directory)
    }

    /// Sync the deletion of the recovery marker before deleting its SQLite row.
    func forgetMarker(for id: UUID) throws {
        let marker = file(id, extension: "pending")
        if files.fileExists(atPath: marker.path) {
            try files.removeItem(at: marker)
            try sync(directory)
        }
    }

    func remove(for id: UUID) throws {
        try removeIfPresent(file(id, extension: "pending"))
        try removeIfPresent(audio(for: id))
    }

    func reconcile(with database: HistoryDatabase) throws {
        let contents = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let ids = Set(
            contents.compactMap { url -> UUID? in
                guard ["pending", "wav", "partial"].contains(url.pathExtension) else { return nil }
                return UUID(uuidString: url.deletingPathExtension().lastPathComponent)
            })
        for id in ids {
            let marker = file(id, extension: "pending")
            if let stored = try database.read(id: id) {
                if stored.transcript != nil { try remove(for: id) }
            } else if files.fileExists(atPath: marker.path),
                files.fileExists(atPath: audio(for: id).path)
            {
                let pending = try JSONDecoder().decode(
                    HistoryEntry.self, from: Data(contentsOf: marker))
                guard pending.id == id, pending.transcript == nil else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try database.write(pending, inserting: true)
            } else {
                try remove(for: id)
            }
            try removeIfPresent(file(id, extension: "partial"))
        }
    }

    private func file(_ id: UUID, extension ext: String) -> URL {
        directory.appending(path: id.uuidString).appendingPathExtension(ext)
    }

    private func removeIfPresent(_ url: URL) throws {
        if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
    }

    private func sync(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
