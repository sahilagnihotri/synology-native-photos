import Foundation
import PhotosCore

/// Names and writes the copies that the user saves to a folder.
enum CopyFile {
    /// The name comes from the NAS and macOS picks a program by its extension,
    /// so only these get through, never ".command" or ".app".
    private static let extensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif", "avif", "dng", "cr2", "cr3", "nef", "arw", "orf",
        "raf", "rw2", "pef", "srw", "mov", "mp4", "m4v", "avi", "mkv", "3gp", "3g2", "m2ts", "mts", "ts", "webm", "mpg", "mpeg", "wmv",
        // Less common ones, which would otherwise get the wrong name ".jpg".
        "jpe", "jfif", "hif", "heics", "jp2", "jxl", "psd", "tga", "raw", "rwl", "crw", "nrw", "sr2", "srf", "3fr", "iiq", "x3f", "erf",
        "kdc", "dcr", "mrw", "mef", "mos", "gpr", "qt", "flv", "f4v", "ogv", "asf", "vob", "m2t", "mpe", "divx",
    ]
    private static let stills: Set<String> = ["heic", "heif", "heics", "hif", "jpg", "jpeg", "jpe", "jfif"]
    /// A file name can have 255 bytes. Leaves room for a number and the extension.
    private static let longestStem = 200

    /// Only a file name, also valid on a disk that is shared with Windows.
    static func name(for asset: Asset) -> String {
        let last = asset.filename.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let raw = last.lastIndex(of: ".").map { String(last[..<$0]) } ?? last
        var clean = String.UnicodeScalarView()
        for c in raw.unicodeScalars { clean.append(c.value < 32 || c.value == 127 || "<>:\"|?*".unicodeScalars.contains(c) ? "_" : c) }
        let edges = CharacterSet(charactersIn: " .")
        var stem = String(clean).trimmingCharacters(in: edges)
        while stem.utf8.count > longestStem { stem.removeLast() }
        stem = stem.trimmingCharacters(in: edges)
        return "\(stem.isEmpty ? "photo" : stem).\(fileExtension(for: asset))"
    }

    private static func fileExtension(for asset: Asset) -> String {
        let isVideo = asset.mediaKind == .video
        let trimmed = asset.filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let own = trimmed.lastIndex(of: ".").map { trimmed[trimmed.index(after: $0)...].lowercased() } ?? ""
        // The video part of a Live Photo carries the name of its still.
        if extensions.contains(own), !(isVideo && stills.contains(own)) { return own }
        guard isVideo else { return "jpg" }
        let container = asset.containerType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return extensions.contains(container) ? container : "mov"
    }

    /// Copies under a temporary name first, so a half written file never looks
    /// like a photo. Never replaces a file: the second one becomes "name (2)".
    static func write(_ source: URL, to folder: URL, as name: String, isCancelled: () -> Bool = { false }) throws -> URL {
        let partial = folder.appendingPathComponent(".\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        try FileManager.default.copyItem(at: source, to: partial)
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var number = 1
        while true {
            if isCancelled() { throw CancellationError() }
            let target = folder.appendingPathComponent(number == 1 ? name : "\(stem) (\(number)).\(ext)")
            if try moveIfFree(partial, to: target) { return target }
            number += 1
        }
    }

    /// False when the name is taken, also by a file that appeared just now.
    private static func moveIfFree(_ file: URL, to target: URL) throws -> Bool {
        if renamex_np(file.path, target.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        switch code {
        case EEXIST: return false
        case ENOTSUP, EINVAL:
            // Some disks and shares do not know that call. This one also refuses to replace.
            do { try FileManager.default.moveItem(at: file, to: target) } catch CocoaError.fileWriteFileExists { return false }
            return true
        default: throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
