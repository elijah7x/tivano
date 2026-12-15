import Foundation
import UniformTypeIdentifiers

extension EphemeralAgentRunner {
    enum AgentVideoDeliveryMode: Equatable, Sendable {
        case nativeProtocol
        case localReadFile
        case unsupported
    }

    nonisolated static func supportsImages(provider: ProviderKind, option: ModelOption) -> Bool {
        option.supportsVision ?? provider.supportsImages
    }

    nonisolated static func videoDeliveryMode(
        provider: ProviderKind,
        option: ModelOption,
        byokEndpoints: [BYOKEndpoint]
    ) -> AgentVideoDeliveryMode {
        switch provider {
        case .tivanoCode:
            guard let ref = BYOKModelRef.parse(option.id),
                  let endpoint = byokEndpoints.first(where: { $0.id == ref.endpointID }) else {
                return .unsupported
            }
            return GeminiNativeTransport.supportsNativeVideo(
                endpoint: endpoint,
                modelID: ref.modelID,
                supportsVision: option.supportsVision
            ) ? .nativeProtocol : .unsupported
        case .antigravity:
            return option.id.lowercased().contains("gemini") ? .localReadFile : .unsupported
        default:
            return .unsupported
        }
    }

    nonisolated static func supportsVideo(
        provider: ProviderKind,
        option: ModelOption,
        byokEndpoints: [BYOKEndpoint]
    ) -> Bool {
        videoDeliveryMode(provider: provider, option: option, byokEndpoints: byokEndpoints) != .unsupported
    }

    nonisolated static func validateImageAttachments(_ rawPaths: [String]?) -> Result<[Attachment], ResolutionFailure> {
        guard let rawPaths, !rawPaths.isEmpty else { return .success([]) }
        guard rawPaths.count <= LocalControl.maxAgentImages else {
            return .failure(ResolutionFailure(
                code: .bad_request,
                message: "Too many image attachments (maximum \(LocalControl.maxAgentImages))."
            ))
        }

        var attachments: [Attachment] = []
        attachments.reserveCapacity(rawPaths.count)
        for path in rawPaths {
            guard path.hasPrefix("/") else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Image path must be an absolute path."
                ))
            }
            let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]) else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Image file does not exist or is unreadable."
                ))
            }
            guard values.isRegularFile == true else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Image path must point to a regular file."
                ))
            }
            guard let contentType = values.contentType, contentType.conforms(to: .image) else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Image path must point to an image file."
                ))
            }
            guard let fileSize = values.fileSize, fileSize <= LocalControl.maxAgentImageBytes else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Image file exceeds maximum size of \(LocalControl.maxAgentImageBytes) bytes."
                ))
            }

            let mimeType: String
            if let preferred = contentType.preferredMIMEType, preferred.hasPrefix("image/") {
                mimeType = preferred
            } else {
                let fallback = MimeType.of(url.pathExtension)
                mimeType = fallback.hasPrefix("image/") ? fallback : "image/png"
            }
            attachments.append(Attachment(
                id: UUID(),
                name: url.lastPathComponent,
                path: url.path,
                mimeType: mimeType
            ))
        }
        return .success(attachments)
    }

    nonisolated static func validateVideoAttachments(_ rawPaths: [String]?) -> Result<[Attachment], ResolutionFailure> {
        guard let rawPaths, !rawPaths.isEmpty else { return .success([]) }
        guard rawPaths.count <= LocalControl.maxAgentVideos else {
            return .failure(ResolutionFailure(
                code: .bad_request,
                message: "Too many video attachments (maximum \(LocalControl.maxAgentVideos))."
            ))
        }

        var attachments: [Attachment] = []
        attachments.reserveCapacity(rawPaths.count)
        for path in rawPaths {
            guard path.hasPrefix("/") else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Video path must be an absolute path."
                ))
            }
            let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]) else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Video file does not exist or is unreadable."
                ))
            }
            guard values.isRegularFile == true else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Video path must point to a regular file."
                ))
            }
            guard let contentType = values.contentType, contentType.conforms(to: .movie) else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Video path must point to a video file."
                ))
            }
            guard let fileSize = values.fileSize, fileSize <= LocalControl.maxAgentVideoBytes else {
                return .failure(ResolutionFailure(
                    code: .bad_request,
                    message: "Video file exceeds maximum size of \(LocalControl.maxAgentVideoBytes) bytes."
                ))
            }

            let mimeType: String
            if let preferred = contentType.preferredMIMEType, preferred.hasPrefix("video/") {
                mimeType = preferred
            } else {
                let fallback = MimeType.of(url.pathExtension)
                mimeType = fallback.hasPrefix("video/") ? fallback : "video/mp4"
            }
            attachments.append(Attachment(
                id: UUID(),
                name: url.lastPathComponent,
                path: url.path,
                mimeType: mimeType
            ))
        }
        return .success(attachments)
    }

    nonisolated static func videoParentDirectories(for videos: [Attachment]) -> [String] {
        var seen: Set<String> = []
        var dirs: [String] = []
        for video in videos {
            let parent = URL(fileURLWithPath: video.path)
                .deletingLastPathComponent()
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
            if !parent.isEmpty, seen.insert(parent).inserted {
                dirs.append(parent)
            }
        }
        return dirs
    }

    nonisolated static func appendLocalVideoContext(_ prompt: String, videos: [Attachment]) -> String {
        guard !videos.isEmpty else { return prompt }
        let listing = videos.map { "- \($0.path) (\($0.mimeType))" }.joined(separator: "\n")
        let block = """
        <attached_videos>
        The user attached the following local video file(s). Their parent directories are authorized for this session. You must inspect the video(s) directly using your native file-reading tool (such as read_file) before answering:
        \(listing)
        </attached_videos>
        """
        return "\(prompt)\n\n\(block)"
    }
}
