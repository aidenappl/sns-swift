import Foundation

/// How a notification's media becomes an attachment: the file type Apple
/// accepts for it and the size limit, from the payload's `type`, the URL's
/// extension and the response's MIME type.
struct MediaFormat: Equatable, Sendable {
    enum Family: String, Sendable { case image, audio, video }

    var family: Family
    /// The file name extension the attachment is saved with.
    var fileExtension: String
    /// The UTType identifier, for UNNotificationAttachmentOptionsTypeHintKey.
    var typeIdentifier: String

    /// Apple's attachment limits (UNNotificationAttachment): images, GIFs
    /// included, 10 MB; audio 5 MB; video 50 MB.
    var maxBytes: Int64 {
        switch family {
        case .image: return 10_000_000
        case .audio: return 5_000_000
        case .video: return 50_000_000
        }
    }

    /// The payload's `type` as a family: `gif` is an image.
    static func family(of type: String) -> Family? {
        switch type.lowercased() {
        case "image", "gif": return .image
        case "audio": return .audio
        case "video": return .video
        default: return nil
        }
    }

    /// The types each family may be (what UNNotificationAttachment
    /// supports), by extension and by MIME type.
    private struct Known {
        var family: Family
        var ext: String
        var uti: String
        var mime: [String]

        init(_ family: Family, _ ext: String, _ uti: String, _ mime: [String]) {
            (self.family, self.ext, self.uti, self.mime) = (family, ext, uti, mime)
        }
    }

    private static let formats: [Known] = [
        Known(.image, "jpg", "public.jpeg", ["image/jpeg", "image/jpg", "image/pjpeg"]),
        Known(.image, "png", "public.png", ["image/png"]),
        Known(.image, "gif", "com.compuserve.gif", ["image/gif"]),
        Known(.audio, "mp3", "public.mp3", ["audio/mpeg", "audio/mp3"]),
        Known(.audio, "m4a", "com.apple.m4a-audio", ["audio/mp4", "audio/x-m4a", "audio/aac"]),
        Known(.audio, "wav", "com.microsoft.waveform-audio", ["audio/wav", "audio/x-wav", "audio/wave"]),
        Known(.audio, "aiff", "public.aiff-audio", ["audio/aiff", "audio/x-aiff"]),
        Known(.video, "mp4", "public.mpeg-4", ["video/mp4"]),
        Known(.video, "m4v", "com.apple.m4v-video", ["video/x-m4v"]),
        Known(.video, "mov", "com.apple.quicktime-movie", ["video/quicktime"]),
        Known(.video, "mpg", "public.mpeg", ["video/mpeg"]),
        Known(.video, "avi", "public.avi", ["video/avi", "video/x-msvideo"]),
    ]

    private static let extensionAliases = ["jpeg": "jpg", "aif": "aiff", "mpeg": "mpg"]

    /// The format for a download: the response's MIME type when it names one
    /// of the family's types, else the URL's extension, else the family's
    /// most common type (the server may not say). Nil when the MIME type
    /// names another family or a type Apple can't attach (webp, svg, …).
    static func resolve(type: String, url: URL, mimeType: String?) -> MediaFormat? {
        guard let family = family(of: type) else { return nil }
        let candidates = formats.filter { $0.family == family }
        let mime = mimeType?.lowercased().split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) }
        if let mime, !mime.isEmpty, mime != "application/octet-stream", mime != "binary/octet-stream" {
            guard let match = candidates.first(where: { $0.mime.contains(mime) }) else { return nil }
            return MediaFormat(family: family, fileExtension: match.ext, typeIdentifier: match.uti)
        }
        let raw = url.pathExtension.lowercased()
        let ext = extensionAliases[raw] ?? raw
        if let match = candidates.first(where: { $0.ext == ext }) {
            return MediaFormat(family: family, fileExtension: match.ext, typeIdentifier: match.uti)
        }
        if !ext.isEmpty, formats.contains(where: { $0.ext == ext }) {
            return nil // another family's file: the payload's type is wrong
        }
        let fallbackExt = type.lowercased() == "gif" ? "gif" : candidates[0].ext
        guard let fallback = candidates.first(where: { $0.ext == fallbackExt }) else { return nil }
        return MediaFormat(family: family, fileExtension: fallback.ext, typeIdentifier: fallback.uti)
    }
}

/// A downloaded file and its MIME type.
struct FetchedFile: Sendable {
    var file: URL
    var mimeType: String?
}

enum FetchError: Error, Equatable {
    /// Over `maxBytes` (by Content-Length or by what arrived).
    case tooLarge
    /// Only https URLs are fetched.
    case insecure
    case failed(String)
}

/// Downloads media within a size limit and a time budget. Tests fake it.
protocol MediaFetcher: Sendable {
    func fetch(_ url: URL, maxBytes: Int64, timeout: TimeInterval) async throws -> FetchedFile
}

/// URLSession downloads that stop as soon as they pass `maxBytes`: one
/// ephemeral session per download (no cookies or cache), cancelled by the
/// progress callback, so a 1 GB file costs the extension 10 MB, not 1 GB.
struct URLSessionMediaFetcher: MediaFetcher {
    func fetch(_ url: URL, maxBytes: Int64, timeout: TimeInterval) async throws -> FetchedFile {
        guard url.scheme?.lowercased() == "https" else { throw FetchError.insecure }
        let download = LimitedDownload(maxBytes: maxBytes)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.continuation = continuation
                session.downloadTask(with: url).resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }
}

private final class LimitedDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let maxBytes: Int64
    private let lock = NSLock()
    private var result: Result<FetchedFile, Error>?
    var continuation: CheckedContinuation<FetchedFile, Error>?

    init(maxBytes: Int64) { self.maxBytes = maxBytes }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > maxBytes || totalBytesExpectedToWrite > maxBytes {
            settle(.failure(FetchError.tooLarge))
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The file is deleted when this returns: move it now.
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            settle(.failure(FetchError.failed("HTTP \(http.statusCode)")))
            return
        }
        let size = (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size <= maxBytes else {
            settle(.failure(FetchError.tooLarge))
            return
        }
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("sns-media-" + UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: kept)
            settle(.success(FetchedFile(file: kept, mimeType: downloadTask.response?.mimeType)))
        } catch {
            settle(.failure(FetchError.failed("couldn't keep the download")))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        settle(.failure(FetchError.failed(error.map { ($0 as NSError).localizedDescription } ?? "no file")))
        lock.withLock {
            guard let result, let continuation else { return }
            self.continuation = nil
            continuation.resume(with: result)
        }
    }

    /// The first outcome wins; the continuation resumes once the task ends.
    private func settle(_ outcome: Result<FetchedFile, Error>) {
        lock.withLock {
            if result == nil {
                result = outcome
            }
        }
    }
}

/// Removes the `sns-media-*` files earlier extension runs left in the
/// temporary directory (APL-761). `attach` can't delete its file once the
/// attachment is set: iOS moves it into the attachment store only after the
/// content handler is called, and macOS copies it, so the original stays.
/// Run at the start of each extension run; a file younger than `maxAge`
/// may still be on its way into a notification (this run's, or a
/// concurrent run's in the same process) and is never touched.
struct MediaSweep: Sendable {
    static let prefix = "sns-media-"
    static let maxAge: TimeInterval = 10 * 60

    var directory: URL
    var clock: SNSClock

    /// Deletes the stale files and returns how many went. Errors are
    /// ignored: a file that can't be read or removed waits for a later run.
    @discardableResult
    func run() -> Int {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys,
                                                      options: [.skipsHiddenFiles]) else {
            return 0
        }
        let cutoff = clock.now().addingTimeInterval(-Self.maxAge)
        var removed = 0
        for file in files where file.lastPathComponent.hasPrefix(Self.prefix) {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified < cutoff else {
                continue
            }
            if (try? fm.removeItem(at: file)) != nil {
                removed += 1
            }
        }
        return removed
    }
}

/// The extension's time budget. Apple gives a service extension about 30
/// seconds; work stops at `deadline` so the content is always delivered
/// in time.
struct TimeBudget: Sendable {
    var deadline: Date
    /// Kept back for delivering the content.
    static let margin: TimeInterval = 1
    /// Not worth starting a download with less than this left.
    static let minimumFetch: TimeInterval = 1

    /// The time a download may take now, or nil when too little is left.
    func fetchTimeout(now: Date) -> TimeInterval? {
        let left = deadline.timeIntervalSince(now) - Self.margin
        return left >= Self.minimumFetch ? left : nil
    }
}
