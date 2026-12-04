import Foundation

public struct ReleaseInfo: Equatable, Sendable {
    public let tagName: String
    public let name: String
    public let htmlURL: URL
    public let publishedAt: String?
    public let isNewer: Bool

    public init(
        tagName: String,
        name: String,
        htmlURL: URL,
        publishedAt: String?,
        isNewer: Bool
    ) {
        self.tagName = tagName
        self.name = name
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.isNewer = isNewer
    }
}

public enum UpdateError: Error, Equatable, Sendable {
    case invalidURL
    case networkError
    case invalidResponse
    case noReleases
}

public enum UpdateChecker {
    private struct GitHubRelease: Decodable {
        let tagName: String
        let name: String?
        let htmlURL: String
        let publishedAt: String?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case htmlURL = "html_url"
            case publishedAt = "published_at"
        }
    }

    public static func checkLatestRelease(
        owner: String = "Allopze",
        repo: String = "unlimited-svg-mac",
        currentVersion: String,
        session: URLSession = .shared
    ) async throws -> ReleaseInfo {
        guard isValidGitHubComponent(owner),
              isValidGitHubComponent(repo),
              let url = URL(string: "https://api.github.com/repos/\(owner)/\(repo)/releases/latest")
        else {
            throw UpdateError.invalidURL
        }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("UnlimitedSVG-mac", forHTTPHeaderField: "User-Agent")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            if Task.isCancelled { throw CancellationError() }
            throw UpdateError.networkError
        } catch {
            throw UpdateError.networkError
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw UpdateError.invalidResponse
        }
        if httpResponse.statusCode == 404 {
            throw UpdateError.noReleases
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw UpdateError.invalidResponse
        }

        let decoded: GitHubRelease
        do {
            decoded = try JSONDecoder().decode(GitHubRelease.self, from: data)
        } catch {
            throw UpdateError.invalidResponse
        }

        let tagName = decoded.tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tagName.isEmpty,
              let htmlURL = URL(string: decoded.htmlURL),
              let scheme = htmlURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http"
        else {
            throw UpdateError.invalidResponse
        }

        let displayName = decoded.name
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 } ?? tagName

        return ReleaseInfo(
            tagName: tagName,
            name: displayName,
            htmlURL: htmlURL,
            publishedAt: decoded.publishedAt,
            isNewer: isVersion(tagName, newerThan: currentVersion)
        )
    }

    public static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        guard let candidateVersion = SemanticVersion(candidate),
              let currentVersion = SemanticVersion(current)
        else {
            return false
        }
        return candidateVersion.isNewer(than: currentVersion)
    }

    private static func isValidGitHubComponent(_ component: String) -> Bool {
        guard !component.isEmpty, component != ".", component != ".." else { return false }
        return component.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".")
        }
    }
}

private struct SemanticVersion: Sendable {
    enum PrereleaseIdentifier: Sendable {
        case numeric(Int)
        case alphanumeric(String)
    }

    let core: [Int]
    let prerelease: [PrereleaseIdentifier]

    init?(_ raw: String) {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        let withoutBuild = String(trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)[0])
        let parts = withoutBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let corePart = String(parts[0])
        guard !corePart.isEmpty else { return nil }

        var coreNumbers: [Int] = []
        for segment in corePart.split(separator: ".", omittingEmptySubsequences: false) {
            guard !segment.isEmpty,
                  segment.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let number = Int(segment)
            else {
                return nil
            }
            coreNumbers.append(number)
        }
        guard !coreNumbers.isEmpty else { return nil }

        var prereleaseIdentifiers: [PrereleaseIdentifier] = []
        if parts.count == 2 {
            let prereleasePart = String(parts[1])
            guard !prereleasePart.isEmpty else { return nil }
            for segment in prereleasePart.split(separator: ".", omittingEmptySubsequences: false) {
                guard !segment.isEmpty else { return nil }
                let identifier = String(segment)
                if identifier.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(identifier) {
                    prereleaseIdentifiers.append(.numeric(number))
                } else {
                    prereleaseIdentifiers.append(.alphanumeric(identifier))
                }
            }
        }

        self.core = coreNumbers
        self.prerelease = prereleaseIdentifiers
    }

    func isNewer(than other: SemanticVersion) -> Bool {
        let count = max(core.count, other.core.count)
        for index in 0..<count {
            let lhs = index < core.count ? core[index] : 0
            let rhs = index < other.core.count ? other.core[index] : 0
            if lhs != rhs {
                return lhs > rhs
            }
        }

        if prerelease.isEmpty && !other.prerelease.isEmpty { return true }
        if !prerelease.isEmpty && other.prerelease.isEmpty { return false }
        if prerelease.isEmpty && other.prerelease.isEmpty { return false }

        let sharedCount = min(prerelease.count, other.prerelease.count)
        for index in 0..<sharedCount {
            switch (prerelease[index], other.prerelease[index]) {
            case (.numeric(let lhs), .numeric(let rhs)):
                if lhs != rhs { return lhs > rhs }
            case (.numeric, .alphanumeric):
                return false
            case (.alphanumeric, .numeric):
                return true
            case (.alphanumeric(let lhs), .alphanumeric(let rhs)):
                if lhs != rhs { return lhs > rhs }
            }
        }
        return prerelease.count > other.prerelease.count
    }
}
