import Cocoa
import CryptoKit
import Security

@main
class AppDelegate: TogataDelegate {
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}

private func translationKey(create: Bool) throws -> SymmetricKey {
  let item: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword,
    kSecAttrService: "app.togata.translation",
    kSecAttrAccount: "local-vault",
  ]
  var query = item
  query[kSecReturnData] = true
  var value: CFTypeRef?
  let status = SecItemCopyMatching(query as CFDictionary, &value)
  if status == errSecSuccess, let data = value as? Data, data.count == 32 {
    return SymmetricKey(data: data)
  }
  guard create, status == errSecItemNotFound else {
    throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
  }
  let key = SymmetricKey(size: .bits256)
  var record = item
  record[kSecValueData] = key.withUnsafeBytes { Data($0) }
  let saved = SecItemAdd(record as CFDictionary, nil)
  guard saved == errSecSuccess else {
    throw NSError(domain: NSOSStatusErrorDomain, code: Int(saved))
  }
  return key
}

@_cdecl("protectSettings")
public func protectSettings(
  _ decrypt: Int32,
  _ bytes: UnsafePointer<UInt8>,
  _ count: UInt32,
  _ output: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>
) -> Int32 {
  do {
    let key = try translationKey(create: decrypt == 0)
    let input = Data(bytes: bytes, count: Int(count))
    let result: Data
    if decrypt != 0 {
      result = try AES.GCM.open(AES.GCM.SealedBox(combined: input), using: key)
    } else {
      // CryptoKit's default 12-byte nonce provides a combined nonce, ciphertext and tag.
      result = try AES.GCM.seal(input, using: key).combined!
    }
    guard let memory = malloc(result.count) else { return -ENOMEM }
    let destination = memory.assumingMemoryBound(to: UInt8.self)
    result.copyBytes(to: destination, count: result.count)
    output.pointee = destination
    return Int32(result.count)
  } catch {
    let code = Int32(clamping: (error as NSError).code)
    return code < 0 ? code : -max(1, code)
  }
}
