import AppKit
import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private struct PreviewMetadataCache<Value> {
    private struct Entry {
        let value: Value
        let timestamp: TimeInterval
    }

    private var entries: RecentCache<String, Entry>

    init(limit: Int = 512) {
        entries = RecentCache(limit: limit)
    }

    /// `keeps` decides which answers are remembered: a missing file is never cached, so one
    /// written a moment after a first look is found on the very next render.
    mutating func value(for key: String, keeps: (Value) -> Bool = { _ in true }, load: () -> Value) -> Value {
        let now = ProcessInfo.processInfo.systemUptime
        // Refresh after two seconds so a deletion appears on the next render.
        if let entry = entries.value(for: key), now - entry.timestamp < 2 { return entry.value }
        let value = load()
        if keeps(value) { entries.insert(Entry(value: value, timestamp: now), for: key) }
        return value
    }
}

@MainActor
private enum AttachmentFileMetadata {
    private static var existence = PreviewMetadataCache<Bool>()
    private static var sizes = PreviewMetadataCache<Int64?>()

    nonisolated static func fileExists(atPath path: String) -> Bool {
        guard Thread.isMainThread else { return FileManager.default.fileExists(atPath: path) }
        return MainActor.assumeIsolated {
            existence.value(for: (path as NSString).standardizingPath, keeps: { $0 }) {
                FileManager.default.fileExists(atPath: path)
            }
        }
    }

    static func fileSize(_ path: String) -> Int64? {
        sizes.value(for: (path as NSString).standardizingPath, keeps: { $0 != nil }) {
            (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        }
    }
}

/// Shared helpers for showing large image previews of attachments and files the agent read.
enum PreviewImages {
    static let extensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif",
        "bmp", "tif", "tiff", "avif", "ico", "svg",
    ]

    static func isImagePath(_ path: String) -> Bool {
        extensions.contains((path as NSString).pathExtension.lowercased())
    }

    static func localImagePath(_ source: String) -> String? {
        let path: String
        if source.hasPrefix("file://") {
            guard let resolved = URL(string: source)?.path else { return nil }
            path = resolved
        } else if source.hasPrefix("~/") {
            path = (source as NSString).expandingTildeInPath
        } else if source.hasPrefix("/") {
            path = source
        } else {
            return nil
        }
        guard isImagePath(path), AttachmentFileMetadata.fileExists(atPath: path) else { return nil }
        return path
    }

    /// Answers already found, keyed by everything the answer is made of. Every tool row
    /// asks this on every render, and the answer ends in `FileManager.fileExists`: a disk
    /// hit, per row, per frame the row is rebuilt. A row's question never changes once its
    /// call has finished, so it is answered once and remembered.
    private struct ResolvedPath {
        let path: String?
        let timestamp: TimeInterval
    }

    @MainActor private static var resolvedPaths = RecentCache<String, ResolvedPath>(limit: 600)

    /// Finds an image file a tool looked at or made. A read's title (and detail) is the
    /// path itself, spaces included; any other tool's title and detail are searched for a
    /// path among their words, so a screenshot a command took shows too. Relative paths
    /// resolve against the thread's working directory; only a file that exists counts.
    @MainActor
    static func resolveToolImagePath(for call: ToolCall, workingDirectory: String?) -> String? {
        // Most rows name no image at all: no image extension anywhere means there is no
        // candidate to split the text for, and nothing worth a cache entry.
        guard mentionsImage(call.title) || call.detail.map(mentionsImage) == true else { return nil }
        // The status is part of the question: a command that makes a file has not made it
        // yet while it runs, so the answer it gets then must not outlive it.
        let key = "\(call.kind.rawValue)\u{1}\(call.status.rawValue)\u{1}\(call.title)\u{1}\(call.detail ?? "")\u{1}\(workingDirectory ?? "")"
        let now = ProcessInfo.processInfo.systemUptime
        if let hit = resolvedPaths.value(for: key), hit.path != nil || now - hit.timestamp < 2 { return hit.path }
        let resolved = search(for: call, workingDirectory: workingDirectory)
        resolvedPaths.insert(ResolvedPath(path: resolved, timestamp: now), for: key)
        return resolved
    }

    private static func mentionsImage(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return extensions.contains { lowered.contains("." + $0) }
    }

    /// The search itself: the string work first, and the disk only for a candidate that
    /// already looks like an image path.
    private static func search(for call: ToolCall, workingDirectory: String?) -> String? {
        var candidates: [String] = []
        if call.kind == .read {
            candidates.append(call.title)
            if let detail = call.detail, !detail.isEmpty { candidates.append(detail) }
        } else {
            for text in [call.title, call.detail ?? ""] where !text.isEmpty {
                let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`()<>,;"))
                candidates.append(contentsOf: text.components(separatedBy: separators))
            }
        }
        for candidate in candidates {
            let trimmed = candidate.trimmed
            guard !trimmed.isEmpty, isImagePath(trimmed) else { continue }
            let absolute: String
            if trimmed.hasPrefix("/") {
                absolute = trimmed
            } else if trimmed.hasPrefix("file://") {
                absolute = URL(string: trimmed)?.path ?? trimmed
            } else if trimmed.hasPrefix("~/") {
                absolute = (trimmed as NSString).expandingTildeInPath
            } else if let workingDirectory {
                absolute = (workingDirectory as NSString).appendingPathComponent(trimmed)
            } else {
                continue
            }
            if FileManager.default.fileExists(atPath: absolute) { return absolute }
        }
        return nil
    }

    /// One attachment value per file, so the preview panel's toggle recognises the same
    /// image on a second tap and closes instead of reopening. Bounded at 256 entries across
    /// both generations (two generations of up to 128); losing an older entry only means
    /// constructing a fresh `Attachment` on the next tap.
    @MainActor private static var attachments = RecentCache<String, Attachment>(limit: 128, costLimit: 256)

    /// The file as an attachment, for the same large preview a sent photo opens in.
    @MainActor
    static func attachment(for path: String) -> Attachment {
        if let known = attachments.value(for: path) { return known }
        let name = (path as NSString).lastPathComponent
        let mimeType = UTType(filenameExtension: (path as NSString).pathExtension.lowercased())?.preferredMIMEType ?? "image/*"
        let attachment = Attachment(name: name, path: path, mimeType: mimeType.hasPrefix("image/") ? mimeType : "image/*")
        attachments.insert(attachment, for: path)
        return attachment
    }

    @MainActor
    static func fileSize(_ path: String) -> String? {
        guard let size = AttachmentFileMetadata.fileSize(path) else { return nil }
        return size.formatted(.byteCount(style: .file))
    }
}

/// Finder icons by extension, cached: one lookup per row per render stalled scrolling.
@MainActor
enum FileIcons {
    private static var cache: [String: NSImage] = [:]
    private static var order: [String] = []
    private static var pathKeys = PreviewMetadataCache<String>()

    static func icon(for path: String) -> NSImage {
        let key = iconKey(for: path)
        if let hit = cache[key] { return hit }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache[key] = image
        order.append(key)
        // Bounded: icons are small but unbounded kinds are not.
        while order.count > 64, let oldest = order.first {
            order.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        return image
    }

    private static func iconKey(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        if !ext.isEmpty { return ext }
        return pathKeys.value(for: (path as NSString).standardizingPath) {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                return "folder"
            }
            if let type = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.contentTypeKey]).contentType {
                return "type:\(type.identifier)"
            }
            return "file"
        }
    }
}

/// Video/movie attachments, shown with the same photo container.
enum PreviewVideos {
    static let extensions: Set<String> = [
        "mov", "mp4", "m4v", "mpg", "mpeg", "avi", "mkv", "webm",
    ]

    static func isVideoPath(_ path: String) -> Bool {
        extensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// One video frame off the main actor, so opening a movie never stalls drawing.
    static func thumbnail(for path: String, pointSize: CGFloat, version expected: AttachmentFileVersion? = nil) async -> CGImage? {
        guard let version = await AttachmentFileVersion.read(path),
              !Task.isCancelled, expected == nil || expected == version else { return nil }
        let task = Task.detached(priority: .userInitiated) {
            let pixels = Int((pointSize * 2).rounded(.up))
            let asset = AVURLAsset(url: URL(fileURLWithPath: version.resolvedPath))
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: pixels, height: pixels)
            let time = CMTime(seconds: 0.5, preferredTimescale: 600)
            return try? await generator.image(at: time).image
        }
        let image = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, await AttachmentFileVersion.read(path) == version else { return nil }
        return image
    }

}

extension Attachment {
    /// A movie by MIME type, or by extension when the MIME type is generic.
    var isVideo: Bool {
        if mimeType.hasPrefix("video/") { return true }
        return PreviewVideos.isVideoPath(path)
    }
}

/// The play badge drawn centered over a video thumbnail. It lives inside the
/// same clipped container as the photo, so the container style is preserved.
struct AttachmentPlayBadge: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(.black.opacity(0.45))
                .frame(width: 30, height: 30)
            Image(systemName: "play.fill")
                .foregroundStyle(.white)
                .font(.ui(.body, weight: .semibold))
                .offset(x: 1)
        }
        .accessibilityHidden(true)
    }
}

/// A list thumbnail for a movie that matches the photo thumbnail in
/// `AttachmentThumbnail`: same `size` box, same 12pt continuous rounding, same
/// `.quaternary` fill, same `.fill` image content, plus a centered play badge.
/// The badge sits inside the clipped stack, so the rounding is untouched.
struct AttachmentVideoThumbnail: View {
    let attachment: Attachment
    var size: CGFloat = 56

    @State private var image: CGImage?
    @State private var fileSnapshot: AttachmentFileSnapshot?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.quaternary.opacity(0.6))
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            }
            AttachmentPlayBadge()
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .modifier(AttachmentFileTracker(path: attachment.path, snapshot: $fileSnapshot))
        .task(id: AttachmentMediaLoad(path: attachment.path, snapshot: fileSnapshot, width: size)) {
            guard !Task.isCancelled else { return }
            image = nil
            guard let version = fileSnapshot?.version, version.path == attachment.path else { return }
            guard let frame = await PreviewVideos.thumbnail(for: attachment.path, pointSize: size, version: version),
                  !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.15)) { image = frame }
        }
    }
}

/// A large preview shown in a popover when an attachment thumbnail is clicked.
///
/// The photo slot is sized up front (`imageSize`, see `imageDisplaySize`), so
/// the spinner and the loaded photo take exactly the same room: the panel is
/// sized once before it opens and never reflows under the arrow.
struct AttachmentLargePreview: View {
    let attachment: Attachment
    /// The photo's display size, precomputed by the panel. Nil for non-images.
    var imageSize: CGSize?

    @State private var image: CGImage?
    @State private var videoFrame: CGImage?
    @State private var textPreview: String?
    @State private var fileSnapshot: AttachmentFileSnapshot?
    @State private var loadFailed = false
    @State private var retry = 0

    init(attachment: Attachment, imageSize: CGSize? = nil, snapshot: AttachmentFileSnapshot? = nil) {
        self.attachment = attachment
        self.imageSize = imageSize
        _fileSnapshot = State(initialValue: snapshot)
    }

    /// The largest a photo is shown at inside the panel.
    nonisolated static let imageBounds = CGSize(width: 480, height: 360)

    /// The photo aspect-fitted into `imageBounds`, from the file's pixel size
    /// (orientation applied). Only the aspect matters, so this reads the
    /// header through ImageIO rather than decoding the image.
    @concurrent
    nonisolated static func imageDisplaySize(for version: AttachmentFileVersion) async -> CGSize {
        var pixels = CGSize(width: 4, height: 3)
        if let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: version.resolvedPath) as CFURL, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? CGFloat,
           let height = properties[kCGImagePropertyPixelHeight] as? CGFloat,
           width > 0, height > 0 {
            let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
            pixels = orientation >= 5 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        }
        let scale = min(imageBounds.width / pixels.width, imageBounds.height / pixels.height)
        return CGSize(width: floor(pixels.width * scale), height: floor(pixels.height * scale))
    }

    @MainActor private static var videoSizes = RecentCache<AttachmentFileVersion, CGSize>(limit: 120)

    static func videoDisplaySize(for version: AttachmentFileVersion) async -> CGSize {
        if let size = videoSizes.value(for: version) { return size }
        let asset = AVURLAsset(url: URL(fileURLWithPath: version.resolvedPath))
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first,
              let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform),
              !Task.isCancelled, await AttachmentFileVersion.read(version.path) == version else { return imageBounds }
        var size = natural.applying(transform)
        size = CGSize(width: abs(size.width), height: abs(size.height))
        guard size.width > 0, size.height > 0 else { return imageBounds }
        let scale = min(imageBounds.width / size.width, imageBounds.height / size.height)
        let fitted = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        videoSizes.insert(fitted, for: version)
        return fitted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if attachment.isImage {
                let slot = imageSize ?? Self.imageBounds
                ZStack {
                    if let image {
                        Image(decorative: image, scale: 2)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(.rect(cornerRadius: 12, style: .continuous))
                            .transition(.opacity)
                    } else if loadFailed {
                        AttachmentPreviewFailure { retry += 1 }
                    } else {
                        ProgressView()
                    }
                }
                .frame(width: slot.width, height: slot.height)
                .frame(maxWidth: .infinity, alignment: .center)
            } else if attachment.isVideo {
                // Same container as the photo above: pre-sized slot, 12pt
                // continuous rounding, spinner until the frame lands. The play
                // badge sits inside the clipped image so the rounding holds.
                // The coordinator sizes the panel up front; here a fixed slot fills in.
                let slot = imageSize ?? Self.imageBounds
                ZStack {
                    if let videoFrame {
                        Image(decorative: videoFrame, scale: 2)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .clipShape(.rect(cornerRadius: 12, style: .continuous))
                            .transition(.opacity)
                            .overlay { AttachmentPlayBadge() }
                    } else if loadFailed {
                        AttachmentPreviewFailure { retry += 1 }
                    } else {
                        ProgressView()
                    }
                }
                .frame(width: slot.width, height: slot.height)
                .frame(maxWidth: .infinity, alignment: .center)
            } else if let textPreview {
                ScrollView {
                    Text(textPreview)
                        .font(.code(.caption))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(width: 440, height: min(320, max(120, CGFloat(textPreview.count / 4))))
                .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10, style: .continuous))
            } else {
                HStack(spacing: 10) {
                    Image(nsImage: FileIcons.icon(for: attachment.path))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 32, height: 32)
                    Text(attachment.name)
                        .font(.ui(.callout))
                        .lineLimit(2)
                }
                .frame(width: 320, alignment: .leading)
                .padding(.vertical, 8)
            }

            HStack(spacing: 8) {
                Text(attachment.name)
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let version = fileSnapshot?.version {
                    Text(Int64(clamping: version.size).formatted(.byteCount(style: .file)))
                        .font(.ui(.caption))
                        .foregroundStyle(Chrome.secondaryText)
                }
                Spacer(minLength: 12)
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([attachment.url])
                }
                .buttonStyle(.link)
                .font(.ui(.caption))
                Button("Open") {
                    NSWorkspace.shared.open(attachment.url)
                }
                .buttonStyle(.link)
                .font(.ui(.caption))
            }
        }
        .padding(12)
        .frame(maxWidth: 504)
        .modifier(AttachmentFileTracker(path: attachment.path, snapshot: $fileSnapshot, continuously: true))
        .task(id: AttachmentMediaLoad(path: attachment.path, snapshot: fileSnapshot, retry: retry)) {
            guard !Task.isCancelled else { return }
            image = nil
            videoFrame = nil
            textPreview = nil
            loadFailed = false
            guard let version = await AttachmentFileVersion.read(attachment.path) else {
                if !Task.isCancelled { loadFailed = true }
                return
            }
            guard !Task.isCancelled else { return }
            if attachment.isImage {
                let loaded = await ThumbnailCache.shared.thumbnail(for: attachment.path, pointSize: Self.imageBounds.width, version: version)?.image
                guard !Task.isCancelled else { return }
                loadFailed = loaded == nil
                withAnimation(.easeOut(duration: 0.15)) { image = loaded }
            } else if attachment.isVideo {
                let frame = await PreviewVideos.thumbnail(for: attachment.path, pointSize: Self.imageBounds.width, version: version)
                guard !Task.isCancelled else { return }
                loadFailed = frame == nil
                withAnimation(.easeOut(duration: 0.15)) { videoFrame = frame }
            } else {
                let text = await Self.textPreview(for: version)
                guard !Task.isCancelled, await AttachmentFileVersion.read(attachment.path) == version else { return }
                textPreview = text
            }
        }
    }


    @concurrent
    nonisolated private static func textPreview(for version: AttachmentFileVersion) async -> String? {
        guard version.size < 500_000,
              let text = try? String(contentsOf: URL(fileURLWithPath: version.resolvedPath), encoding: .utf8),
              !text.isEmpty else { return nil }
        return String(text.prefix(8_000))
    }
}

/// Full-width image preview at the top of an expanded read tool row,
/// so it is clear which photo the agent looked at.
struct ToolImagePreview: View {
    let path: String

    @State private var image: CGImage?
    @State private var fileSnapshot: AttachmentFileSnapshot?
    @State private var loadFailed = false
    @State private var retry = 0

    /// Point sizes of previously loaded tool images, keyed by standardized path, so a
    /// remounted preview reserves its final aspect height while the thumbnail reloads.
    /// Each size carries the file version it was read from: a file replaced at the same path
    /// stops reserving the old shape as soon as its new version is known.
    private struct ReservedSize {
        let size: CGSize
        let version: AttachmentFileVersion
    }
    @MainActor private static var imageSizes = RecentCache<String, ReservedSize>(limit: 500)

    private static func sizeKey(for path: String) -> String {
        (path as NSString).standardizingPath
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(.quaternary.opacity(0.45))
                if let image {
                    Image(decorative: image, scale: 2)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .transition(.opacity)
                } else if loadFailed {
                    AttachmentPreviewFailure { retry += 1 }
                } else {
                    if let reserved = Self.imageSizes.value(for: Self.sizeKey(for: path)),
                       fileSnapshot == nil || fileSnapshot?.version == reserved.version,
                       case let size = reserved.size, size.width > 0, size.height > 0 {
                        Color.clear
                            .frame(idealWidth: size.width, idealHeight: size.height)
                            .aspectRatio(size.width / size.height, contentMode: .fit)
                    }
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: 420)
            .clipShape(.rect(cornerRadius: 10, style: .continuous))
            HStack(spacing: 8) {
                Text((path as NSString).lastPathComponent)
                    .font(.ui(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button("Open") {
                    NSWorkspace.shared.open(URL(fileURLWithPath: path))
                }
                .buttonStyle(.link)
                .font(.ui(.caption))
            }
        }
        .modifier(AttachmentFileTracker(path: path, snapshot: $fileSnapshot))
        .task(id: AttachmentMediaLoad(path: path, snapshot: fileSnapshot, retry: retry)) {
            guard !Task.isCancelled else { return }
            image = nil
            loadFailed = false
            let thumbnail = await ThumbnailCache.shared.thumbnail(for: path, pointSize: 900)
            let loaded = thumbnail?.image
            guard !Task.isCancelled else { return }
            if let thumbnail, let loaded, loaded.width > 0, loaded.height > 0 {
                let size = CGSize(width: CGFloat(loaded.width) / 2, height: CGFloat(loaded.height) / 2)
                Self.imageSizes.insert(ReservedSize(size: size, version: thumbnail.version), for: Self.sizeKey(for: path))
            }
            image = loaded
            loadFailed = loaded == nil
        }
    }
}

private struct AttachmentPreviewFailure: View {
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Label("Preview unavailable", systemImage: "exclamationmark.triangle")
                .foregroundStyle(Chrome.secondaryText)
            Button("Retry", action: retry)
                .buttonStyle(.link)
        }
        .font(.ui(.caption))
    }
}
