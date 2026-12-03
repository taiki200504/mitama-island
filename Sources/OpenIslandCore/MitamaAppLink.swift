import Foundation

/// Deep link into the native mitama app (/Applications/mitama.app).
public enum MitamaAppLink {
    public static let bundleIdentifier = "app.mitama.os.mac"
    public static let scheme = "app.mitama.os.mac"
    public static let menuScheme = "app.mitama.os.mac.menu"
    public static let menuDecisionURL = URL(string: "\(menuScheme)://decision")!
    public static let menuStopRecordingURL = URL(string: "\(menuScheme)://stop-recording")!

    /// Opens the Mac app’s recording section (`app.mitama.os.mac.menu://open`). Not a Hub path.
    public static let menuOpenURL: URL = {
        var components = URLComponents()
        components.scheme = menuScheme
        components.host = "open"
        return components.url!
    }()

    /// Starts recording in the Mac app, or stops it when it is already recording (`app.mitama.os.mac.menu://record`).
    public static let recordToggleURL: URL = {
        var components = URLComponents()
        components.scheme = menuScheme
        components.host = "record"
        return components.url!
    }()

    public static let recordDetailsURL = URL(string: "\(menuScheme)://record-details")!

    /// `app.mitama.os.mac://open?path=/notifications`. An invalid path falls back to "/".
    public static func url(path: String) -> URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: MitamaOSURL.isValidPath(path) ? path : "/")]
        return components.url!
    }
}
