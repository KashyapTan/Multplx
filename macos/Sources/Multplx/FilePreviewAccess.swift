import Darwin
import Foundation
import ImageIO

enum FilePreviewResult: Sendable {
    case html(String)
    case markdown(String)
    case text(String)
    case image(CGImage)
    case pdf(Data)
    case failure(FilePreviewFailure)
}

enum FilePreviewFailure: LocalizedError, Sendable {
    case missing, directory, unavailable, restricted, tooLarge, unsupported, artifact, attachment, relative, catalogLimit

    var title: String {
        switch self {
        case .missing: "File not found"
        case .directory: "Folder"
        case .tooLarge, .catalogLimit: "File too large"
        case .restricted: "Access restricted"
        case .unsupported: "Unsupported format"
        default: "Preview unavailable"
        }
    }

    var errorDescription: String? {
        switch self {
        case .missing: "The file may have moved or been deleted."
        case .directory: "Choose a file inside this folder."
        case .unavailable: "The file changed or couldn’t be read. Try again."
        case .restricted: "Only accessible local files can be previewed."
        case .tooLarge: "Previews support up to 2 MiB of text or 16 MiB for images and PDFs."
        case .catalogLimit: PortfolioError.responseTooLarge.localizedDescription
        case .unsupported: "This file can’t be displayed as text, an image or a PDF."
        case .artifact: PortfolioError.artifactUnavailable.localizedDescription
        case .attachment: "The local attachment copy is no longer available."
        case .relative: "Open this link from its original conversation or use an absolute path."
        }
    }
}

enum FilePreviewLoader {
    private static let textLimit = 2 * 1024 * 1024
    private static let mediaLimit = 16 * 1024 * 1024

    @MainActor static func load(_ request: FilePreviewRequest, store: PortfolioStore) async -> FilePreviewResult {
        guard !Task.isCancelled else { return .failure(.unavailable) }
        let snapshot = store.snapshot
        switch request.source {
        case .sent(let item, _): return await store.preview(item)
        case .artifact(let file):
            return await catalog(file, store: store)
        case .route(let route):
            guard let file = snapshot?.artifacts.first(where: { $0.route == route }) else { return .failure(.artifact) }
            return await catalog(file, store: store)
        case .relative: return .failure(.relative)
        case .invalid: return .failure(.restricted)
        case .inline(_, let html, let original):
            guard html.utf8.count <= textLimit, (original?.utf8.count ?? 0) <= textLimit else { return .failure(.tooLarge) }
            return .html(html)
        case .file, .attachment:
            return await PortfolioWork.run {
                do {
                    return try local(request, snapshot: snapshot)
                } catch let failure as FilePreviewFailure {
                    return .failure(failure)
                } catch {
                    // Never surface a system error containing an absolute path.
                    return .failure(.unavailable)
                }
            }
        }
    }

    // Catalog membership, evidence ID, assignment and truncation remain the
    // host's responsibility. A failed read never falls back to sourcePath.
    @MainActor private static func catalog(_ file: PortfolioArtifact, store: PortfolioStore) async -> FilePreviewResult {
        do {
            switch try await store.artifactPreview(file) {
            case .text(let text): return presentation(text, extension: FilePreviewRequest(artifact: file).fileExtension)
            case .image(let image): return .image(image)
            }
        } catch PortfolioError.responseTooLarge {
            return .failure(.catalogLimit)
        } catch {
            return .failure(.artifact)
        }
    }

    private static func local(_ request: FilePreviewRequest, snapshot: PortfolioSnapshot?) throws -> FilePreviewResult {
        try Task.checkCancellation()
        let path: String
        if let attachment = request.attachment {
            let files = snapshot.map { ChatAttachmentStore(home: URL(filePath: $0.home, directoryHint: .isDirectory)) }
                ?? ChatAttachmentStore()
            guard let url = attachment.url, attachment.reference == nil,
                  files.validated(attachment) else { throw FilePreviewFailure.attachment }
            path = LibraryValueFile.systemPath(url.path)
        } else {
            guard let raw = request.path else { throw FilePreviewFailure.restricted }
            path = LibraryValueFile.systemPath(raw)
            guard canRead(path, snapshot: snapshot, checkout: request.verifiedCheckout) else {
                throw FilePreviewFailure.restricted
            }
        }

        let bytes = try read(path, attachment: request.attachment)
        try Task.checkCancellation()
        if bytes.starts(with: "%PDF-".utf8) { return .pdf(bytes) }
        if let image = thumbnail(bytes) { return .image(image) }
        guard bytes.count <= textLimit else { throw FilePreviewFailure.tooLarge }
        let utf16 = bytes.starts(with: [0xff, 0xfe]) || bytes.starts(with: [0xfe, 0xff])
        guard let text = String(data: bytes, encoding: utf16 ? .utf16 : .utf8),
              !text.utf8.contains(where: { $0 < 32 && ![9, 10, 12, 13].contains($0) }) else {
            throw FilePreviewFailure.unsupported
        }
        return presentation(text, extension: request.fileExtension)
    }

    private static func presentation(_ text: String, extension ext: String) -> FilePreviewResult {
        switch ext {
        case "html", "htm", "xhtml", "svg": return .html(text)
        case "md", "markdown", "mdown", "mkd", "mkdn":
            return text.utf8.count <= 128 * 1024 ? .markdown(text) : .text(text)
        default: return .text(text)
        }
    }

    // Explicit clicks authorize a single local document. Keep the app's
    // settings, provider data, draft copies and other conversations private.
    private static func canRead(_ path: String, snapshot: PortfolioSnapshot?, checkout: String?) -> Bool {
        let normalized = path.lowercased()
        let user = LibraryValueFile.systemPath(FileManager.default.homeDirectoryForCurrentUser.path).lowercased()
        let temporary = LibraryValueFile.systemPath(FileManager.default.temporaryDirectory.path).lowercased()
        if let snapshot, normalized.hasPrefix(LibraryValueFile.systemPath(snapshot.home).lowercased() + "/") {
            let home = URL(filePath: snapshot.home, directoryHint: .isDirectory)
            let agents = [snapshot.primary?.nativeAgent] + snapshot.tasks.map(\.nativeAgent)
            guard agents.compactMap({ $0 }).contains(where: { agent in
                // A main chat can select a project, but the host always runs
                // it in its own scratch folder (Projects::reservation).
                guard agent.target.taskID == "main" || agent.projectID == nil else { return false }
                let folder = FilePreviewRequest.scratchDirectory(for: agent.target, home: home)
                return path.hasPrefix(LibraryValueFile.systemPath(folder) + "/")
            }) else { return false }
        } else {
            if let snapshot {
                let root = (LibraryValueFile.systemPath(snapshot.home).lowercased() as NSString).deletingLastPathComponent
                if ["attachments/", "history/", "drafts/", "notes/", "copytray-"].contains(where: {
                    normalized.hasPrefix(root + "/" + $0)
                }) { return false }
            }
            guard !normalized.hasPrefix(user + "/library/"),
                  checkout != nil || [user, temporary, "/private/tmp", "/users/shared", "/volumes"].contains(where: {
                      normalized.hasPrefix($0 + "/")
                  }) || snapshot?.projects.contains(where: { project in
                      guard project.registered, let directory = project.path, directory != "/" else { return false }
                      return path.hasPrefix(LibraryValueFile.systemPath(directory) + "/")
                  }) == true else { return false }
        }
        let parts = normalized.split(separator: "/")
        for (index, name) in parts.enumerated() where name.hasPrefix(".") {
            if name == ".codex", index + 1 < parts.count, ["worktrees", "visualizations"].contains(parts[index + 1]) {
                continue
            }
            guard name.hasPrefix(".multplx-worktrees-") || [".worktrees", ".github", ".gitignore"].contains(name)
            else { return false }
        }
        guard let name = parts.last, !name.hasSuffix(".env") else { return false }
        let fields = name.split(separator: ".")
        let privateNames = ["credentials", "credential", "secret", "secrets", "auth", "password", "passwords", "token",
                            "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"]
        let privateExtensions = ["pem", "key", "p12", "pfx", "jks", "keystore", "kdbx", "keychain", "keychain-db"]
        let ext = String(fields.last ?? "")
        if privateNames.contains(String(fields.first ?? "")),
           fields.count == 1 || ["json", "ini", "yaml", "yml", "toml", "txt", "config", "xml", "plist"].contains(ext) {
            return false
        }
        return !privateExtensions.contains(ext)
    }

    // Consult cached mount metadata before opening the target. Checking only
    // the descriptor could already have contacted a mounted file server.
    private static func isLocal(_ path: String) -> Bool {
        var volumes: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&volumes, MNT_NOWAIT)
        guard count > 0, let volumes else { return false }
        defer { free(volumes) }
        let path = path.lowercased()
        for var volume in UnsafeBufferPointer(start: volumes, count: Int(count)) where volume.f_flags & UInt32(MNT_LOCAL) == 0 {
            let mount = withUnsafeBytes(of: &volume.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self).lowercased()
            }
            if path == mount || path.hasPrefix(mount + "/") { return false }
        }
        return true
    }

    private static func read(_ path: String, attachment: ChatAttachment?) throws -> Data {
        // Never download a cloud placeholder. The read is synchronous on a
        // worker, so this thread's policy can be restored before any suspension.
        let kind = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let prior = getiopolicy_np(kind, IOPOL_SCOPE_THREAD)
        guard isLocal(path), prior >= 0,
              setiopolicy_np(kind, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw FilePreviewFailure.restricted
        }
        defer { _ = setiopolicy_np(kind, IOPOL_SCOPE_THREAD, prior) }
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY | O_NOCTTY)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw FilePreviewFailure.missing
            case ELOOP, EACCES, EPERM: throw FilePreviewFailure.restricted
            default: throw FilePreviewFailure.unavailable
            }
        }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        var metadata = stat()
        var volume = statfs()
        guard fstat(descriptor, &metadata) == 0 else { throw FilePreviewFailure.unavailable }
        if metadata.st_mode & S_IFMT == S_IFDIR { throw FilePreviewFailure.directory }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1, metadata.st_uid == geteuid(),
              metadata.st_flags & UInt32(SF_DATALESS) == 0, fstatfs(descriptor, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0 else { throw FilePreviewFailure.restricted }
        if let attachment {
            guard metadata.st_mode & 0o077 == 0, metadata.st_size == attachment.byteCount,
                  metadata.st_size <= 512 * 1024 else { throw FilePreviewFailure.attachment }
        }
        guard (0...mediaLimit).contains(Int(metadata.st_size)) else { throw FilePreviewFailure.tooLarge }
        let bytes = try input.read(upToCount: Int(metadata.st_size) + 1) ?? Data()
        var current = stat()
        guard bytes.count == metadata.st_size, fstat(descriptor, &current) == 0, current.st_size == metadata.st_size,
              current.st_ctimespec.tv_sec == metadata.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == metadata.st_ctimespec.tv_nsec else { throw FilePreviewFailure.unavailable }
        return bytes
    }

    static func thumbnail(_ bytes: Data) -> CGImage? {
        // ImageIO receives only raster candidates. In particular, SVG is
        // untrusted markup and goes through the static document reader.
        let raster = bytes.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) || bytes.starts(with: [255, 216, 255])
            || bytes.starts(with: [73, 73, 42, 0]) || bytes.starts(with: [77, 77, 0, 42])
            || bytes.starts(with: "GIF8".utf8) || bytes.starts(with: "BM".utf8)
            || (bytes.starts(with: "RIFF".utf8) && bytes.dropFirst(8).starts(with: "WEBP".utf8))
            || bytes.dropFirst(4).starts(with: "ftyp".utf8)
        guard raster, let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "public.heic", "public.heif", "public.tiff", "com.compuserve.gif",
               "org.webmproject.webp", "public.avif", "com.microsoft.bmp"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...32_768).contains(width), (1...32_768).contains(height), width * height <= 48_000_000 else { return nil }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ] as CFDictionary), CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return image
    }
}
