import Carbon
import Foundation
import IOKit
import IOKit.usb

// MARK: - Configuration Model

struct DeviceAction: Decodable {
    let keyboardLayout: String
    let scrollDirection: ScrollDirection
}

enum ScrollDirection: String, Decodable {
    case natural
    case standard

    var boolValue: Bool {
        switch self {
        case .natural:  return true
        case .standard: return false
        }
    }
}

struct Configuration: Decodable {
    let deviceName: String
    let onConnected: DeviceAction
    let onDisconnected: DeviceAction
}

// MARK: - Config Errors

enum ConfigError: LocalizedError {
    case fileNotFound(String)
    case missingKey(String)
    case emptyDeviceName
    case invalidValue(String)
    case malformedJSON(underlying: Error)

    var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "Config file not found at '\(path)'."
        case .missingKey(let key):
            return "Config is missing required key: '\(key)'."
        case .emptyDeviceName:
            return "Config key 'deviceName' is empty."
        case .invalidValue(let key):
            return "Config has an invalid value for '\(key)'."
        case .malformedJSON(let underlying):
            return "Failed to parse config JSON: \(underlying.localizedDescription)"
        }
    }
}

// MARK: - Logger

enum Log {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func info(_ message: String) {
        print("[\(formatter.string(from: Date()))] [INFO]  \(message)")
        fflush(stdout)
    }

    static func error(_ message: String) {
        fputs("[\(formatter.string(from: Date()))] [ERROR] \(message)\n", stderr)
    }
}

// MARK: - Configuration Loading

func loadConfiguration(at path: String) throws -> Configuration {
    guard FileManager.default.fileExists(atPath: path) else {
        throw ConfigError.fileNotFound(path)
    }

    let url = URL(fileURLWithPath: path)
    let data = try Data(contentsOf: url)

    do {
        let config = try JSONDecoder().decode(Configuration.self, from: data)
        guard !config.deviceName.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ConfigError.emptyDeviceName
        }
        return config
    } catch let decodingError as DecodingError {
        switch decodingError {
        case .keyNotFound(let key, _):
            throw ConfigError.missingKey(key.stringValue)
        case .dataCorrupted(let context) where !context.codingPath.isEmpty:
            // e.g. a scrollDirection that is neither "natural" nor "standard".
            throw ConfigError.invalidValue(context.codingPath.map(\.stringValue).joined(separator: "."))
        default:
            throw ConfigError.malformedJSON(underlying: decodingError)
        }
    }
}

// MARK: - USB Device Detection

/// Product names of every attached USB device, or nil if IOKit could not be
/// queried. A failed query must not be mistaken for "nothing is attached".
func attachedDeviceNames() -> [String]? {
    var iterator: io_iterator_t = 0
    let result = IOServiceGetMatchingServices(
        kIOMainPortDefault, IOServiceMatching(kIOUSBDeviceClassName), &iterator
    )
    guard result == KERN_SUCCESS else {
        Log.error("IOServiceGetMatchingServices failed with code \(result).")
        return nil
    }
    defer { IOObjectRelease(iterator) }

    var names: [String] = []
    while case let service = IOIteratorNext(iterator), service != 0 {
        defer { IOObjectRelease(service) }
        let property = IORegistryEntryCreateCFProperty(
            service, "USB Product Name" as CFString, kCFAllocatorDefault, 0
        )
        if let name = property?.takeRetainedValue() as? String {
            names.append(name)
        }
    }
    return names
}

/// Whether a device whose name case-insensitively contains `deviceName` is
/// attached, or nil if that could not be determined.
func isDeviceConnected(_ deviceName: String) -> Bool? {
    attachedDeviceNames()?.contains { $0.localizedCaseInsensitiveContains(deviceName) }
}

// MARK: - Keyboard Layout Switching

private let layoutPrefix = "com.apple.keylayout."

/// Enabled keyboard layouts, as the values `keyboardLayout` accepts.
func enabledLayouts() -> [String] {
    let sources = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] ?? []
    return sources.compactMap { source in
        guard let pointer = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        let id = Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
        return id.hasPrefix(layoutPrefix) ? String(id.dropFirst(layoutPrefix.count)) : nil
    }
}

/// Selects the given keyboard input source.
/// The layout must already be added in System Settings → Keyboard → Input Sources.
func switchKeyboardLayout(to layout: String) {
    let sourceID = layoutPrefix + layout

    guard let sourceList = TISCreateInputSourceList(
        [kTISPropertyInputSourceID: sourceID] as CFDictionary,
        false
    )?.takeRetainedValue() as? [TISInputSource],
          let source = sourceList.first
    else {
        Log.error(
            "Keyboard layout '\(sourceID)' not found. "
            + "Ensure it is added in System Settings → Keyboard → Input Sources."
        )
        return
    }

    let status = TISSelectInputSource(source)
    if status == noErr {
        Log.info("Keyboard layout → \(layout)")
    } else {
        Log.error("TISSelectInputSource failed for '\(layout)' (OSStatus \(status)).")
    }
}

// MARK: - Scroll Direction Switching

private let activateSettingsPath =
    "/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings"

private let scrollDirectionKey = "com.apple.swipescrolldirection" as CFString
private let globalDomain      = kCFPreferencesAnyApplication
private let currentUser       = kCFPreferencesCurrentUser

/// Writes the scroll direction via CFPreferences (equivalent to `defaults write -g`)
/// and activates the change without requiring a logout.
/// No public Swift/Cocoa API exists for either the preference domain or activation;
/// CFPreferences is the lowest-level public API available.
func switchScrollDirection(to direction: ScrollDirection) {
    // 1. Write the same any-host value System Settings uses. Earlier versions
    //    wrote a current-host value, which silently overrides it, so clear that.
    CFPreferencesSetValue(
        scrollDirectionKey, direction.boolValue as CFBoolean,
        globalDomain, currentUser, kCFPreferencesAnyHost
    )
    CFPreferencesSetValue(
        scrollDirectionKey, nil,
        globalDomain, currentUser, kCFPreferencesCurrentHost
    )

    guard CFPreferencesSynchronize(globalDomain, currentUser, kCFPreferencesAnyHost),
          CFPreferencesSynchronize(globalDomain, currentUser, kCFPreferencesCurrentHost)
    else {
        Log.error("CFPreferencesSynchronize failed for scroll direction.")
        return
    }

    // 2. Verify the write took effect
    guard let stored = CFPreferencesCopyAppValue(scrollDirectionKey, globalDomain) as? Bool,
          stored == direction.boolValue
    else {
        Log.error("Scroll direction verification failed after write.")
        return
    }

    // 3. Activate without requiring logout
    guard FileManager.default.isExecutableFile(atPath: activateSettingsPath) else {
        Log.error(
            "activateSettings not found at \(activateSettingsPath). "
            + "Settings written but may not apply until logout."
        )
        return
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: activateSettingsPath)
    process.arguments = ["-u"]

    do {
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            Log.error("activateSettings exited with status \(process.terminationStatus).")
            return
        }

        Log.info("Scroll direction → \(direction.rawValue)")
    } catch {
        Log.error("Failed to launch activateSettings: \(error.localizedDescription)")
    }
}

// MARK: - Apply Action

func applyAction(_ action: DeviceAction, dryRun: Bool) {
    if dryRun {
        Log.info("Dry run: would set layout \(action.keyboardLayout), scrolling \(action.scrollDirection.rawValue)")
        return
    }
    switchKeyboardLayout(to: action.keyboardLayout)
    switchScrollDirection(to: action.scrollDirection)
}

// MARK: - Signal Handling

/// Dispatch sources rather than `signal` handlers: logging is not safe inside
/// a real signal handler.
func installSignalHandlers() -> [DispatchSourceSignal] {
    [(SIGTERM, "SIGTERM"), (SIGINT, "SIGINT")].map { number, name in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler {
            Log.info("Received \(name). Shutting down.")
            exit(0)
        }
        source.resume()
        return source
    }
}

// MARK: - Config File Watching

/// Calls `onChange` when the file is edited in place or replaced (most editors
/// save by replacing it, which only shows up on the containing folder).
final class FileWatcher {
    private let path: String
    private let onChange: () -> Void
    private var sources: [DispatchSourceFileSystemObject] = []

    init(path: String, onChange: @escaping () -> Void) {
        self.path = path
        self.onChange = onChange
        arm()
    }

    private func arm() {
        sources.forEach { $0.cancel() }
        let folder = (path as NSString).deletingLastPathComponent
        sources = [path, folder.isEmpty ? "." : folder].compactMap { target in
            let descriptor = open(target, O_EVTONLY)
            guard descriptor >= 0 else { return nil }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .extend, .rename, .delete], queue: .main
            )
            source.setEventHandler { [weak self] in
                self?.arm()
                self?.onChange()
            }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            return source
        }
    }
}

// MARK: - Monitoring

/// Owns the current config and connection state. A class because the IOKit
/// callbacks reach back into it through an `Unmanaged` pointer (refcon).
final class DockMonitor {
    /// A dock brings up many devices at once and can drop out briefly while it
    /// does, so changes are acted on once they have been quiet for this long.
    private static let settleTime: TimeInterval = 0.5

    private let configPath: String
    private let dryRun: Bool
    private var isFirstLoad = true
    private var configData: Data?
    private var config: Configuration?
    private var isConnected: Bool?
    private var pending: DispatchWorkItem?
    private var watcher: FileWatcher?
    private var notifyPort: IONotificationPortRef?

    init(configPath: String, dryRun: Bool) {
        self.configPath = configPath
        self.dryRun = dryRun
    }

    func start() {
        // Listen first, look second: a change in between is then never missed.
        watcher = FileWatcher(path: configPath) { [weak self] in self?.schedule() }
        registerForUSBChanges()
        update()
        Log.info("Event-driven USB monitoring active.")
    }

    func schedule() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.update() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleTime, execute: work)
    }

    /// Picks up config edits, then applies the matching action if the
    /// connection state or the config changed.
    private func update() {
        reloadConfigIfChanged()
        guard let config, let nowConnected = isDeviceConnected(config.deviceName),
              nowConnected != isConnected
        else { return }

        isConnected = nowConnected
        Log.info("Device '\(config.deviceName)' \(nowConnected ? "connected" : "disconnected").")
        applyAction(nowConnected ? config.onConnected : config.onDisconnected, dryRun: dryRun)
    }

    /// A broken config is reported once and the last good one stays in use.
    /// Exiting instead would have launchd restart us over and over.
    private func reloadConfigIfChanged() {
        let data = FileManager.default.contents(atPath: configPath)
        guard isFirstLoad || data != configData else { return }
        isFirstLoad = false
        configData = data
        do {
            config = try loadConfiguration(at: configPath)
            isConnected = nil
            Log.info("Config loaded. Monitoring device: \"\(config?.deviceName ?? "")\"")
        } catch {
            Log.error(error.localizedDescription)
            Log.error(config == nil
                ? "Waiting for the config file to be fixed."
                : "Keeping the previous settings until it is fixed.")
        }
    }

    private func registerForUSBChanges() {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            Log.error("Failed to create IONotificationPort. Exiting.")
            exit(1)
        }
        notifyPort = port
        IONotificationPortSetDispatchQueue(port, .main)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for type in [kIOMatchedNotification, kIOTerminatedNotification] {
            var iterator: io_iterator_t = 0
            // The matching dictionary is consumed by each call.
            let result = IOServiceAddMatchingNotification(
                port, type, IOServiceMatching(kIOUSBDeviceClassName), usbChanged, refcon, &iterator
            )
            guard result == KERN_SUCCESS else {
                Log.error("Failed to register for \(type) (code \(result)). Exiting.")
                exit(1)
            }
            drainIOIterator(iterator)
        }
    }
}

/// Drains an IOKit notification iterator, releasing each returned service.
/// Must be called after registering a notification and after every time its
/// callback fires — otherwise IOKit will not deliver the next notification
/// for that iterator.
private func drainIOIterator(_ iterator: io_iterator_t) {
    while case let service = IOIteratorNext(iterator), service != 0 {
        IOObjectRelease(service)
    }
}

/// Shared by connect and disconnect. It doesn't need to know which one fired:
/// the monitor compares against the last known state.
private func usbChanged(_ refcon: UnsafeMutableRawPointer?, _ iterator: io_iterator_t) {
    drainIOIterator(iterator)
    guard let refcon else { return }
    Unmanaged<DockMonitor>.fromOpaque(refcon).takeUnretainedValue().schedule()
}

// MARK: - Commands

let usage = """
    Usage:
      DockSwitch [--dry-run] [config]   Run, switching when the device comes and goes
      DockSwitch check [config]         Check the config and show the current state
      DockSwitch devices                List attached USB devices
      DockSwitch layouts                List enabled keyboard layouts
    """

func check(_ path: String) -> Int32 {
    let config: Configuration
    do {
        config = try loadConfiguration(at: path)
    } catch {
        Log.error(error.localizedDescription)
        return 1
    }

    let layouts = enabledLayouts()
    let missing = Set([config.onConnected.keyboardLayout, config.onDisconnected.keyboardLayout])
        .subtracting(layouts).sorted()
    for layout in missing {
        Log.error("Keyboard layout '\(layout)' is not enabled. Enabled: \(layouts.joined(separator: ", "))")
    }
    let state = isDeviceConnected(config.deviceName).map { $0 ? "connected" : "not connected" } ?? "unknown"
    print("Device \"\(config.deviceName)\": \(state)")
    print("Config: \(missing.isEmpty ? "OK" : "needs fixing")")
    return missing.isEmpty ? 0 : 1
}

// MARK: - Entry Point

var arguments = Array(CommandLine.arguments.dropFirst())
let dryRun = arguments.contains("--dry-run")
arguments.removeAll { $0 == "--dry-run" }

let defaultConfigPath = NSHomeDirectory() + "/.config/dockswitch/config.json"

switch arguments.first {
case "devices":
    guard let names = attachedDeviceNames() else { exit(1) }
    names.forEach { print($0) }
case "layouts":
    enabledLayouts().forEach { print($0) }
case "check":
    exit(check(arguments.dropFirst().first ?? defaultConfigPath))
case let option? where option.hasPrefix("-"):
    print(usage)
    exit(["-h", "--help"].contains(option) ? 0 : 1)
default:
    let configPath = arguments.first ?? defaultConfigPath
    Log.info("DockSwitch starting")
    Log.info("Config: \(configPath)")
    let signalSources = installSignalHandlers()
    let monitor = DockMonitor(configPath: configPath, dryRun: dryRun)
    monitor.start()
    withExtendedLifetime((signalSources, monitor)) { CFRunLoopRun() }
}
