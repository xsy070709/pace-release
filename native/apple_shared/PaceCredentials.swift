import CryptoKit
import Foundation
import Security

#if os(macOS)
  import FlutterMacOS
#else
  import Flutter
#endif

// Dart owns the encrypted session file. Only a random wrapping key is stored
// in the local Keychain, scoped to the current application's bundle identifier.
enum PaceCredentials {
  static func connect(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "pace/cloud_credentials", binaryMessenger: messenger)
    channel.setMethodCallHandler(handle)
  }

  private enum Failure: Error { case unavailable, invalid }
  private static let domain = Data("pace/cloud_credentials/v1".utf8)
  private static let queue = DispatchQueue(label: "pace.cloud.credentials")

  private static func loadKey(create: Bool) throws -> SymmetricKey {
    guard let bundle = Bundle.main.bundleIdentifier else { throw Failure.unavailable }
    let identity: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: bundle + ".cloud_credentials",
      kSecAttrAccount as String: "wrapping-key-v1",
    ]
    var query = identity
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    if status == errSecSuccess {
      guard let data = result as? Data, data.count == 32 else { throw Failure.invalid }
      return SymmetricKey(data: data)
    }
    guard create, status == errSecItemNotFound else { throw Failure.unavailable }
    let key = SymmetricKey(size: .bits256)
    var item = identity
    #if os(iOS)
      item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    #endif
    item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
    let added = SecItemAdd(item as CFDictionary, nil)
    if added == errSecDuplicateItem { return try loadKey(create: false) }
    guard added == errSecSuccess else { throw Failure.unavailable }
    return key
  }

  private static func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "seal" || call.method == "open" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard let bytes = call.arguments as? FlutterStandardTypedData, bytes.type == .uInt8,
      !bytes.data.isEmpty, bytes.data.count <= 8192
    else {
      result(FlutterError(code: "bad_input", message: "Invalid session data", details: nil))
      return
    }
    let input = bytes.data
    let sealing = call.method == "seal"
    queue.async {
      do {
        let key = try loadKey(create: sealing)
        let output: Data
        if sealing {
          let box = try AES.GCM.seal(input, using: key, authenticating: domain)
          guard let data = box.combined, data.count <= 8192 else { throw Failure.invalid }
          output = data
        } else {
          let box = try AES.GCM.SealedBox(combined: input)
          output = try AES.GCM.open(box, using: key, authenticating: domain)
        }
        DispatchQueue.main.async { result(FlutterStandardTypedData(bytes: output)) }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(code: "credential_error", message: "Session unavailable", details: nil))
        }
      }
    }
  }
}
