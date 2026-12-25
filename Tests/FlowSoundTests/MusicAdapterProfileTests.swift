import Foundation
import Testing
@testable import FlowSound

@MainActor
@Test func bundledProfilesIncludeNeteaseExperimentalProfile() {
    let profile = MusicAdapterProfileStore.bundledProfiles.first { $0.id == "community.netease-cloud-music.menu-tap" }

    #expect(profile?.displayName == "Netease Cloud Music")
    #expect(profile?.supportLevel == .experimental)
    #expect(profile?.playbackStateCapability == .menuState)
    #expect(profile?.volumeControlCapability == .unavailable)
    #expect(profile?.bundleIdentifiers == ["com.netease.163music"])
}

@MainActor
@Test func bundledProfilesIncludeQQMusicExperimentalProfile() {
    let profile = MusicAdapterProfileStore.bundledProfiles.first { $0.id == "community.qq-music.menu-tap" }

    #expect(profile?.displayName == "QQ Music")
    #expect(profile?.supportLevel == .experimental)
    #expect(profile?.playbackStateCapability == .menuState)
    #expect(profile?.volumeControlCapability == .unavailable)
    #expect(profile?.bundleIdentifiers == ["com.tencent.QQMusicMac"])
}

@MainActor
@Test func importedAndLegacyProfilesUseCommunitySupportAndPreserveBuiltInProfiles() throws {
    let suiteName = "MusicAdapterProfileTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let store = MusicAdapterProfileStore(defaults: defaults)
    let bundled = try #require(MusicAdapterProfileStore.bundledProfiles.first)
    var imported = bundled
    imported.id = "community.example"
    imported.displayName = "My Player"
    imported.supportLevel = .official
    var collision = bundled
    collision.displayName = "Replacement"
    defaults.set(try JSONEncoder().encode([imported, collision]), forKey: "communityAdapterProfiles")
    #expect(store.profiles.first { $0.id == imported.id }?.supportLevel == .community)
    #expect(store.profiles.filter { $0.id == bundled.id } == [bundled])

    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    imported.supportLevel = .experimental
    try store.exportProfile(imported, to: file)
    try store.importProfile(from: file)
    #expect(store.profiles.filter { $0.id == imported.id }.map(\.supportLevel) == [.community])
    try store.exportProfile(collision, to: file)
    #expect(throws: MusicAdapterProfileError.self) { try store.importProfile(from: file) }
    try store.exportProfile(bundled, to: file)
    try store.importProfile(from: file)
    #expect(store.profiles.filter { $0.id == bundled.id } == [bundled])
}

@MainActor
@Test func profileStoreImportsAndExportsProfiles() throws {
    let suiteName = "MusicAdapterProfileTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = MusicAdapterProfileStore(defaults: defaults)
    let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let exportURL = directory.appendingPathComponent("profile.json")
    let profile = MusicAdapterProfile(
        id: "community.example",
        displayName: "Example Player",
        supportLevel: .community,
        bundleIdentifiers: ["com.example.player"],
        playbackStateCapability: .menuState,
        volumeControlCapability: .relativeStep,
        permissions: ["Accessibility"],
        notes: "Test profile."
    )

    try store.exportProfile(profile, to: exportURL)
    try store.importProfile(from: exportURL)

    #expect(store.profiles.contains(profile))
}
