import Foundation

extension UpdateChannel {
    var title: String {
        switch self {
        case .stable: "Stable"
        case .preview: "Preview"
        case .beta: "Beta"
        }
    }

    var summary: String {
        switch self {
        case .stable:
            "Official releases only. Recommended for everyday use."
        case .preview:
            "Early builds of upcoming releases, plus newer Stable releases when available."
        case .beta:
            "Fastest, least stable builds with experimental features that may not reach the next Stable release. Also receives newer Preview and Stable releases."
        }
    }

    func detail(runningVersion: String) -> String {
        let base = Chrome.localized(summary)
        guard let running = AppVersion(runningVersion),
              let runningChannel = running.channel,
              !includes(runningChannel) else {
            return base
        }
        return base + " " + String(
            format: Chrome.localized("Currently running %@. Tivano won't downgrade and will switch once a newer %@ release arrives."),
            runningVersion,
            Chrome.localized(title)
        )
    }
}
