// SPDX-License-Identifier: MIT

import XCTest
@testable import LLMCore
@testable import MobileLLMUI

@MainActor
final class AvatarStoreTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = FileManager.default.temporaryDirectory
            .appending(component: "avatar-store-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        super.tearDown()
    }

    func testBuiltinDefaultIsPresentAndUndeletable() {
        let store = AvatarStore(directory: tempRoot.appending(component: "avatars"))
        XCTAssertEqual(store.profiles.first?.id, AvatarProfile.builtinDefaultID)
        XCTAssertThrowsError(try store.delete(id: AvatarProfile.builtinDefaultID)) { error in
            XCTAssertEqual(error as? AvatarStoreError, .cannotDeleteBuiltin)
        }
    }

    func testAddReloadDeleteAndEraseAvatarAssets() throws {
        let dir = tempRoot.appending(component: "avatars")
        let sourceUSDZ = tempRoot.appending(component: "companion.usdz")
        let sourceMP4 = tempRoot.appending(component: "thinking.mp4")
        let badFile = tempRoot.appending(component: "bad.txt")
        try Data("usdz-stub".utf8).write(to: sourceUSDZ)
        try Data("mp4-stub".utf8).write(to: sourceMP4)
        try Data("bad".utf8).write(to: badFile)

        let store = AvatarStore(directory: dir)
        XCTAssertThrowsError(try store.addProfile(name: "Bad", modelSourceURL: badFile)) { error in
            XCTAssertEqual(error as? AvatarStoreError, .unsupportedModelFormat("txt"))
        }

        let created = try store.addProfile(
            name: "  林溪  ",
            modelSourceURL: sourceUSDZ,
            thinkingVideoSourceURL: sourceMP4
        )
        XCTAssertEqual(created.name, "林溪")
        XCTAssertNotNil(store.modelURL(for: created))
        XCTAssertNotNil(store.thinkingVideoURL(for: created))

        let reloaded = AvatarStore(directory: dir)
        XCTAssertEqual(reloaded.profiles.count, 2)
        let loadedCustom = try XCTUnwrap(reloaded.profile(id: created.id))
        XCTAssertEqual(loadedCustom.name, "林溪")
        XCTAssertNotNil(reloaded.modelURL(for: loadedCustom))
        XCTAssertNotNil(reloaded.thinkingVideoURL(for: loadedCustom))

        var deletedIDs: [String] = []
        reloaded.onProfileDeleted = { deletedIDs.append($0) }
        try reloaded.delete(id: created.id)
        XCTAssertEqual(deletedIDs, [created.id])
        XCTAssertNil(reloaded.modelURL(for: loadedCustom))
        XCTAssertNil(reloaded.thinkingVideoURL(for: loadedCustom))

        _ = try reloaded.addProfile(name: "Temp", modelSourceURL: sourceUSDZ)
        try reloaded.eraseAllData()
        XCTAssertEqual(reloaded.profiles.map(\.id), [AvatarProfile.builtinDefaultID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testSettingsPersistenceAndResetIncludesAvatarFields() {
        let suite = "avatar-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults, fallbackDefaultModelID: "bonsai-8b", keychain: nil)
        settings.avatarPresentationMode = .avatar
        settings.avatarEngineKind = .remoteStream
        settings.selectedAvatarProfileID = "avatar:custom-1"
        settings.remoteAvatarBaseURL = "https://avatar.example.com"
        settings.remoteAvatarModelID = "ditto-v1"
        settings.localLipSyncModelPath = "/tmp/mouth.mlpackage"

        let reloaded = AppSettings(defaults: defaults, fallbackDefaultModelID: "bonsai-8b", keychain: nil)
        XCTAssertEqual(reloaded.avatarPresentationMode, .avatar)
        XCTAssertEqual(reloaded.avatarEngineKind, .remoteStream)
        XCTAssertEqual(reloaded.selectedAvatarProfileID, "avatar:custom-1")
        XCTAssertEqual(reloaded.remoteAvatarBaseURL, "https://avatar.example.com")
        XCTAssertEqual(reloaded.remoteAvatarModelID, "ditto-v1")
        XCTAssertEqual(reloaded.localLipSyncModelPath, "/tmp/mouth.mlpackage")

        XCTAssertNoThrow(try reloaded.resetForDataErase())
        XCTAssertEqual(reloaded.avatarPresentationMode, .orb)
        XCTAssertEqual(reloaded.avatarEngineKind, .builtin3D)
        XCTAssertEqual(reloaded.selectedAvatarProfileID, AvatarProfile.builtinDefaultID)
        XCTAssertEqual(reloaded.remoteAvatarBaseURL, "")
        XCTAssertEqual(reloaded.remoteAvatarModelID, "")
        XCTAssertEqual(reloaded.localLipSyncModelPath, "")
    }

    func testSelectProfileDoesNotOverwriteCloudOrSystemVoiceWithClonedID() throws {
        let suite = "avatar-voice-binding-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults, fallbackDefaultModelID: "bonsai-8b", keychain: nil)
        settings.ttsEngineKind = .cloudOpenAI
        settings.cloudTTSVoice = "nova"
        settings.ttsVoiceIdentifier = "com.apple.voice.compact.zh-CN.Tingting"

        let store = AvatarStore(directory: tempRoot.appending(component: "avatars"))
        let clonedVoiceID = ClonedVoiceProfile.voiceIDPrefix + UUID().uuidString
        let profile = try store.addProfile(
            name: "主播",
            preferredVoiceID: clonedVoiceID
        )

        let controller = AvatarController(store: store, settings: settings)
        controller.selectProfile(profile.id)

        XCTAssertEqual(settings.localMLXVoiceID, clonedVoiceID)
        XCTAssertEqual(settings.cloudTTSVoice, "nova")

        settings.ttsEngineKind = .appleSystem
        controller.selectProfile(profile.id)
        XCTAssertEqual(settings.ttsVoiceIdentifier, "com.apple.voice.compact.zh-CN.Tingting")
    }

    func testOversizedVideoIsRejectedBeforeCopy() throws {
        let oversizedURL = tempRoot.appending(component: "huge.mp4")
        FileManager.default.createFile(atPath: oversizedURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: oversizedURL)
        try handle.truncate(atOffset: UInt64(AvatarStore.maxVideoBytes) + 1024)
        try handle.close()

        let store = AvatarStore(directory: tempRoot.appending(component: "avatars"))
        XCTAssertThrowsError(try store.addProfile(name: "Huge", thinkingVideoSourceURL: oversizedURL)) { error in
            XCTAssertEqual(error as? AvatarStoreError, .fileTooLarge(limitMB: 50))
        }
    }

    func testPortraitImageImportReloadAndRemoval() throws {
        let dir = tempRoot.appending(component: "avatars")
        let goodPortrait = tempRoot.appending(component: "ai-girl.png")
        let badPortrait = tempRoot.appending(component: "not-image.gif")
        try Data("png-stub".utf8).write(to: goodPortrait)
        try Data("gif-stub".utf8).write(to: badPortrait)

        let store = AvatarStore(directory: dir)
        XCTAssertThrowsError(try store.addProfile(name: "BadImg", portraitSourceURL: badPortrait)) { error in
            XCTAssertEqual(error as? AvatarStoreError, .unsupportedImageFormat("gif"))
        }

        let created = try store.addProfile(name: "小墨", portraitSourceURL: goodPortrait)
        XCTAssertTrue(created.hasPortraitImage)
        let savedURL = try XCTUnwrap(store.portraitURL(for: created))
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))

        let reloaded = AvatarStore(directory: dir)
        let loadedProfile = try XCTUnwrap(reloaded.profile(id: created.id))
        XCTAssertNotNil(reloaded.portraitURL(for: loadedProfile))

        try reloaded.removePortraitImage(profileID: created.id)
        let afterRemoval = try XCTUnwrap(reloaded.profile(id: created.id))
        XCTAssertFalse(afterRemoval.hasPortraitImage)
        XCTAssertNil(reloaded.portraitURL(for: afterRemoval))
    }
}
