import CryptoKit
import Flutter
import Foundation
import Security

enum SecretVault {
    private static let queue = DispatchQueue(label: "app.togata.next.secrets", qos: .userInitiated)
    private static let limit = 1024 * 1024
    private static let version: UInt8 = 1
    // One version byte, a standard 12-byte GCM nonce and a 16-byte tag.
    private static let overhead = 1 + 12 + 16

    private enum Operation: String {
        case encrypt, decrypt
    }

    private enum KeyError: Error {
        case status(OSStatus)
        case invalidData
    }

    static func register(with messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(name: "app.togata.next/secrets", binaryMessenger: messenger)
        channel.setMethodCallHandler { call, result in
            guard let operation = Operation(rawValue: call.method) else {
                result(FlutterMethodNotImplemented)
                return
            }
            guard let bytes = call.arguments as? FlutterStandardTypedData, bytes.elementSize == 1 else {
                result(FlutterError(code: "vault", message: "无效的翻译配置。", details: nil))
                return
            }
            let input = bytes.data
            let inputLimit = operation == .encrypt ? limit - overhead : limit
            guard !input.isEmpty, input.count <= inputLimit else {
                result(FlutterError(code: "vault", message: "翻译配置为空或过大。", details: nil))
                return
            }
            if operation == .decrypt && (input.count <= overhead || input.first != version) {
                result(FlutterError(code: "vault", message: "加密的翻译配置格式无效。", details: nil))
                return
            }

            // Keychain calls can block. Serializing them also keeps first-time key creation atomic in this app.
            queue.async {
                let response: Any
                do {
                    let key = try loadKey(create: operation == .encrypt)
                    let output: Data
                    switch operation {
                    case .encrypt:
                        let box = try AES.GCM.seal(input, using: key)
                        var sealed = Data([version])
                        box.nonce.withUnsafeBytes { sealed.append(contentsOf: $0) }
                        sealed.append(box.ciphertext)
                        sealed.append(box.tag)
                        output = sealed
                    case .decrypt:
                        let box = try AES.GCM.SealedBox(combined: input.dropFirst())
                        output = try AES.GCM.open(box, using: key)
                    }
                    response = FlutterStandardTypedData(bytes: output)
                } catch KeyError.status(let status) {
                    let message: String
                    switch status {
                    case errSecItemNotFound: message = "找不到本机翻译配置密钥。"
                    case errSecInteractionNotAllowed: message = "翻译配置密钥当前不可用，请解锁设备后重试。"
                    default: message = "无法访问系统钥匙串中的翻译配置密钥。"
                    }
                    response = FlutterError(code: "vault", message: message, details: Int(status))
                } catch KeyError.invalidData {
                    response = FlutterError(code: "vault", message: "本机翻译配置密钥无效。", details: nil)
                } catch {
                    let message = operation == .encrypt ? "无法加密翻译配置。" : "无法解密翻译配置。"
                    response = FlutterError(code: "vault", message: message, details: nil)
                }
                DispatchQueue.main.async { result(response) }
            }
        }
    }

    private static func loadKey(create: Bool) throws -> SymmetricKey {
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "app.togata.next.translation",
            kSecAttrAccount as String: "aes-gcm-v1",
            kSecAttrSynchronizable as String: false,
        ]
        var query = identity
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var stored: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &stored)
        if status == errSecSuccess {
            guard let data = stored as? Data, data.count == 32 else { throw KeyError.invalidData }
            return SymmetricKey(data: data)
        }
        guard status == errSecItemNotFound, create else { throw KeyError.status(status) }

        let key = SymmetricKey(size: .bits256)
        var item = identity
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeyError.status(added) }
        return key
    }
}
