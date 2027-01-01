import Foundation

public enum JMConstants {
    public static let appVersion = "2.1.13"
    public static let appTokenSecret = "185Hcomic3PAPP7R"
    public static let appTokenSecret2 = "18comicAPPContent"
    public static let appDataSecret = "185Hcomic3PAPP7R"
    public static let domainServerSecret = "diosfjckwpqpdfjkvnqQjsik"

    public static let defaultScrambleId = 220980
    public static let scramble268850 = 268850
    public static let scramble421926 = 421926

    public static let domainCacheTTL: TimeInterval = 24 * 60 * 60

    public static let builtinApiDomains: [String] = [
        "www.cdnutc.club",
        "www.cdngwc.net",
        "www.cdngwc.club",
        "www.cdnutc.cc"
    ]

    public static let builtinImageDomains: [String] = [
        "cdn-msp.jmapiproxy1.cc",
        "cdn-msp.jmapiproxy2.cc",
        "cdn-msp2.jmapiproxy2.cc",
        "cdn-msp.jmapinodeudzn.net",
        "cdn-msp.jmdanjonproxy.xyz",
        "cdn-msp.jmdanjonproxy.vip",
        "cdn-msp2.jmdanjonproxy.vip",
        "cdn-msp.jmapiproxy3.cc",
        "cdn-msp2.jmapiproxy3.cc",
        "cdn-msp3.jmapinodeudzn.net"
    ]

    public static let domainServerURLs: [String] = [
        "https://rup4a04-c01.tos-ap-southeast-1.bytepluses.com/newsvr-2025.txt",
        "https://rup4a04-c02.tos-cn-hongkong.bytepluses.com/newsvr-2025.txt",
        "https://rup4a04-c03.tos-cn-beijing.bytepluses.com.cn/newsvr-2025.txt"
    ]

    public static let failoverStatusCodes: Set<Int> = [403, 408, 429, 500, 502, 503, 504, 520, 524]

    public static let userAgent = "Mozilla/5.0 (Linux; Android 9; V1938CT Build/PQ3A.190705.11211812; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/91.0.4472.114 Safari/537.36"
    public static let imageRequestedWith = "com.JMComic3.app"
    public static let imageAccept = "image/avif,image/webp,image/apng,image/*,*/*;q=0.8"
    public static let apiAcceptEncoding = "gzip, deflate, br"
    public static let imageAcceptEncoding = "identity"
    public static let defaultAuthor = "default_author"
    public static let searchPageSize = 80

    public static let githubOwner = "Cart042"
    public static let githubRepo = "JMReader"
    public static let githubLatestReleaseURL = "https://api.github.com/repos/Cart042/JMReader/releases/latest"
    public static let githubReleasesListURL = "https://api.github.com/repos/Cart042/JMReader/releases?per_page=10"
    public static let githubReleasesPageURL = "https://github.com/Cart042/JMReader/releases"
    public static let liveContainerSourceURL = "https://github.com/Cart042/JMReader/releases/latest/download/altstore-source.json"
    public static let preferredIPAAssetName = "JMReader-unsigned.ipa"
    public static let updateCheckCooldown: TimeInterval = 12 * 60 * 60
}
