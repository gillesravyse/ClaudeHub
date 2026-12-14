import Foundation

/// Files sent from the web app, kept on this Mac for the session to read:
/// whole in one request, or in pieces (see `piece`).
enum RemoteUploads {
    /// Where they go, one folder a day. A test points it elsewhere.
    static var root = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/ClaudeHub/uploads")

    static func receive(_ request: HTTPRequest) -> HTTPResponse {
        if let id = request.headers["x-upload-id"] { return piece(request, id: id) }
        guard !request.body.isEmpty else { return .error("The file is empty.", status: 400) }
        do {
            let file = try freshUploadFile(named: request)
            try request.body.write(to: file)
            return .json(["path": file.path, "name": file.lastPathComponent, "bytes": request.body.count])
        } catch {
            return .error("Could not save the file on the Mac: \(error.localizedDescription)", status: 500)
        }
    }

    /// The most a file sent in pieces may be.
    private static let piecedLimit = 2 << 30
    /// Room left on the disk after a file sent in pieces is in.
    private static let diskReserve: Int64 = 1 << 30
    /// The answer to each upload finished lately, for a last piece sent again
    /// because its answer got lost on the way.
    private static var finishedUploads: [String: [String: Any]] = [:]

    /// A file sent in pieces, one request each, appended in order to a
    /// partial file that becomes the upload once the last piece is in. Over
    /// the bridge one big request had to be whole within the proxy's limit
    /// and the relay's pace; a piece is small, a lost one is sent again, and
    /// a piece that does not follow on gets told where to pick up.
    private static func piece(_ request: HTTPRequest, id: String) -> HTTPResponse {
        let idOK = (16...64).contains(id.count)
            && id.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0)
                || ("0"..."9").contains($0) || $0 == "-" }
        guard idOK,
              let offset = Int(request.headers["x-upload-offset"] ?? ""), offset >= 0,
              let total = Int(request.headers["x-upload-total"] ?? ""), total > 0,
              !request.body.isEmpty, offset + request.body.count <= total else {
            return .error("That piece of the file does not fit.", status: 400)
        }
        guard total <= piecedLimit else { return .error("The file is too big: 2 GB at most.", status: 413) }
        if let done = finishedUploads[id] { return .json(done) }
        let fm = FileManager.default
        let folder = root.appendingPathComponent(".partial")
        let partial = folder.appendingPathComponent("\(id).part")
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if offset == 0 {
                sweepPartials(in: folder)
                let free = (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                    .volumeAvailableCapacityForImportantUsage ?? .max
                guard free - Int64(total) >= diskReserve else {
                    return .error("Not enough room on the Mac's disk for this file.", status: 507)
                }
                // Starting over replaces whatever an earlier try left.
                try? fm.removeItem(at: partial)
                fm.createFile(atPath: partial.path, contents: nil)
            }
            let have = ((try? fm.attributesOfItem(atPath: partial.path))?[.size] as? NSNumber)?.intValue
            guard let have else {
                return .error("That upload is no longer on the Mac. Add the file again.", status: 410)
            }
            guard have == offset else {
                return .error("Out of step.", status: 409, extra: ["received": have])
            }
            let handle = try FileHandle(forWritingTo: partial)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: request.body)
            let received = have + request.body.count
            guard received == total else { return .json(["received": received]) }
            try? handle.close()
            let file = try freshUploadFile(named: request)
            try fm.moveItem(at: partial, to: file)
            let done: [String: Any] = ["path": file.path, "name": file.lastPathComponent, "bytes": total]
            if finishedUploads.count > 50 { finishedUploads.removeAll() }
            finishedUploads[id] = done
            return .json(done)
        } catch {
            return .error("Could not save the file on the Mac: \(error.localizedDescription)", status: 500)
        }
    }

    /// Pieces of uploads given up on more than a day ago.
    private static func sweepPartials(in folder: URL) {
        let fm = FileManager.default
        let dayAgo = Date().addingTimeInterval(-86_400)
        for file in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let changed = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let changed, changed < dayAgo { try? fm.removeItem(at: file) }
        }
    }

    /// Where an upload goes: today's folder, under its own name, numbered
    /// when that name is taken.
    private static func freshUploadFile(named request: HTTPRequest) throws -> URL {
        let raw = request.headers["x-file-name"].flatMap { $0.removingPercentEncoding } ?? "upload"
        let name = safeFileName(raw)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let fm = FileManager.default
        let folder = root.appendingPathComponent(formatter.string(from: Date()))
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var file = folder.appendingPathComponent(name)
        var n = 1
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        while fm.fileExists(atPath: file.path) {
            n += 1
            file = folder.appendingPathComponent(ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)")
        }
        return file
    }

    private static func safeFileName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        var cleaned = String(base.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.count > 80 { cleaned = String(cleaned.suffix(80)) }
        return cleaned.isEmpty ? "upload" : cleaned
    }
}
