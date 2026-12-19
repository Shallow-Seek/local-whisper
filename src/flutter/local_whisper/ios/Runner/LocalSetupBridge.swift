import Flutter
import Network
import Security
import UIKit
import UniformTypeIdentifiers

private final class OneShot: @unchecked Sendable {
  private let lock = NSLock()
  private var fired = false

  func claim() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if fired { return false }
    fired = true
    return true
  }
}

private final class BackgroundTaskBox: @unchecked Sendable {
  var rawValue = UIBackgroundTaskIdentifier.invalid.rawValue
}

/// The app group shared with the keyboard extension. AltStore and SideStore
/// rename app groups when they re-sign the app (appending the team ID) and
/// record the new names under `ALTAppGroups` in Info.plist, so prefer those
/// and fall back to the group this project declares.
enum SharedAppGroup {
  static let declared = "group.info.gabrimatic.localWhisperFlutter"

  static let identifier: String = {
    let candidates =
      (Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String] ?? []) + [declared]
    return candidates.first {
      FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
    } ?? declared
  }()
}

final class LocalSetupBridge: NSObject {
  static let shared = LocalSetupBridge()

  private let appGroup = SharedAppGroup.identifier
  private let keychainService = "info.gabrimatic.localwhisper.remote"
  private var didRegister = false
  private var backgroundTasks: [Int: UIBackgroundTaskIdentifier] = [:]
  private var channel: FlutterMethodChannel?
  /// Request id from a keyboard 🎤 tap that Flutter has not picked up yet.
  private var pendingDictationId: String?

  /// Handles `localwhisper://dictate?id=<request>` opened by the keyboard.
  @discardableResult
  func handle(url: URL) -> Bool {
    guard url.scheme == "localwhisper", url.host == "dictate" else { return false }
    let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
      .queryItems?.first { $0.name == "id" }?.value
    guard let id, !id.isEmpty else { return false }
    pendingDictationId = id
    channel?.invokeMethod("dictationRequested", arguments: nil)
    return true
  }

  func register(with messenger: FlutterBinaryMessenger) {
    guard !didRegister else { return }
    didRegister = true
    let method = FlutterMethodChannel(name: "local_whisper/setup", binaryMessenger: messenger)
    channel = method
    method.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        return result(FlutterError(code: "released", message: "Setup bridge released", details: nil))
      }
      Task { @MainActor in
        self.handle(call: call, result: result)
      }
    }
  }

  @MainActor
  private func handle(call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any]
    switch call.method {
    case "openKeyboardSettings", "openAppSettings":
      guard let url = URL(string: UIApplication.openSettingsURLString) else {
        return result(false)
      }
      UIApplication.shared.open(url) { opened in
        result(opened)
      }
    case "keyboardStatus":
      result(keyboardStatusPayload())
    case "markKeyboardSeen":
      markKeyboardOpened()
      result(nil)
    case "excludeFromBackup":
      excludeFromBackup(path: args?["path"] as? String ?? "")
      result(nil)
    case "freeDiskBytes":
      result(freeDiskBytes(path: args?["path"] as? String ?? NSHomeDirectory()))
    case "networkStatus":
      networkStatus(result: result)
    case "copyText":
      copyLocalOnly(args?["text"] as? String ?? "")
      result(true)
    case "beginBackgroundWork":
      result(beginBackgroundWork(name: args?["name"] as? String ?? "LocalWhisperWork"))
    case "endBackgroundWork":
      endBackgroundWork(id: args?["id"] as? Int ?? -1)
      result(nil)
    case "secretGet":
      result(readSecret(account: args?["account"] as? String ?? ""))
    case "secretSet":
      let status = saveSecret(
        account: args?["account"] as? String ?? "",
        value: args?["value"] as? String ?? ""
      )
      if status == errSecSuccess {
        result(nil)
      } else {
        result(FlutterError(code: "keychain", message: "The Keychain refused the key (\(status)).", details: nil))
      }
    case "secretDelete":
      result(deleteSecret(account: args?["account"] as? String ?? ""))
    case "takePendingDictation":
      result(pendingDictationId)
      pendingDictationId = nil
    case "completeDictation":
      completeDictation(id: args?["id"] as? String ?? "", text: args?["text"] as? String ?? "")
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  /// Leaves the transcript where the keyboard picks it up when the user
  /// returns to the app they were typing in: the shared app group, and the
  /// pasteboard tagged with the request id in case re-signing left the app
  /// group unshared.
  private func completeDictation(id: String, text: String) {
    guard !id.isEmpty else { return }
    UIPasteboard.general.setItems(
      [[
        UTType.utf8PlainText.identifier: text,
        "info.gabrimatic.localwhisper.dictation-id": Data(id.utf8),
      ]],
      options: [.localOnly: true]
    )
    guard let defaults = UserDefaults(suiteName: appGroup) else { return }
    defaults.set(text, forKey: "dictation.resultText")
    defaults.set(id, forKey: "dictation.resultId")
  }

  private func markKeyboardOpened() {
    guard let defaults = UserDefaults(suiteName: appGroup) else { return }
    defaults.set(Date().timeIntervalSince1970, forKey: "keyboard.lastOpenedAt")
  }

  private func keyboardStatusPayload() -> [String: Any] {
    guard let defaults = UserDefaults(suiteName: appGroup) else {
      return [
        "keyboardSeen": false,
        "message": "Keyboard status is unavailable because the app group could not be opened.",
      ]
    }
    let lastOpened = defaults.double(forKey: "keyboard.lastOpenedAt")
    let seen = lastOpened > 0
    return [
      "keyboardSeen": seen,
      "message": seen
        ? "Local Whisper Keyboard was opened and verified."
        : "Keyboard has not been verified yet. Add it in Settings, switch to it in the practice field, then tap Verify on the keyboard.",
    ]
  }

  // MARK: Storage

  /// Model packs and transcripts can be rebuilt or are private, so they
  /// stay out of iCloud and computer backups.
  private func excludeFromBackup(path: String) {
    guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return }
    var url = URL(fileURLWithPath: path)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? url.setResourceValues(values)
  }

  private func freeDiskBytes(path: String) -> NSNumber? {
    let url = URL(fileURLWithPath: path)
    guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
          let capacity = values.volumeAvailableCapacityForImportantUsage
    else { return nil }
    return NSNumber(value: capacity)
  }

  private func networkStatus(result: @escaping FlutterResult) {
    let monitor = NWPathMonitor()
    let once = OneShot()
    monitor.pathUpdateHandler = { path in
      guard once.claim() else { return }
      let payload: [String: Any] = [
        "connected": path.status == .satisfied,
        "metered": path.isExpensive,
        "constrained": path.isConstrained,
      ]
      monitor.cancel()
      DispatchQueue.main.async { result(payload) }
    }
    monitor.start(queue: DispatchQueue(label: "info.gabrimatic.localwhisper.network"))
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
      guard once.claim() else { return }
      monitor.cancel()
      result(nil)
    }
  }

  // MARK: Clipboard

  /// Local-only keeps the text off Universal Clipboard, so a transcript is
  /// not copied to the person's other Apple devices.
  private func copyLocalOnly(_ text: String) {
    UIPasteboard.general.setItems(
      [[UTType.utf8PlainText.identifier: text]],
      options: [.localOnly: true]
    )
  }

  // MARK: Background time

  @MainActor
  private func beginBackgroundWork(name: String) -> Int {
    let box = BackgroundTaskBox()
    let identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
      let expired = box.rawValue
      Task { @MainActor in
        self?.endBackgroundWork(id: expired)
      }
    }
    box.rawValue = identifier.rawValue
    if identifier != .invalid {
      backgroundTasks[identifier.rawValue] = identifier
    }
    return identifier.rawValue
  }

  @MainActor
  private func endBackgroundWork(id: Int) {
    guard let identifier = backgroundTasks.removeValue(forKey: id) else { return }
    UIApplication.shared.endBackgroundTask(identifier)
  }

  // MARK: Keychain

  private func secretQuery(account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: account,
    ]
  }

  private func readSecret(account: String) -> String? {
    guard !account.isEmpty else { return nil }
    var query = secretQuery(account: account)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// This-device-only and not synchronizable: the key never leaves this
  /// iPhone through iCloud Keychain or a restore onto another device.
  private func saveSecret(account: String, value: String) -> OSStatus {
    guard !account.isEmpty, !value.isEmpty else { return errSecParam }
    let query = secretQuery(account: account)
    SecItemDelete(query as CFDictionary)
    var attributes = query
    attributes[kSecValueData as String] = Data(value.utf8)
    attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    attributes[kSecAttrSynchronizable as String] = false
    attributes[kSecAttrLabel as String] = "Local Whisper remote server (\(account))"
    return SecItemAdd(attributes as CFDictionary, nil)
  }

  private func deleteSecret(account: String) -> Bool {
    guard !account.isEmpty else { return false }
    return SecItemDelete(secretQuery(account: account) as CFDictionary) == errSecSuccess
  }
}
