import Foundation

struct MusicAdapterProfile: Codable, Sendable, Equatable, Identifiable {
    var id: String
    var displayName: String
    var supportLevel: MusicAdapterSupportLevel
    var bundleIdentifiers: [String]
    var playbackStateCapability: MusicPlaybackStateCapability
    var volumeControlCapability: MusicVolumeControlCapability
    var permissions: [String]
    var notes: String
}

extension MusicAdapterSupportLevel: Codable {}
extension MusicPlaybackStateCapability: Codable {}
extension MusicVolumeControlCapability: Codable {}

enum MusicAdapterProfileError: LocalizedError {
    case invalidProfile(String)

    var errorDescription: String? {
        switch self {
        case .invalidProfile(let message):
            "Invalid adapter profile: \(message)"
        }
    }
}

@MainActor
final class MusicAdapterProfileStore {
    static let shared = MusicAdapterProfileStore()

    private let defaults: UserDefaults
    private let key = "communityAdapterProfiles"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var profiles: [MusicAdapterProfile] {
        Self.bundledProfiles + communityProfiles
    }

    private var communityProfiles: [MusicAdapterProfile] {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode([MusicAdapterProfile].self, from: data) else { return [] }
        return saved.compactMap { profile in
            guard !Self.bundledProfiles.contains(where: { $0.id == profile.id }) else { return nil }
            var community = profile
            community.supportLevel = .community
            return community
        }
    }

    func importProfile(from url: URL) throws {
        let data = try Data(contentsOf: url)
        var profile = try JSONDecoder().decode(MusicAdapterProfile.self, from: data)
        try validate(profile)
        if let bundled = Self.bundledProfiles.first(where: { $0.id == profile.id }) {
            guard bundled == profile else {
                throw MusicAdapterProfileError.invalidProfile("this id belongs to a built-in profile")
            }
            return
        }
        profile.supportLevel = .community
        var saved = communityProfiles.filter { $0.id != profile.id }
        saved.append(profile)
        defaults.set(try JSONEncoder().encode(saved), forKey: key)
    }

    func exportProfile(_ profile: MusicAdapterProfile, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profile)
        try data.write(to: url, options: .atomic)
    }

    private func validate(_ profile: MusicAdapterProfile) throws {
        guard !profile.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MusicAdapterProfileError.invalidProfile("missing id")
        }
        guard !profile.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MusicAdapterProfileError.invalidProfile("missing displayName")
        }
        guard !profile.bundleIdentifiers.isEmpty else {
            throw MusicAdapterProfileError.invalidProfile("missing bundleIdentifiers")
        }
    }

    static let bundledProfiles: [MusicAdapterProfile] = [
        MusicAdapterProfile(
            id: "community.netease-cloud-music.menu-tap",
            displayName: "Netease Cloud Music",
            supportLevel: .experimental,
            bundleIdentifiers: ["com.netease.163music"],
            playbackStateCapability: .menuState,
            volumeControlCapability: .unavailable,
            permissions: ["Automation", "Accessibility"],
            notes: "Reads the English or Simplified Chinese Controls menu to pause and resume playback. The player's volume stays at the user's setting."
        ),
        MusicAdapterProfile(
            id: "community.qq-music.menu-tap",
            displayName: "QQ Music",
            supportLevel: .experimental,
            bundleIdentifiers: ["com.tencent.QQMusicMac"],
            playbackStateCapability: .menuState,
            volumeControlCapability: .unavailable,
            permissions: ["Automation", "Accessibility"],
            notes: "Searches the QQ Music menu bar for the playback control menu (Chinese or English) to pause and resume playback. The player's volume stays at the user's setting."
        )
    ]
}
