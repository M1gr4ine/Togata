import Flutter
import Network
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let network = NWPathMonitor()
  private let picker = SubtitlePicker()

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "TogataMobile")!
    let messenger = registrar.messenger()
    SecretVault.register(with: messenger)
    let player = MobilePlayer(registry: registrar.textures())
    let playback = FlutterMethodChannel(name: "app.togata/player", binaryMessenger: messenger)
    playback.setMethodCallHandler { call, result in
      player.handle(call, result: result)
    }
    let probes = MediaProbe()
    let media = FlutterMethodChannel(name: "app.togata/media", binaryMessenger: messenger)
    media.setMethodCallHandler { [weak self] call, result in
      if call.method == "subtitleFile" {
        guard let self, let view = registrar.viewController else {
          result(FlutterError(code: "picker", message: "文件选择器无法打开。", details: nil))
          return
        }
        self.picker.pick(from: view, result: result)
      } else {
        probes.handle(call, result: result)
      }
    }
    let mobile = FlutterMethodChannel(name: "app.togata/mobile", binaryMessenger: messenger)
    mobile.setMethodCallHandler { call, result in
      switch call.method {
      case "paths":
        do {
          result(try Self.paths())
        } catch {
          result(FlutterError(code: "catalog", message: "无法准备应用片库和资料目录。", details: nil))
        }
      case "updateInfo":
        result(["version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as! String])
      case "openRelease":
        guard let address = call.arguments as? String,
              address.range(of: #"^https://github\.com/M1gr4ine/Togata/releases/tag/v\d+\.\d+\.\d+$"#,
                            options: .regularExpression) != nil,
              let url = URL(string: address) else {
          result(FlutterError(code: "release", message: "发布地址无效。", details: nil))
          return
        }
        UIApplication.shared.open(url) { opened in
          if opened { result(nil) }
          else { result(FlutterError(code: "release", message: "无法打开发布页。", details: nil)) }
        }
      case "openVideo":
        Self.openVideo(call, from: registrar.viewController, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    network.pathUpdateHandler = { path in
      if path.status == .satisfied {
        mobile.invokeMethod("networkAvailable", arguments: nil)
      } else {
        mobile.invokeMethod("networkChanged", arguments: nil)
      }
    }
    network.start(queue: .main)
  }

  static func paths() throws -> [String: String] {
    let files = FileManager.default
    let content = Bundle.main.resourceURL!.appendingPathComponent("content", isDirectory: true)
    guard files.fileExists(atPath: content.appendingPathComponent("films.json").path) else {
      throw CocoaError(.fileNoSuchFile)
    }
    let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true)
    let profile = support.appendingPathComponent("profile", isDirectory: true)
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    // The translation key never leaves this device. Back up the library, not
    // ciphertext a replacement phone can't decrypt or downloaded posters.
    for name in ["device", "posters"] {
      var directory = profile.appendingPathComponent(name, isDirectory: true)
      try files.createDirectory(at: directory, withIntermediateDirectories: true)
      try directory.setResourceValues(excluded)
    }
    let caches = try files.url(for: .cachesDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true)
    return ["content": content.path, "profile": profile.path,
            "btCache": caches.appendingPathComponent("bt-playback", isDirectory: true).path]
  }

  private static func openVideo(_ call: FlutterMethodCall, from controller: UIViewController?,
                                result: @escaping FlutterResult) {
    guard let args = call.arguments as? [String: Any], let raw = args["url"] as? String,
          let player = args["player"] as? String, let controller else {
      result(false)
      return
    }
    let url: URL
    if raw.hasPrefix("/"), let file = try? IOSMediaInput(raw, hls: false) {
      url = URL(fileURLWithPath: file.address)
    } else if let source = URL(string: raw), source.scheme == "https", source.host != nil,
              source.user == nil, source.password == nil, source.fragment == nil {
      url = source
    } else {
      result(false)
      return
    }
    if player == "share" {
      let share = UIActivityViewController(activityItems: [url], applicationActivities: nil)
      share.popoverPresentationController?.sourceView = controller.view
      let bounds = controller.view.bounds
      share.popoverPresentationController?.sourceRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
      share.completionWithItemsHandler = { _, completed, _, error in
        if error != nil {
          result(FlutterError(code: "share", message: "无法分享这部影片。", details: nil))
        } else { result(completed) }
      }
      controller.present(share, animated: true)
      return
    }
    guard let link = playerLink(player, source: url) else { result(false); return }
    UIApplication.shared.open(link) { opened in result(opened) }
  }

  static func playerLink(_ player: String, source: URL) -> URL? {
    guard source.scheme == "https",
          let route = ["Infuse": "infuse://x-callback-url/play",
                       "VLC": "vlc-x-callback://x-callback-url/stream"][player],
          let encoded = source.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
    else { return nil }
    return URL(string: route + "?url=" + encoded)
  }
}
