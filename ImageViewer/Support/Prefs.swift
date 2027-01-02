import Foundation
import SwiftUI

/// UserDefaults keys shared by `@AppStorage` (Settings UI) and `Prefs` (model code).
nonisolated enum PrefKey {
    static let wrapAround = "wrapAround"
    static let upDownNavigates = "upDownNavigates"
    static let spaceAdvances = "spaceAdvances"
    static let includeSubfolders = "includeSubfolders"
    static let showHiddenFiles = "showHiddenFiles"
    static let canvasBackground = "canvasBackground"
    static let extendMethod = "extendMethod"
    static let removalMethod = "removalMethod"
    static let removalBrush = "removalBrush"
    static let selectionBrush = "selectionBrush"
    static let shadowBrush = "shadowBrush"
    static let reflectionBrush = "reflectionBrush"
    static let selectionLook = "selectionLook"
    static let cloneHeals = "cloneHeals"
    static let reflectionSelects = "reflectionSelects"
    static let checkerboard = "checkerboardForTransparency"
    static let upscaleSmallImages = "upscaleSmallImages"
    static let aiEnhanceEnlarged = "aiEnhanceEnlarged"
    static let pixelatedZoom = "pixelatedZoom"
    static let hdrEnabled = "hdrEnabled"
    static let liveTextEnabled = "liveTextEnabled"
    static let slideshowInterval = "slideshowInterval"
    static let advanceAfterFlag = "advanceAfterFlag"
    static let trashOriginalOnSave = "trashOriginalOnSave"
    static let confirmOverwrite = "confirmOverwrite"
    static let exportFormat = "exportFormat"
    static let exportQuality = "exportQuality"
    static let exportMetadata = "exportMetadata"
    static let gridThumbnailSize = "gridThumbnailSize"
    static let showFilmstrip = "showFilmstrip"
    static let showGridLabels = "showGridLabels"
    static let autoDescribe = "autoDescribe"
    static let lookUpPlaces = "lookUpPlaces"
    static let wikipediaNotes = "wikipediaNotes"
    static let recentFolders = "recentFolders"
    static let lastViewedFiles = "lastViewedFiles"
    static let stackFronts = "stackFronts"
    static let lastImportFolder = "lastImportFolder"
    static let photosEditFiles = "photosEditFiles"
    static let remindOfKeptEdits = "remindOfKeptEdits"
    static let reopenWindows = "reopenWindows"
    static let openWindows = "openWindows"
    static let newImageShape = "newImageShape"
    static let sortKey = "sortKey"
    static let sortAscending = "sortAscending"
    static let stackCopies = "stackCopies"
    static let stacksByOriginal = "stacksByOriginal"
    static let blackAndWhite = "blackAndWhite"
    static let fixBlur = "fixBlur"
    static let checkForUpdates = "CheckForUpdates"
    static let lastUpdateCheck = "LastUpdateCheck"
    static let skippedVersion = "SkippedVersion"
    static let upscaledAnimationFormat = "upscaledAnimationFormat"
}

nonisolated enum CanvasBackground: String, CaseIterable, Identifiable {
    case black, dark, gray, light, white, window

    var id: String { rawValue }

    var title: String {
        switch self {
        case .black: "Black"
        case .dark: "Dark Gray"
        case .gray: "Gray"
        case .light: "Light Gray"
        case .white: "White"
        case .window: "Match Window"
        }
    }

    var nsColor: NSColor {
        switch self {
        case .black: .black
        case .dark: NSColor(white: 0.11, alpha: 1)
        case .gray: NSColor(white: 0.45, alpha: 1)
        case .light: NSColor(white: 0.85, alpha: 1)
        case .white: .white
        case .window: .windowBackgroundColor
        }
    }
}

/// What makes a new picture: whether it saves it as a copy, stacked on the original (the default), or puts it
/// in place of the image (Settings ▸ Editing ▸ Copies).
nonisolated enum CopyOperation: String, CaseIterable, Identifiable, Sendable {
    case upscale, colorize, blackAndWhite, fixBlur, extend, removeObjects, changeObjects, cloneHeal, removeShadows, removeReflections, adjustObjects

    var id: String { rawValue }
    var key: String { "makesCopy." + rawValue }

    var title: String {
        switch self {
        case .upscale: "Upscale with AI"
        case .colorize: "Colorize"
        case .blackAndWhite: "Black & White"
        case .fixBlur: "Fix Blur"
        case .extend: "Extend"
        case .removeObjects: "Remove Objects"
        case .changeObjects: "Change Objects"
        case .cloneHeal: "Clone & Heal"
        case .removeShadows: "Remove Shadows"
        case .removeReflections: "Remove Reflections"
        case .adjustObjects: "Adjust Objects"
        }
    }
}

/// Typed, thread-safe accessors for preferences used outside of SwiftUI views.
nonisolated enum Prefs {
    private static var d: UserDefaults { .standard }

    private static func bool(_ key: String, _ fallback: Bool) -> Bool {
        d.object(forKey: key) as? Bool ?? fallback
    }

    static var wrapAround: Bool { bool(PrefKey.wrapAround, true) }
    static var upDownNavigates: Bool { bool(PrefKey.upDownNavigates, true) }
    static var spaceAdvances: Bool { bool(PrefKey.spaceAdvances, true) }
    static var includeSubfolders: Bool { bool(PrefKey.includeSubfolders, false) }
    static var showHiddenFiles: Bool { bool(PrefKey.showHiddenFiles, false) }
    static var checkerboard: Bool { bool(PrefKey.checkerboard, true) }
    static var aiEnhanceEnlarged: Bool { bool(PrefKey.aiEnhanceEnlarged, false) }
    static var pixelatedZoom: Bool { bool(PrefKey.pixelatedZoom, false) }
    static var hdrEnabled: Bool { bool(PrefKey.hdrEnabled, true) }
    static var liveTextEnabled: Bool { bool(PrefKey.liveTextEnabled, true) }
    static var advanceAfterFlag: Bool { bool(PrefKey.advanceAfterFlag, true) }
    static var trashOriginalOnSave: Bool { bool(PrefKey.trashOriginalOnSave, true) }
    static var confirmOverwrite: Bool { bool(PrefKey.confirmOverwrite, true) }
    /// Quitting with unsaved edits to files (kept for next time) asks first.
    static var remindOfKeptEdits: Bool { bool(PrefKey.remindOfKeptEdits, true) }
    /// Launching reopens the windows that were open at quit.
    static var reopenWindows: Bool { bool(PrefKey.reopenWindows, true) }
    static var showFilmstrip: Bool { bool(PrefKey.showFilmstrip, true) }
    static var autoDescribe: Bool { bool(PrefKey.autoDescribe, false) }
    /// Where a photo was taken is named from its GPS by Apple Maps (Info, Describe).
    static var lookUpPlaces: Bool { bool(PrefKey.lookUpPlaces, true) }
    /// Describe also reads Wikipedia's first lines about places near it.
    static var wikipediaNotes: Bool { bool(PrefKey.wikipediaNotes, false) }
    static var stackCopies: Bool { bool(PrefKey.stackCopies, true) }
    static var stacksByOriginal: Bool { bool(PrefKey.stacksByOriginal, true) }
    static func makesCopy(_ operation: CopyOperation) -> Bool { bool(operation.key, true) }
    /// What an upscaled animation is saved as.
    static var upscaledAnimationFormat: Animation.Container {
        Animation.Container(rawValue: d.string(forKey: PrefKey.upscaledAnimationFormat) ?? "") ?? .gif
    }

    static var canvasBackground: CanvasBackground {
        CanvasBackground(rawValue: d.string(forKey: PrefKey.canvasBackground) ?? "") ?? .dark
    }

    static var slideshowInterval: Double {
        let v = d.double(forKey: PrefKey.slideshowInterval)
        return v > 0 ? v : 4
    }

    static var exportQuality: Double {
        let v = d.double(forKey: PrefKey.exportQuality)
        return v > 0 ? v : 0.88
    }

    static func setBool(_ value: Bool, _ key: String) { set(value, key) }

    /// How Extend fills a new frame: the last one chosen, else Generate when its model is installed.
    static var preferredExtendMethod: ExtendMethod {
        let chosen = d.string(forKey: PrefKey.extendMethod).flatMap(ExtendMethod.init(rawValue:))
        let method = chosen ?? (GenerativeModel.isInstalled ? .generate : .match)
        return method == .generate && !GenerativeModel.isInstalled ? .match : method
    }

    /// How Remove Objects fills: the last one chosen, else Erase when its model is installed.
    static var preferredRemovalMethod: RemovalMethod {
        let chosen = d.string(forKey: PrefKey.removalMethod).flatMap(RemovalMethod.init(rawValue:))
        let method = chosen ?? .erase
        return method.isAvailable ? method : (RemovalMethod.erase.isAvailable ? .erase : .match)
    }

    /// The folder File ▸ Import from Photos… last copied into, if it's still there.
    static var lastImportFolder: URL? {
        guard let path = d.string(forKey: PrefKey.lastImportFolder) else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Clone & Heal blends what it copies into where it goes (Heal), rather than copying it as it is.
    static var cloneHeals: Bool { bool(PrefKey.cloneHeals, true) }
    /// Remove Reflections takes off a reflection selected itself (not the glass painted over).
    static var reflectionSelects: Bool { bool(PrefKey.reflectionSelects, false) }

    /// Remove Objects' brush diameter, in points on screen.
    static var removalBrush: Double {
        let v = d.double(forKey: PrefKey.removalBrush)
        return v > 0 ? v : 40
    }

    /// Remove Shadows' brush diameter, in points on screen.
    static var shadowBrush: Double {
        let v = d.double(forKey: PrefKey.shadowBrush)
        return v > 0 ? v : 60
    }

    /// Remove Reflections' brush diameter, in points on screen (big: it paints over windows).
    static var reflectionBrush: Double {
        let v = d.double(forKey: PrefKey.reflectionBrush)
        return v > 0 ? v : 60
    }

    /// Select Object's brush diameter, in points on screen, and how it shows the selection.
    static var selectionBrush: Double {
        let v = d.double(forKey: PrefKey.selectionBrush)
        return v > 0 ? v : 24
    }

    static var selectionLook: ObjectSelection.Look {
        d.string(forKey: PrefKey.selectionLook).flatMap(ObjectSelection.Look.init(rawValue:)) ?? .dimmed
    }

    /// Saves a preference, except in debug-hook runs (screenshots, `-debugExtend`), which share the
    /// user's preferences domain and must leave it as it was. (The self-test saves and restores.)
    static func set(_ value: Any?, _ key: String) {
        guard !DebugHooks.isActive else { return }
        if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
    }
}

/// Recently opened folders, most recent first.
enum RecentFolders {
    static let maxCount = 12

    static var all: [URL] {
        let paths = UserDefaults.standard.stringArray(forKey: PrefKey.recentFolders) ?? []
        return paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func add(_ url: URL) {
        var paths = UserDefaults.standard.stringArray(forKey: PrefKey.recentFolders) ?? []
        paths.removeAll { $0 == url.path }
        paths.insert(url.path, at: 0)
        Prefs.set(Array(paths.prefix(maxCount)), PrefKey.recentFolders)
    }

    static func clear() {
        Prefs.set(nil, PrefKey.recentFolders)
    }
}

/// Which copy each stack in a folder shows (the one last viewed or made), so it still does when the folder is
/// opened again. Kept by path relative to the folder, for up to `maxFolders` folders (past that, another folder's
/// are dropped).
enum StackFronts {
    static let maxFolders = 100

    static func load(in folder: URL) -> [URL: URL] {
        let all = UserDefaults.standard.dictionary(forKey: PrefKey.stackFronts) as? [String: [String: String]] ?? [:]
        var fronts: [URL: URL] = [:]
        for (root, front) in all[folder.standardizedFileURL.path] ?? [:] {
            fronts[folder.appendingPathComponent(root).standardizedFileURL] = folder.appendingPathComponent(front).standardizedFileURL
        }
        return fronts
    }

    static func save(_ fronts: [URL: URL], in folder: URL) {
        var all = UserDefaults.standard.dictionary(forKey: PrefKey.stackFronts) as? [String: [String: String]] ?? [:]
        let base = folder.standardizedFileURL.path + "/"
        func relative(_ url: URL) -> String? {
            let path = url.standardizedFileURL.path
            return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : nil
        }
        var map: [String: String] = [:]
        for (root, front) in fronts {
            if let r = relative(root), let f = relative(front) { map[r] = f }
        }
        let key = folder.standardizedFileURL.path
        guard all[key] ?? [:] != map else { return }
        all[key] = map.isEmpty ? nil : map
        if all.count > maxFolders { all.removeValue(forKey: all.keys.first { $0 != key } ?? key) }
        Prefs.set(all, PrefKey.stackFronts)
    }
}

/// Remembers the last image viewed in each folder so reopening a folder resumes there.
enum LastViewed {
    static func file(in folder: URL) -> URL? {
        let map = UserDefaults.standard.dictionary(forKey: PrefKey.lastViewedFiles) as? [String: String] ?? [:]
        guard let name = map[folder.standardizedFileURL.path] else { return nil }
        return folder.appendingPathComponent(name)
    }

    static func remember(_ file: URL, in folder: URL) {
        var map = UserDefaults.standard.dictionary(forKey: PrefKey.lastViewedFiles) as? [String: String] ?? [:]
        let rel = file.path.hasPrefix(folder.path + "/") ? String(file.path.dropFirst(folder.path.count + 1)) : file.lastPathComponent
        map[folder.standardizedFileURL.path] = rel
        if map.count > 300 { map.removeAll() }
        Prefs.set(map, PrefKey.lastViewedFiles)
    }
}

/// Where the app keeps files that outlive a launch (pending edits, background pictures, Extend fills).
/// Self-tests get a private temporary folder so they never touch the user's data.
nonisolated enum AppStorageLocation {
    static let isIsolated: Bool = {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("-selfTest") || args.contains("-extendTest") || DebugHooks.isActive
    }()

    private static let isolatedPrefix = "ImageViewerSelfTestSupport-"

    static let support: URL = {
        if isIsolated {
            return FileManager.default.temporaryDirectory.appendingPathComponent(isolatedPrefix + "\(ProcessInfo.processInfo.processIdentifier)")
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "ImageViewer")
    }()

    /// Installed models: the real Application Support folder, even for isolated test runs and test copies
    /// with another bundle ID, since they're large, only read, and shared by every build.
    static var models: URL {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["AOK_MODELS_DIR"] { return URL(fileURLWithPath: override) }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(LegacyMigration.newID).appendingPathComponent("Models")
    }

    /// Deletes isolated (test run) storage whose process has quit.
    static func removeStaleIsolatedFolders() {
        let temp = FileManager.default.temporaryDirectory
        let names = (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? []
        for name in names where name.hasPrefix(isolatedPrefix) {
            guard let pid = Int32(name.dropFirst(isolatedPrefix.count)), pid != ProcessInfo.processInfo.processIdentifier,
                  kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: temp.appendingPathComponent(name))
        }
    }
}

/// Debug-only launch switches for looking at UI states without driving the app.
nonisolated enum DebugHooks {
    /// `-debugExtend`: open the first image straight into the Crop tool, extending to 16:9.
    static let extendOnLaunch: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-debugExtend")
        #else
        false
        #endif
    }()
    /// With `-debugExtend`, `-debugGenerate` also switches the fill to Generate.
    static let generateOnLaunch: Bool = extendOnLaunch && ProcessInfo.processInfo.arguments.contains("-debugGenerate")
    /// With `-debugExtend`, `-debugSample` also turns the sample area on.
    static let sampleOnLaunch: Bool = extendOnLaunch && ProcessInfo.processInfo.arguments.contains("-debugSample")
    /// `-debugSeed 3` and `-debugSetting "a snowy forest"`: the variation Generate starts from, and the words
    /// it continues the photo with, which otherwise differ from launch to launch. For retaking a screenshot.
    static let extendSeed: UInt64? = value(after: "-debugSeed").flatMap { UInt64($0) }
    static let extendSetting: String? = value(after: "-debugSetting")
    /// `-debugScene viewer|grid|adjust|intelligence|background`: puts the first window in that state, for
    /// the Guide's screenshots. `-debugAppearance light|dark` and `-debugWindowSize 1280x800` go with it.
    static let scene: String? = value(after: "-debugScene")
    static let appearance: String? = value(after: "-debugAppearance")
    static let windowSize: CGSize? = value(after: "-debugWindowSize").flatMap { text in
        let parts = text.split(separator: "x").compactMap { Double($0) }
        return parts.count == 2 ? CGSize(width: parts[0], height: parts[1]) : nil
    }
    /// `-debugPoint 0.2,0.85`: where a scene that clicks the picture clicks it (from the top left, 0...1).
    static let point: CGPoint? = value(after: "-debugPoint").flatMap { text in
        let parts = text.split(separator: ",").compactMap { Double($0) }
        return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
    }
    /// `-debugLibrary 100000`: how many photos `-debugScene library` makes up.
    static let librarySize: Int = value(after: "-debugLibrary").flatMap { Int($0) } ?? 50_000
    /// `-debugKeys <folder>`: presses the keyboard shortcuts and checks what they did (`KeyTest`).
    static let keyTestFolder: String? = value(after: "-debugKeys")
    /// Any debug hook: such runs use isolated storage and don't save preferences.
    static let isActive: Bool = extendOnLaunch || scene != nil || keyTestFolder != nil
        || ProcessInfo.processInfo.arguments.contains("-extendTest")

    private static func value(after flag: String) -> String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
        #else
        return nil
        #endif
    }
}
