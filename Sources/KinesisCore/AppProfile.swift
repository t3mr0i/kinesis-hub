import Foundation

/// What gestures do while one app is in front. It holds only what differs: a gesture it
/// does not mention does what it does everywhere else.
public struct AppProfile: Codable, Identifiable, Equatable, Sendable {
    public let bundleID: String
    public var name: String
    /// Actions by gesture key, such as "swipe.left" or "tap.indexDoubleTap".
    public var actions: [String: MacAction]
    /// What a pinch and turn controls, by finger.
    public var turns: [String: DialTarget]
    /// Shortcuts recorded for this app, by gesture key.
    public var shortcuts: [String: KeyShortcut]
    public var id: String { bundleID }

    public init(bundleID: String, name: String, actions: [String: MacAction] = [:],
                turns: [String: DialTarget] = [:], shortcuts: [String: KeyShortcut] = [:]) {
        self.bundleID = bundleID
        self.name = name
        self.actions = actions
        self.turns = turns
        self.shortcuts = shortcuts
    }

    private enum CodingKeys: String, CodingKey { case bundleID, name, actions, turns, shortcuts }

    /// An action this version does not know is dropped, not the whole profile with it.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try values.decode(String.self, forKey: .bundleID)
        name = try values.decode(String.self, forKey: .name)
        actions = (try values.decodeIfPresent([String: String].self, forKey: .actions) ?? [:]).compactMapValues(MacAction.init(rawValue:))
        turns = (try values.decodeIfPresent([String: String].self, forKey: .turns) ?? [:]).compactMapValues(DialTarget.init(rawValue:))
        shortcuts = try values.decodeIfPresent([String: KeyShortcut].self, forKey: .shortcuts) ?? [:]
    }

    /// A starting point for a newly added app, for the kinds of app where one is obvious.
    public static func suggested(bundleID: String, name: String) -> AppProfile {
        let id = bundleID.lowercased()
        func matches(_ parts: [String]) -> Bool { parts.contains { id.contains($0) } }
        var profile = AppProfile(bundleID: bundleID, name: name)
        if matches(["safari", "chrome", "firefox", "company.thebrowser", "edgemac", "brave", "vivaldi", "operasoftware"]) {
            profile.actions = ["swipe.left": .previousTab, "swipe.right": .nextTab]
            profile.turns = ["index": .scroll]
        } else if matches(["iwork.keynote", "apple.keynote", "powerpoint"]) {
            profile.actions = ["swipe.left": .leftArrow, "swipe.right": .rightArrow]
        } else if matches(["apple.music", "spotify", "apple.podcasts", "tidal"]) {
            profile.actions = ["swipe.left": .previousTrack, "swipe.right": .nextTrack]
        } else if matches(["apple.preview", "adobe.reader", "adobe.acrobat"]) {
            profile.turns = ["index": .scroll]
        }
        return profile
    }
}
