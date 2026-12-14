import XCTest

@testable import Flow2

/// `AppConfiguration.init(from:)` reads every layout the app has ever written, from version 1 to 8,
/// and a silent regression there rewrites somebody's shortcuts or translation languages without
/// anything looking broken. These pin the decisions down.
final class AppConfigurationTests: XCTestCase {
    @MainActor
    func testInstallPromptOnlyOffersForNonInstalledReleaseLocations() {
        let home = URL(fileURLWithPath: "/Users/test")
        for path in ["/Applications/Flow2.app", "/Users/test/Applications/Flow2.app",
                     "/tmp/.deriveddata/Build/Products/Debug/Flow2.app",
                     "/Users/test/Library/Developer/Xcode/DerivedData/Flow2/Build/Products/Release/Flow2.app",
                     "/tmp/custom/Build/Products/Debug/Flow2.app"] {
            XCTAssertFalse(ApplicationInstaller.shouldOffer(for: URL(fileURLWithPath: path), home: home), path)
        }
        for path in ["/Users/test/Downloads/Flow2.app", "/Volumes/Flow2/Flow2.app",
                     "/Users/test/Desktop/Flow2.app", "/Applications-other/Flow2.app"] {
            XCTAssertTrue(ApplicationInstaller.shouldOffer(for: URL(fileURLWithPath: path), home: home), path)
        }
    }

    private func decode(_ json: String) throws -> AppConfiguration {
        try JSONDecoder().decode(AppConfiguration.self, from: Data(json.utf8))
    }

    // MARK: - Hot key migration

    func testDefaultShortcutsMatchPushToTalkBindings() throws {
        for configuration in [AppConfiguration(), try decode("{}"), try decode(#"{ "configVersion": 11 }"#)] {
            XCTAssertEqual(configuration.translateHotKey, .controlSpace)
            XCTAssertEqual(configuration.dictateHotKey, .controlOptionSpace)
            XCTAssertEqual(configuration.smartHotKey, .optionCommandSpace)
        }
    }

    func testSavedSpaceShortcutsRemainExplicitChoices() throws {
        let configuration = try decode("""
        {
          "configVersion": 11,
          "translateHotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 4 },
          "dictateHotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 6 }
        }
        """)
        XCTAssertEqual(configuration.translateHotKey, .controlSpace)
        XCTAssertEqual(configuration.dictateHotKey, .controlOptionSpace)
    }

    func testAdditionalShortcutsKeepOriginalBindingsAndCanBeDisabledSeparately() throws {
        var configuration = try decode(#"{ "configVersion": 11 }"#)
        XCTAssertEqual(configuration.hotKeyBindings, [
            HotKeyBinding(shortcut: .controlOptionSpace, mode: .dictate),
            HotKeyBinding(shortcut: .controlSpace, mode: .translate),
            HotKeyBinding(shortcut: .optionCommandSpace, mode: .smart),
            HotKeyBinding(shortcut: .rightControl, mode: .dictate),
            HotKeyBinding(shortcut: .rightCommand, mode: .translate)
        ])
        configuration.rightControlDictation = false
        configuration.dictateHotKey = .shiftCommandSpace
        let restored = try JSONDecoder().decode(AppConfiguration.self, from: JSONEncoder().encode(configuration))
        XCTAssertEqual(restored.shortcutLabel(for: .dictate), "⇧⌘Space")
        XCTAssertEqual(restored.shortcutLabel(for: .translate), "⌃Space or Right Command")
        XCTAssertEqual(configuration, restored)
        configuration.rightCommandTranslation = false
        XCTAssertEqual(configuration.hotKeyBindings.count, 3)
    }

    func testRightCommandInheritsOldToggleAndOnlyWritesNewPreference() throws {
        let disabled = try decode(#"{ "rightShiftTranslation": false }"#)
        XCTAssertFalse(disabled.rightCommandTranslation)
        XCTAssertEqual(disabled.shortcutLabel(for: .translate), "⌃Space")
        let data = try JSONEncoder().encode(disabled)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["rightShiftTranslation"])
        XCTAssertEqual(json["rightCommandTranslation"] as? Bool, false)

        let enabled = try decode(#"{ "rightShiftTranslation": false, "rightCommandTranslation": true }"#)
        XCTAssertEqual(enabled.shortcutLabel(for: .translate), "⌃Space or Right Command")
    }

    func testTranslatingMainShortcutBecomesTheTranslateMode() throws {
        let configuration = try decode("""
        {
          "configVersion": 6,
          "autoTranslateRussianToEnglish": true,
          "enableNoTranslateHotKey": true,
          "hotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 4 },
          "noTranslateHotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 9 }
        }
        """)

        XCTAssertEqual(configuration.translateHotKey, .controlSpace)
        XCTAssertEqual(configuration.dictateHotKey, .shiftCommandSpace)
    }

    func testNonTranslatingMainShortcutBecomesThePlainMode() throws {
        let configuration = try decode("""
        {
          "configVersion": 6,
          "autoTranslateRussianToEnglish": false,
          "hotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 4 },
          "noTranslateHotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 9 }
        }
        """)

        XCTAssertEqual(configuration.dictateHotKey, .controlSpace)
        XCTAssertEqual(configuration.translateHotKey, .shiftCommandSpace)
    }

    /// The second shortcut used to be opt-in. Both modes exist unconditionally now, so a disabled
    /// one still has to come back reachable rather than leaving a mode with no way to trigger it.
    func testDisabledSecondShortcutStillYieldsTwoReachableModes() throws {
        let configuration = try decode("""
        {
          "configVersion": 6,
          "autoTranslateRussianToEnglish": true,
          "enableNoTranslateHotKey": false,
          "hotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 4 },
          "noTranslateHotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 9 }
        }
        """)

        XCTAssertEqual(configuration.translateHotKey, .controlSpace)
        XCTAssertEqual(configuration.dictateHotKey, .shiftCommandSpace)
        XCTAssertNotEqual(configuration.dictateHotKey, configuration.translateHotKey)
    }

    func testCollidingShortcutsAreSeparated() throws {
        let configuration = try decode("""
        {
          "configVersion": 6,
          "autoTranslateRussianToEnglish": true,
          "hotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 4 },
          "noTranslateHotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 4 }
        }
        """)

        XCTAssertEqual(configuration.translateHotKey, .controlSpace)
        XCTAssertNotEqual(configuration.dictateHotKey, configuration.translateHotKey)
    }

    func testLegacyPresetAndPronunciationDictionaryAreMigrated() throws {
        let configuration = try decode("""
        {
          "apiKey": "k",
          "editingModel": "gpt-5.4-mini",
          "hotKeyPreset": "optionCommandSpace",
          "pronunciationDictionary": [
            { "preferred": "Flow2" },
            { "preferred": "flow2" },
            { "preferred": "   " }
          ]
        }
        """)

        XCTAssertEqual(configuration.dictateHotKey, .optionCommandSpace)
        XCTAssertNotEqual(configuration.translateHotKey, configuration.dictateHotKey)
        XCTAssertEqual(configuration.translationModel, .gpt6Sol, "a legacy model should map to its current equivalent")
        XCTAssertEqual(configuration.preferredTerms, ["Flow2"], "terms differing only in case are one term")
    }

    func testRetiredModelsMapToTheCurrentGenerationByRole() throws {
        let cases: [(String, TranslationModelPreset)] = [
            ("gpt-5.6-luna", .gpt6Luna),
            ("gpt-5.6-terra", .gpt6Sol),
            // The trap: GPT-6 kept the name `Sol` for a lower tier, so matching by name would move
            // someone off the best model without anything looking wrong.
            ("gpt-5.6-sol", .gpt6Astra)
        ]

        for (stored, expected) in cases {
            let configuration = try decode(#"{ "configVersion": 10, "translationModel": "\#(stored)" }"#)
            XCTAssertEqual(configuration.translationModel, expected, "\(stored) should map to \(expected.rawValue)")
        }
    }

    func testModelChosenOnTheCurrentVersionIsKept() throws {
        let configuration = try decode(#"{ "configVersion": 11, "translationModel": "gpt-6-astra" }"#)

        XCTAssertEqual(configuration.translationModel, .gpt6Astra)
    }

    /// `allCases` is what the Settings picker lists, so a retired model reaching it would offer a
    /// model the app no longer intends to send.
    func testOnlyCurrentModelsAreOfferedForSelection() {
        XCTAssertEqual(TranslationModelPreset.latest.map(\.rawValue),
                       ["gpt-6-luna", "gpt-6.1-terra", "gpt-6.2-sol", "gpt-6.3-astra"])
        XCTAssertEqual(TranslationModelPreset.previous.map(\.rawValue),
                       ["gpt-6.1-sol", "gpt-6-sol", "gpt-6.2-astra", "gpt-6-astra"])
        XCTAssertEqual(AppConfiguration.defaultTranslationModel, .gpt6Luna)

        for preset in TranslationModelPreset.allCases {
            XCTAssertEqual(preset.currentEquivalent, preset, "\(preset.rawValue) should be its own equivalent")
            XCTAssertFalse(preset.displayName.contains("Legacy"), "\(preset.rawValue) should not be labelled legacy")
        }

        XCTAssertTrue(TranslationModelPreset.allCases.contains(AppConfiguration.defaultTranslationModel),
                      "the default must be selectable")
    }

    func testEverySelectableModelSurvivesConfigurationRoundTrip() throws {
        for preset in TranslationModelPreset.allCases {
            var configuration = AppConfiguration()
            configuration.translationModel = preset
            let data = try JSONEncoder().encode(configuration)
            let restored = try JSONDecoder().decode(AppConfiguration.self, from: data)
            XCTAssertEqual(restored, configuration, preset.rawValue)
        }
    }

    // MARK: - Languages

    func testConfigurationsPredatingLanguagesStayRussianToEnglish() throws {
        let configuration = try decode(#"{ "configVersion": 7, "translationModel": "gpt-5.6-terra" }"#)

        XCTAssertEqual(configuration.translationSourceLanguage, .russian)
        XCTAssertEqual(configuration.translationTargetLanguage, .english)
    }

    func testStoredLanguagesAreKept() throws {
        let configuration = try decode("""
        {
          "configVersion": 8,
          "translationSourceLanguage": "es",
          "translationTargetLanguage": "de"
        }
        """)

        XCTAssertEqual(configuration.translationSourceLanguage, .spanish)
        XCTAssertEqual(configuration.translationTargetLanguage, .german)
    }

    func testAbsentSourceLanguageMeansAnyLanguage() throws {
        let configuration = try decode(#"{ "configVersion": 8, "translationTargetLanguage": "ja" }"#)

        XCTAssertNil(configuration.translationSourceLanguage)
        XCTAssertEqual(configuration.translationTargetLanguage, .japanese)
    }

    /// An empty document is not an old configuration, and treating it as one used to flip both the
    /// shortcuts and the source language relative to a genuine first launch.
    func testEmptyDocumentDecodesToFirstLaunchDefaults() throws {
        let decoded = try decode("{}")
        let fresh = AppConfiguration()

        XCTAssertEqual(decoded.translateHotKey, fresh.translateHotKey)
        XCTAssertEqual(decoded.dictateHotKey, fresh.dictateHotKey)
        XCTAssertEqual(decoded.translationSourceLanguage, fresh.translationSourceLanguage)
        XCTAssertEqual(decoded.translationTargetLanguage, fresh.translationTargetLanguage)
    }

    func testFirstLaunchStartsOnAnyLanguage() {
        XCTAssertNil(AppConfiguration().translationSourceLanguage)
        XCTAssertEqual(AppConfiguration().translationTargetLanguage, .english)
    }

    // MARK: - Round trip

    func testEncodingThenDecodingPreservesEverything() throws {
        var original = AppConfiguration()
        original.translationModel = .gpt56Sol
        original.translationSourceLanguage = .korean
        original.translationTargetLanguage = .hindi
        original.preferredTerms = ["Flow2", "iTerm2"]
        original.translateHotKey = .optionCommandSpace
        original.dictateHotKey = .controlOptionSpace
        // Distinct on purpose: leaving Smart Dictate on a default that another mode has taken would
        // make this a test of the collision resolver rather than of the round trip.
        original.smartHotKey = .controlSpace
        original.launchAtLogin = true

        let restored = try JSONDecoder().decode(AppConfiguration.self, from: JSONEncoder().encode(original))

        XCTAssertEqual(restored, original)
    }

    func testAnyLanguageSurvivesARoundTrip() throws {
        var original = AppConfiguration()
        original.translationSourceLanguage = nil

        let restored = try JSONDecoder().decode(AppConfiguration.self, from: JSONEncoder().encode(original))

        XCTAssertNil(restored.translationSourceLanguage)
    }

    /// The key belongs to the keychain now, and an encoder that still emits it would quietly put a
    /// plaintext copy back on disk every time a setting changed.
    func testTheAPIKeyIsNeverEncoded() throws {
        var configuration = AppConfiguration()
        configuration.apiKey = "sk-secret"

        let encoded = String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self)

        XCTAssertFalse(encoded.contains("sk-secret"))
        XCTAssertFalse(encoded.contains("apiKey"))
    }

    func testAStoredPlaintextKeyIsNotDecodedBackIntoTheConfiguration() throws {
        XCTAssertEqual(try decode(#"{ "configVersion": 8, "apiKey": "sk-old" }"#).apiKey, "")
    }

    func testDecodingAlwaysReportsTheCurrentVersion() throws {
        XCTAssertEqual(try decode(#"{ "configVersion": 2 }"#).configVersion, AppConfiguration.currentConfigVersion)
    }

    // MARK: - Preferred terms

    func testPreferredTermsAreTrimmedDeduplicatedAndCompacted() throws {
        let configuration = try decode("""
        { "configVersion": 8, "preferredTerms": ["  Flow2  ", "", "FLOW2", "iTerm2", "   "] }
        """)

        XCTAssertEqual(configuration.preferredTerms, ["Flow2", "iTerm2"])
    }

    // MARK: - Shortcut helpers

    func testFallbackShortcutNeverReturnsOneAlreadyTaken() {
        for shortcut in [HotKeyShortcut.controlSpace, .shiftCommandSpace, .optionCommandSpace, .controlOptionSpace] {
            XCTAssertNotEqual(AppConfiguration.fallbackShortcut(avoiding: [shortcut]), shortcut)
        }
    }

    /// With three modes, "anything but this one" is no longer a safe answer: it could hand back the
    /// combination the third mode is holding, and one of them would stop responding.
    func testFallbackShortcutAvoidsEveryTakenCombination() {
        let taken: Set<HotKeyShortcut> = [.controlSpace, .shiftCommandSpace]

        XCTAssertFalse(taken.contains(AppConfiguration.fallbackShortcut(avoiding: taken)))
    }

    // MARK: - Smart Dictate

    /// A configuration written before Smart Dictate existed has no opinion about its shortcut, and
    /// the default may be one the user already assigned by hand.
    func testSmartDictateTakesTheDefaultWhenNothingClaimsIt() throws {
        let configuration = try decode(#"{ "configVersion": 9 }"#)

        XCTAssertEqual(configuration.smartHotKey, AppConfiguration.defaultSmartHotKey)
        XCTAssertEqual(Set([configuration.dictateHotKey, configuration.translateHotKey, configuration.smartHotKey]).count, 3)
    }

    func testSmartDictateMovesAsideWhenItsDefaultIsAlreadyInUse() throws {
        let configuration = try decode("""
        {
          "configVersion": 9,
          "translateHotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 3 },
          "dictateHotKey": { "keyCode": 49, "keyDisplay": "Space", "modifiers": 4 }
        }
        """)

        XCTAssertEqual(configuration.translateHotKey, .optionCommandSpace, "a shortcut the user chose is kept")
        XCTAssertEqual(configuration.dictateHotKey, .controlSpace)
        XCTAssertNotEqual(configuration.smartHotKey, .optionCommandSpace)
        XCTAssertEqual(Set([configuration.dictateHotKey, configuration.translateHotKey, configuration.smartHotKey]).count, 3)
    }

    func testEveryModeKeepsItsOwnShortcutThroughARoundTrip() throws {
        var original = AppConfiguration()
        original.translateHotKey = .controlSpace
        original.dictateHotKey = .shiftCommandSpace
        original.smartHotKey = .controlOptionSpace

        let restored = try JSONDecoder().decode(AppConfiguration.self, from: JSONEncoder().encode(original))

        XCTAssertEqual(restored.smartHotKey, .controlOptionSpace)
        XCTAssertEqual(restored, original)
    }

    func testTheShortcutLookupCoversSmartDictate() {
        var configuration = AppConfiguration()
        configuration.smartHotKey = .controlOptionSpace

        XCTAssertEqual(configuration.hotKey(for: .smart), .controlOptionSpace)
    }

    func testShortcutLookupMatchesTheStoredPair() {
        var configuration = AppConfiguration()
        configuration.dictateHotKey = .optionCommandSpace
        configuration.translateHotKey = .controlOptionSpace

        XCTAssertEqual(configuration.hotKey(for: .dictate), .optionCommandSpace)
        XCTAssertEqual(configuration.hotKey(for: .translate), .controlOptionSpace)
    }

    func testDisplayNameOrdersModifiersConsistently() {
        XCTAssertEqual(HotKeyShortcut.controlSpace.displayName, "⌃Space")
        XCTAssertEqual(HotKeyShortcut.shiftCommandSpace.displayName, "⇧⌘Space")
        XCTAssertEqual(HotKeyShortcut.optionCommandSpace.displayName, "⌥⌘Space")
    }
}
