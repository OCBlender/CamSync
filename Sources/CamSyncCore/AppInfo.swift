import Foundation

/// 项目级常量。发布前把 githubOwner 换成真实的 GitHub 用户名（scripts/set_owner.sh 会统一替换）。
public enum CamSyncInfo {
    public static let githubOwner = "OCBlender"
    public static let repoName = "CamSync"
    public static var repoURL: URL { URL(string: "https://github.com/\(githubOwner)/\(repoName)")! }
    /// Sparkle 更新源（由 release workflow 发布到 GitHub Pages）
    public static var appcastURL: URL { URL(string: "https://\(githubOwner).github.io/\(repoName)/appcast.xml")! }
    public static let bundleIdentifier = "io.github.camsync.app"
}
