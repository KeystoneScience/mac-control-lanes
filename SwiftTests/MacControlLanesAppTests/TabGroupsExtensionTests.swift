import Foundation
import MCLContracts
import Testing
@testable import MacControlLanesApp

@Suite struct TabGroupsExtensionTests {
    private let manager = FileManager.default

    private func temporaryDirectory() throws -> URL {
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func countsEnabledProfilesOnceWithoutChangingPreferences() throws {
        let root = try temporaryDirectory(); defer { try? manager.removeItem(at: root) }
        let fixtures: [(String, String, String)] = [
            ("Default", "Secure Preferences", #"{"state":1}"#), ("Default", "Preferences", "{}"),
            ("Profile 1", "Preferences", #"{"disable_reasons":[]}"#),
            ("Profile 2", "Secure Preferences", #"{"state":0}"#), ("Profile 2", "Preferences", #"{"state":1}"#),
            ("Profile 3", "Preferences", #"{"state":1,"disable_reasons":[32]}"#),
            ("Archived", "Preferences", "{}"), ("System Profile", "Preferences", "{}")]
        for (profile, name, entry) in fixtures {
            let directory = root.appendingPathComponent(profile)
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let content = #"{"extensions":{"settings":{"\#(MCLConstants.tabGroupsExtensionID)":\#(entry)}}}"#
            try Data(content.utf8).write(to: directory.appendingPathComponent(name))
        }
        let prefs = root.appendingPathComponent("Default/Preferences"), before = try Data(contentsOf: prefs)
        let empty = root.appendingPathComponent("Profile 4")
        try manager.createDirectory(at: empty, withIntermediateDirectories: false)
        try Data("invalid".utf8).write(to: empty.appendingPathComponent("Preferences"))
        try Data(#"{"profile":{"info_cache":{"Default":{},"Profile 1":{},"Profile 2":{},"Profile 3":{},"Profile 4":{}}}}"#.utf8)
            .write(to: root.appendingPathComponent("Local State"))
        #expect(TabGroupsExtensionStatus.inspect(chromeRoot: root) == .init(loaded: 2, profiles: 5))
        #expect(try Data(contentsOf: prefs) == before)
        try manager.removeItem(at: root.appendingPathComponent("Local State"))
        #expect(TabGroupsExtensionStatus.inspect(chromeRoot: root) == .init(loaded: 3, profiles: 6))
        #expect(TabGroupsExtensionStatus.inspect(chromeRoot: root.appendingPathComponent("absent")) == .init())
    }

    @Test func setupCopiesOnlyPayloadWithExpectedModesAndPreservesExistingFiles() throws {
        let root = try temporaryDirectory(); defer { try? manager.removeItem(at: root) }
        let resources = root.appendingPathComponent("Resources"), source = resources.appendingPathComponent("tab-groups-extension")
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        for name in ["manifest.json", "background.js", "ignored.txt"] {
            try Data(name.utf8).write(to: source.appendingPathComponent(name))
        }
        let folder = try TabGroupsExtensionStatus.prepareFolder(home: root, resources: resources)
        func mode(_ url: URL) throws -> Int? { try manager.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        #expect(try mode(folder) == 0o700)
        #expect(try manager.contentsOfDirectory(atPath: folder.path).sorted() == ["background.js", "manifest.json"])
        for name in ["background.js", "manifest.json"] {
            let file = folder.appendingPathComponent(name)
            #expect(try mode(file) == 0o644)
            #expect(try Data(contentsOf: file) == Data(name.utf8))
        }
        #expect(try TabGroupsExtensionStatus.prepareFolder(home: root, resources: nil) == folder)
        let manifest = folder.appendingPathComponent("manifest.json"), worker = folder.appendingPathComponent("background.js")
        try manager.removeItem(at: manifest)
        #expect(try TabGroupsExtensionStatus.prepareFolder(home: root, resources: resources) == folder)
        #expect(try Data(contentsOf: manifest) == Data("manifest.json".utf8))
        try manager.removeItem(at: manifest)
        try Data("preexisting".utf8).write(to: worker)
        #expect(throws: (any Error).self) { try TabGroupsExtensionStatus.prepareFolder(home: root, resources: resources) }
        #expect(!manager.fileExists(atPath: manifest.path))
        #expect(try Data(contentsOf: worker) == Data("preexisting".utf8))
        try manager.createSymbolicLink(at: manifest, withDestinationURL: worker)
        #expect(throws: (any Error).self) { try TabGroupsExtensionStatus.prepareFolder(home: root, resources: resources) }
        try manager.removeItem(at: folder)
        try manager.createSymbolicLink(at: folder, withDestinationURL: source)
        #expect(throws: (any Error).self) { try TabGroupsExtensionStatus.prepareFolder(home: root, resources: resources) }
    }
}
