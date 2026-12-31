import Flutter
import Network
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let network = NWPathMonitor()
  private let picker = SubtitlePicker()
  private let imports = ImportPicker()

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
    let pictureInPicture = FlutterMethodChannel(name: "app.togata/pip", binaryMessenger: messenger)
    pictureInPicture.setMethodCallHandler { call, result in
      player.handlePictureInPicture(call, from: registrar.viewController, emit: { method, arguments in
        pictureInPicture.invokeMethod(method, arguments: arguments)
      }, result: result)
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
    mobile.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "scanSyncQr":
        SyncQrScanner.show(from: registrar.viewController, result: result)
      case "pickImport", "readPortable", "writePortable", "saveSubtitle":
        guard let self, let controller = registrar.viewController else {
          result(FlutterError(code: "picker", message: "文件选择器无法打开。", details: nil))
          return
        }
        self.imports.pick(call, from: controller, result: result)
      case "paths":
        do {
          result(try Self.paths())
        } catch {
          result(FlutterError(code: "catalog", message: "无法准备应用片库和资料目录。", details: nil))
        }
      case "updateInfo":
        result(["version": Bundle.main.object(forInfoDictionaryKey: "TogataVersion") as! String])
      case "openRelease":
        guard let address = call.arguments as? String,
              address.range(of: #"^https://github\.com/M1gr4ine/Togata/releases/tag/v[0-9]+\.[0-9]+\.[0-9]+(?:-beta\.[1-9][0-9]*)?\z"#,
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
    var previousPath: NWPath?
    network.pathUpdateHandler = { path in
      defer { previousPath = path }
      guard let previousPath, previousPath != path else { return }
      mobile.invokeMethod("networkChanged", arguments: nil)
    }
    network.start(queue: .main)
  }

  static func paths() throws -> [String: String] {
    let files = FileManager.default
    let content = Bundle.main.resourceURL!.appendingPathComponent("content", isDirectory: true)
    guard files.fileExists(atPath: content.appendingPathComponent("discover.json").path) else {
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
          let player = args["player"] as? String, let controller,
          let url = URL(string: raw), url.scheme == "https", url.host != nil,
          url.user == nil, url.password == nil, url.fragment == nil else {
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

@MainActor
private final class ImportPicker: NSObject, UIDocumentPickerDelegate {
  private var pending: FlutterResult?
  private var current: UIDocumentPickerViewController?
  private var kind = ""
  private var staging: URL?

  func pick(_ call: FlutterMethodCall, from controller: UIViewController, result: @escaping FlutterResult) {
    guard pending == nil, controller.presentedViewController == nil,
          controller.viewIfLoaded?.window != nil else {
      result(FlutterError(code: "busy", message: "请先完成上一次文件选择。", details: nil))
      return
    }
    let args = call.arguments as? [String: Any]
    kind = call.method
    pending = result
    let subtitle = kind == "saveSubtitle"
    if subtitle || kind == "writePortable" {
      let name = subtitle ? "Togata.zh-Hans.srt" : args?["name"] as? String
      guard let name, subtitle || Self.safeName(name),
            let text = args?[subtitle ? "text" : "data"] as? String,
            !subtitle || !text.isEmpty, text.utf8.count <= 16 << 20, !text.utf8.contains(0) else {
        let message = subtitle ? "请提供不超过 16 MiB 的有效字幕文本。" : "请使用有效的文件名和不超过 16 MiB 的文本。"
        finish(FlutterError(code: "invalid", message: message, details: nil))
        return
      }
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      let file = folder.appendingPathComponent(name, isDirectory: false)
      staging = folder
      DispatchQueue.global(qos: .userInitiated).async {
        do {
          try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
          try Data(text.utf8).write(to: file, options: [.withoutOverwriting, .completeFileProtection])
          DispatchQueue.main.async {
            self.present(UIDocumentPickerViewController(forExporting: [file], asCopy: true), from: controller)
          }
        } catch {
          DispatchQueue.main.async {
            self.finish(FlutterError(code: "document", message: "无法准备导出文件。", details: nil))
          }
        }
      }
      return
    }
    if kind == "pickImport" {
      guard let value = args?["kind"] as? String,
            ["video", "torrent", "playlist", "sources"].contains(value) else {
        finish(FlutterError(code: "invalid", message: "不支持此导入类型。", details: nil))
        return
      }
      kind = value
    }
    present(UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false), from: controller)
  }

  private func present(_ picker: UIDocumentPickerViewController, from controller: UIViewController) {
    guard controller.presentedViewController == nil, controller.viewIfLoaded?.window != nil else {
      finish(FlutterError(code: "picker", message: "无法打开系统文件选择器。", details: nil))
      return
    }
    current = picker
    picker.delegate = self
    picker.allowsMultipleSelection = false
    picker.isModalInPresentation = true
    controller.present(picker, animated: true)
  }

  private func finish(_ response: Any?) {
    let result = pending
    current = nil
    pending = nil
    if let staging { try? FileManager.default.removeItem(at: staging) }
    staging = nil
    result?(response)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard current === controller else { return }
    finish(staging != nil ? false : nil)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard current === controller else { return }
    guard urls.count == 1, let url = urls.first else {
      documentPickerWasCancelled(controller)
      return
    }
    current = nil
    if staging != nil { finish(true); return }
    let operation = kind
    DispatchQueue.global(qos: .userInitiated).async {
      let response = Self.read(url, kind: operation)
      DispatchQueue.main.async { self.finish(response) }
    }
  }

  private nonisolated static func safeName(_ name: String) -> Bool {
    !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 &&
      name.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\"))) == nil
  }

  private nonisolated static func read(_ url: URL, kind: String) -> Any {
    let failure = FlutterError(code: "document", message: "文件处理失败，请检查格式、大小、访问权限和可用空间。",
                               details: nil)
    guard url.isFileURL else { return failure }
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    var error: NSError?
    var response: Any?
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { file in
      response = try? load(file, kind: kind)
    }
    guard error == nil else { return failure }
    return response ?? failure
  }

  private nonisolated static func load(_ file: URL, kind: String) throws -> Any {
    let invalid = CocoaError(.fileReadCorruptFile)
    let name = file.lastPathComponent
    let ext = file.pathExtension.lowercased()
    let limit: Int
    switch kind {
    case "video":
      guard ["mp4", "m4v", "mkv", "webm", "mov", "avi", "flv", "mpeg", "mpg",
             "m2ts", "ts", "wmv", "ogv", "vob"].contains(ext) else { throw invalid }
      limit = 16 << 30
    case "torrent" where ext == "torrent": limit = 8 << 20
    case "playlist" where ["m3u", "m3u8", "json", "txt"].contains(ext): limit = 4_000_000
    case "sources" where ["json", "txt"].contains(ext): limit = 4_000_000
    case "readPortable": limit = 16 << 20
    default: throw invalid
    }
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard values.isRegularFile == true, values.isSymbolicLink != true,
          (values.fileSize ?? 0) <= limit, kind == "readPortable" || safeName(name) else { throw invalid }
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    if kind != "video" && kind != "torrent" {
      var bytes = Data()
      while let part = try input.read(upToCount: 128 * 1024), !part.isEmpty {
        guard bytes.count + part.count <= limit, !part.contains(0) else { throw invalid }
        bytes.append(part)
      }
      guard let text = String(data: bytes, encoding: .utf8) else { throw invalid }
      if kind == "readPortable" { return text }
      return ["name": name, "data": text]
    }
    let files = FileManager.default
    let support = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true).resolvingSymlinksInPath()
    var dir = support.appendingPathComponent("profile/imports", isDirectory: true)
    guard dir.resolvingSymlinksInPath().path == dir.path else { throw invalid }
    try files.createDirectory(at: dir, withIntermediateDirectories: true)
    guard dir.resolvingSymlinksInPath().path == dir.path else { throw invalid }
    var excluded = URLResourceValues()
    excluded.isExcludedFromBackup = true
    try dir.setResourceValues(excluded)
    let key = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") + "." + ext
    let target = dir.appendingPathComponent(key)
    try Data().write(to: target, options: [.withoutOverwriting])
    var complete = false
    defer { if !complete { try? files.removeItem(at: target) } }
    let output = try FileHandle(forWritingTo: target)
    var total = 0
    while let part = try input.read(upToCount: 256 * 1024), !part.isEmpty {
      total += part.count
      guard total <= limit else { throw invalid }
      try output.write(contentsOf: part)
    }
    try output.close()
    guard total > 0, values.fileSize == nil || values.fileSize == total else { throw invalid }
    complete = true
    return ["name": name, "key": key]
  }
}
