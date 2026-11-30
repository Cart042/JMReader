import SwiftUI
import UIKit

public struct JMCoverImageView: View {
    public let albumId: String
    public let contentMode: ContentMode

    @State private var uiImage: UIImage?
    @State private var isLoading = true
    @State private var hasError = false
    @State private var retryCount = 0

    public init(albumId: String, contentMode: ContentMode = .fill) {
        self.albumId = albumId
        self.contentMode = contentMode
        if let cached = JMImageLoader.shared.cachedCoverInMemory(albumId: albumId) {
            _uiImage = State(initialValue: cached)
            _isLoading = State(initialValue: false)
        }
    }

    public var body: some View {
        JMDesignTokens.secondarySurface
            .aspectRatio(3.0 / 4.0, contentMode: .fit)
            .overlay {
                if let uiImage {
                    Image(uiImage: uiImage)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                } else if hasError {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("加载失败，点击重试")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        retryCount += 1
                    }
                } else if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "photo")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                }
            }
            .clipped()
            .task(id: "\(albumId)-\(retryCount)") {
                await loadCover()
            }
    }

    private func loadCover() async {
        if let cached = JMImageLoader.shared.cachedCoverInMemory(albumId: albumId) {
            uiImage = cached
            isLoading = false
            hasError = false
            return
        }

        uiImage = nil
        isLoading = true
        hasError = false

        do {
            let loaded = try await JMImageLoader.shared.loadCover(albumId: albumId)
            guard !Task.isCancelled else { return }
            uiImage = loaded
            isLoading = false
        } catch {
            guard !Task.isCancelled else { return }
            uiImage = nil
            hasError = true
            isLoading = false
        }
    }
}

public struct JMAlbumCardView: View {
    public let album: JMAlbumSummary

    public init(album: JMAlbumSummary) {
        self.album = album
    }

    private var cleanedAuthor: String {
        album.author.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasAuthor: Bool {
        !cleanedAuthor.isEmpty && cleanedAuthor != JMConstants.defaultAuthor
    }

    private var visibleTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in album.tags {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
            if result.count == 2 { break }
        }
        return result
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                JMCoverImageView(albumId: album.id, contentMode: .fill)

                Text("JM\(album.id)")
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        Color.black.opacity(0.75),
                        in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                    )
                    .padding(6)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(album.name.isEmpty ? "JM\(album.id)" : album.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if hasAuthor {
                    Text(cleanedAuthor)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if !visibleTags.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(visibleTags, id: \.self) { tag in
                            Text(tag)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    JMDesignTokens.secondarySurface,
                                    in: RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: JMDesignTokens.chipCornerRadius, style: .continuous)
                                        .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
                                )
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(JMDesignTokens.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: JMDesignTokens.cardCornerRadius, style: .continuous)
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
    }
}

public struct JMUserAvatarView: View {
    public let photo: String
    public let imageDomain: String
    public let size: CGFloat

    @State private var uiImage: UIImage?
    @State private var loadedURLString: String?

    public init(photo: String, imageDomain: String, size: CGFloat = 56) {
        self.photo = photo
        self.imageDomain = imageDomain
        self.size = size
    }

    public var body: some View {
        Group {
            if let uiImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
                    .background(JMDesignTokens.secondarySurface)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(
            Circle()
                .strokeBorder(JMDesignTokens.hairlineColor, lineWidth: JMDesignTokens.hairlineWidth)
        )
        .task(id: "\(photo)|\(imageDomain)") {
            await loadAvatar()
        }
    }

    private func loadAvatar() async {
        let trimmedPhoto = photo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPhoto.isEmpty else {
            uiImage = nil
            loadedURLString = nil
            return
        }

        let lowerPhoto = trimmedPhoto.lowercased()
        let lastComponent = (lowerPhoto as NSString).lastPathComponent
        guard !lowerPhoto.hasPrefix("nopic-"), !lastComponent.hasPrefix("nopic-") else {
            uiImage = nil
            loadedURLString = nil
            return
        }

        let targetURL: URL?
        if lowerPhoto.hasPrefix("https://") || lowerPhoto.hasPrefix("http://") {
            targetURL = URL(string: trimmedPhoto)
        } else {
            var normalizedDomain = JMIdentifier.normalizeDomain(imageDomain)
            if normalizedDomain.isEmpty {
                normalizedDomain = await JMDomainManager.shared.currentImageDomain()
            }
            guard !normalizedDomain.isEmpty else {
                uiImage = nil
                loadedURLString = nil
                return
            }

            let cleanRelative = trimmedPhoto.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let path = cleanRelative.lowercased().hasPrefix("media/users/")
                ? "/\(cleanRelative)"
                : "/media/users/\(cleanRelative)"
            targetURL = Self.buildAvatarURL(host: normalizedDomain, path: path)
        }

        guard let url = targetURL else {
            uiImage = nil
            loadedURLString = nil
            return
        }

        if loadedURLString == url.absoluteString, uiImage != nil {
            return
        }

        uiImage = nil
        loadedURLString = nil
        if let loaded = try? await JMImageLoader.shared.loadImage(from: url) {
            guard !Task.isCancelled else { return }
            uiImage = loaded
            loadedURLString = url.absoluteString
        }
    }

    private static func buildAvatarURL(host: String, path: String) -> URL? {
        var components = URLComponents()
        components.scheme = "https"

        if let colonIndex = host.lastIndex(of: ":"),
           !host.contains("["),
           let port = Int(host[host.index(after: colonIndex)...]) {
            components.host = String(host[..<colonIndex])
            components.port = port
        } else {
            components.host = host
        }

        components.path = path
        return components.url
    }
}
