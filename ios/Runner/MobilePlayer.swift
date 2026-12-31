import AVFoundation
import AVKit
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Flutter
import Libmpv
import UIKit

struct IOSPlaybackError: LocalizedError {
  let message: String
  var errorDescription: String? { message }

  init(_ message: String) { self.message = message }
}

// Only the internal player accepts these files. Never widen external playback,
// media probes or the relay's protocol list to cover arbitrary local paths.
private enum IOSPlayerFiles {
  // Dart's resolveSymbolicLinks() returns the POSIX spelling. Foundation may
  // present the same iOS container as /var/... instead of /private/var/....
  static func canonical(_ url: URL) -> String? {
    guard let buffer = realpath(url.path, nil) else { return nil }
    defer { free(buffer) }
    return String(cString: buffer)
  }

  private static func child(_ path: String, folder: String, pattern: String, create: Bool) throws -> URL {
    let invalid = IOSPlaybackError("应用内文件路径无效。")
    let name = (path as NSString).lastPathComponent
    guard path.hasPrefix("/"), name.range(of: pattern, options: .regularExpression) != nil,
          let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: false),
          let base = canonical(support) else { throw invalid }
    let profile = support.appendingPathComponent("profile", isDirectory: true)
    let directory = profile.appendingPathComponent(folder, isDirectory: true)
    let file = directory.appendingPathComponent(name)
    let resolved = base + "/profile/" + folder
    guard path == file.path || path == resolved + "/" + name else { throw invalid }
    for dir in [profile, directory] {
      if create && !FileManager.default.fileExists(atPath: dir.path) {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
      }
      let attrs = try dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
      guard attrs.isDirectory == true, attrs.isSymbolicLink == false else { throw invalid }
    }
    guard canonical(directory) == resolved else { throw invalid }
    return file
  }

  static func imported(_ path: String) throws -> URL {
    let pattern = #"^[a-f0-9]{32}\.(mp4|m4v|mkv|webm|mov|avi|flv|mpeg|mpg|m2ts|ts|wmv|ogv|vob)\z"#
    let file = try child(path, folder: "imports", pattern: pattern, create: false)
    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
    guard values.isRegularFile == true, values.isSymbolicLink == false, canonical(file) == path,
          let bytes = values.fileSize, bytes > 0, bytes <= 16 * 1024 * 1024 * 1024 else {
      throw IOSPlaybackError("导入视频无效。")
    }
    return file
  }

  private static let encoder = CIContext(options: [.cacheIntermediates: false])

  static func capture(_ frame: CVPixelBuffer, path: String) throws {
    let pattern = #"^Togata-[0-9]{8}-[0-9]{6}-[0-9]{3}\.png\z"#
    do {
      let file = try child(path, folder: "screenshots", pattern: pattern, create: true)
      // Use the very buffer presented to Flutter, including native image subtitles.
      guard let png = encoder.pngRepresentation(of: CIImage(cvPixelBuffer: frame), format: .RGBA8,
                                                 colorSpace: CGColorSpaceCreateDeviceRGB(), options: [:]) else {
        throw IOSPlaybackError("无法编码当前画面。")
      }
      try png.write(to: file, options: .withoutOverwriting)
    } catch {
      throw IOSPlaybackError("无法保存留影，请检查文件名和剩余空间。")
    }
  }
}

struct IOSMediaInput {
  let address: String
  let hls: Bool
  let remote: Bool

  init(_ value: String, hls: Bool, bt: Bool = false, allowImported: Bool = false) throws {
    guard !(bt && hls), value.rangeOfCharacter(from: .controlCharacters) == nil else {
      throw IOSPlaybackError("视频地址或播放类型无效。")
    }
    if value.hasPrefix("/") {
      guard allowImported, !hls, !bt, !value.hasPrefix("//") else {
        throw IOSPlaybackError("本地视频不在允许的目录。")
      }
      self.address = try IOSPlayerFiles.imported(value).path
      self.hls = false
      self.remote = false
      return
    }
    guard let uri = URLComponents(string: value),
          uri.scheme == "http", uri.host == "127.0.0.1", uri.percentEncodedHost == "127.0.0.1",
          let port = uri.port, (1024...65535).contains(port),
          uri.user == nil, uri.password == nil, uri.query == nil, uri.fragment == nil, let url = uri.url,
          uri.percentEncodedPath.range(of: #"^/[a-f0-9]{48}/[A-Za-z0-9]+(?:\.[A-Za-z0-9]+)?$"#,
                                      options: .regularExpression) != nil else {
      throw IOSPlaybackError("视频未经过应用内的本机中继。")
    }
    self.address = url.absoluteString
    self.hls = hls
    self.remote = true
  }
}

// Control and probing use serial worker queues. The render context has its own queue.
final class IOSMpvCore {
  private(set) var handle: OpaquePointer?

  init(input: IOSMediaInput, networkTimeout: Int = 12, options: [(String, String)]) throws {
    guard let handle = mpv_create() else { throw IOSPlaybackError("无法创建播放核心。") }
    self.handle = handle
    let directFormats = "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,mpeg,mpegvideo,avi,flv,asf,ogg"
    let protocols = input.hls ? "http,tcp,crypto" : (input.remote ? "http,tcp" : "file")
    var base: [(String, String)] = [
      ("config", "no"), ("terminal", "no"), ("input-default-bindings", "no"),
      ("autoload-files", "no"), ("sub-auto", "no"), ("audio-file-auto", "no"),
      ("resume-playback", "no"), ("save-position-on-quit", "no"), ("cache-on-disk", "no"),
      ("load-unsafe-playlists", "no"), ("access-references", input.hls ? "yes" : "no"),
      ("network-timeout", String(networkTimeout)), ("demuxer", "lavf"),
      ("demuxer-lavf-o", "protocol_whitelist=%\(protocols.utf8.count)%\(protocols)" +
        (input.hls ? "" : ",format_whitelist=%\(directFormats.utf8.count)%\(directFormats)")),
      ("stream-lavf-o", "protocol_whitelist=%\(protocols.utf8.count)%\(protocols)"),
    ]
    // Only the local relay's rewritten HLS may open secondary HTTP resources.
    if input.hls { base.append(("demuxer-lavf-format", "hls")) }
    do {
      for (name, value) in base + options {
        try Self.check(mpv_set_option_string(handle, name, value), "设置 \(name) 失败")
      }
      // MPVKit only ships Lua on macOS; mpv omits the scripting and cURL options when not compiled in.
      for name in ["load-scripts", "ytdl", "osc", "curl-enabled"] {
        let status = mpv_set_option_string(handle, name, "no")
        if status != MPV_ERROR_OPTION_NOT_FOUND.rawValue { try Self.check(status, "禁用 \(name) 失败") }
      }
      try Self.check(mpv_initialize(handle), "播放核心初始化失败")
    } catch {
      close()
      throw error
    }
  }

  static func check(_ code: Int32, _ action: String) throws {
    if code < 0 {
      let why = String(cString: mpv_error_string(code))
      throw IOSPlaybackError("\(action)（\(why)）。")
    }
  }

  func close() {
    if let handle {
      self.handle = nil
      mpv_terminate_destroy(handle)
    }
  }

  deinit { close() }

  func command(_ args: [String]) throws {
    let strings = args.map { strdup($0) }
    defer { strings.forEach { free($0) } }
    guard strings.allSatisfy({ $0 != nil }) else { throw IOSPlaybackError("播放命令内存不足。") }
    var pointers: [UnsafePointer<CChar>?] = strings.map { $0.map { UnsafePointer($0) } } + [nil]
    try pointers.withUnsafeMutableBufferPointer { buffer in
      try Self.check(mpv_command(handle, buffer.baseAddress), "播放命令 \(args[0]) 失败")
    }
  }

  func set(_ name: String, _ value: String) throws {
    try Self.check(mpv_set_property_string(handle, name, value), "设置 \(name) 失败")
  }

  func number(_ name: String) -> Double? {
    var value = 0.0
    guard mpv_get_property(handle, name, MPV_FORMAT_DOUBLE, &value) >= 0, value.isFinite else { return nil }
    return value
  }

  func integer(_ name: String) -> Int64? {
    var value: Int64 = 0
    return mpv_get_property(handle, name, MPV_FORMAT_INT64, &value) >= 0 ? value : nil
  }

  func flag(_ name: String) -> Bool {
    var value: Int32 = 0
    return mpv_get_property(handle, name, MPV_FORMAT_FLAG, &value) >= 0 && value != 0
  }

  var hasVideoFrame: Bool {
    // Check availability, not the value. Progressive frames return false.
    var field: Int32 = 0
    return mpv_get_property(handle, "video-frame-info/interlaced", MPV_FORMAT_FLAG, &field) >= 0
      && !flag("current-tracks/video/albumart") && !flag("current-tracks/video/image")
  }

  func text(_ name: String) -> String? {
    guard let value = mpv_get_property_string(handle, name) else { return nil }
    defer { mpv_free(value) }
    return String(cString: value)
  }

  private func field(_ map: mpv_node, _ name: String) -> mpv_node? {
    guard map.format == MPV_FORMAT_NODE_MAP, let entries = map.u.list?.pointee,
          let keys = entries.keys, let values = entries.values else { return nil }
    for index in 0..<Int(entries.num) {
      if let key = keys[index], String(cString: key) == name { return values[index] }
    }
    return nil
  }

  func subtitleCues(at position: Double, smart: Bool) -> [[String: Any]] {
    var node = mpv_node()
    guard mpv_get_property(handle, "sub-lines", MPV_FORMAT_NODE, &node) >= 0 else { return [] }
    defer { mpv_free_node_contents(&node) }
    guard node.format == MPV_FORMAT_NODE_ARRAY, let list = node.u.list?.pointee,
          let values = list.values else { return [] }
    let from = smart ? position - 45 : position
    let to = position + (smart ? 45 : 20)
    var previous: [[String: Any]] = []
    var lines: [[String: Any]] = []
    for index in 0..<Int(list.num) {
      let row = values[index]
      guard let startField = field(row, "start"), startField.format == MPV_FORMAT_DOUBLE,
            let endField = field(row, "end"), endField.format == MPV_FORMAT_DOUBLE else { continue }
      let start = startField.u.double_, end = endField.u.double_
      guard start >= 0, start <= to, end > from, end > start, end <= 86_400,
            let textField = field(row, "text"), textField.format == MPV_FORMAT_STRING,
            let bytes = textField.u.string else { continue }
      let text = String(cString: bytes).trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty, text.utf16.count <= 640 else { continue }
      let cue: [String: Any] = ["start": start, "end": end, "text": text]
      if end <= position {
        if previous.count == 12 { previous.removeFirst() }
        previous.append(cue)
      } else {
        lines.append(cue)
        if lines.count == 64 { break }
      }
    }
    return previous + lines
  }

  func outsideCache(_ seconds: Double) -> Bool {
    var cache = mpv_node()
    guard mpv_get_property(handle, "demuxer-cache-state", MPV_FORMAT_NODE, &cache) >= 0 else { return false }
    defer { mpv_free_node_contents(&cache) }

    func boundary(_ value: mpv_node?) -> Double? {
      guard let value else { return nil }
      if value.format == MPV_FORMAT_DOUBLE { return value.u.double_ }
      if value.format == MPV_FORMAT_INT64 { return Double(value.u.int64) }
      return nil
    }

    guard let ranges = field(cache, "seekable-ranges"), ranges.format == MPV_FORMAT_NODE_ARRAY,
          let list = ranges.u.list?.pointee else { return false }
    if list.num == 0 { return true }
    guard let values = list.values else { return false }
    for index in 0..<Int(list.num) {
      let range = values[index]
      guard let start = boundary(field(range, "start")), let end = boundary(field(range, "end")),
            start.isFinite, end.isFinite, start <= end else { return false }
      if (start...end).contains(seconds) { return false }
    }
    return true
  }

  func forEachEvent(_ visit: (mpv_event) -> Void) {
    while let event = mpv_wait_event(handle, 0)?.pointee, event.event_id != MPV_EVENT_NONE {
      visit(event)
    }
  }
}

private final class IOSVideoTexture: NSObject, FlutterTexture {
  private let lock = NSLock()
  private var frame: CVPixelBuffer?

  func store(_ frame: CVPixelBuffer?) {
    lock.lock()
    self.frame = frame
    lock.unlock()
  }

  func currentFrame() -> CVPixelBuffer? {
    lock.lock()
    defer { lock.unlock() }
    return frame
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    currentFrame().map { Unmanaged.passRetained($0) }
  }
}

private final class IOSMpvRenderer {
  private let queue = DispatchQueue(label: "app.togata.mpv.render", qos: .userInitiated)
  private let pending: DispatchSourceUserDataAdd
  private let texture: IOSVideoTexture
  private let notify: () -> Void
  private let failure: (String) -> Void
  private var context: OpaquePointer?
  private var pool: CVPixelBufferPool?
  private var width = 1280
  private var height = 720
  private var poolLimit = 4
  private var failed = false

  init(texture: IOSVideoTexture, notify: @escaping () -> Void, failure: @escaping (String) -> Void) {
    self.texture = texture
    self.notify = notify
    self.failure = failure
    pending = DispatchSource.makeUserDataAddSource(queue: queue)
    pending.setEventHandler { [weak self] in self?.render() }
    pending.activate()
  }

  deinit { pending.cancel() }

  func start(_ core: IOSMpvCore) throws {
    try queue.sync {
      let code = "sw".withCString { api in
        var params = [
          mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: api)),
          mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
        ]
        return params.withUnsafeMutableBufferPointer {
          mpv_render_context_create(&context, core.handle, $0.baseAddress)
        }
      }
      try IOSMpvCore.check(code, "无法创建视频纹理")
      mpv_render_context_set_update_callback(context, { opaque in
        guard let opaque else { return }
        Unmanaged<IOSMpvRenderer>.fromOpaque(opaque).takeUnretainedValue().pending.add(data: 1)
      }, Unmanaged.passUnretained(self).toOpaque())
    }
  }

  func resize(width: Int, height: Int) {
    queue.async {
      if self.width != width || self.height != height {
        self.width = width
        self.height = height
        self.pool = nil
        self.render(force: true)
      }
    }
  }

  func reservePictureInPictureBuffers() {
    // The system display layer can retain frames independently of Flutter.
    queue.async { self.poolLimit = 7 }
  }

  func close() {
    queue.sync {
      if let context {
        mpv_render_context_set_update_callback(context, nil, nil)
        mpv_render_context_free(context)
        self.context = nil
      }
      pool = nil
      texture.store(nil)
    }
  }

  private func render(force: Bool = false) {
    guard let context, !failed else { return }
    let update = mpv_render_context_update(context)
    guard force || update & 1 != 0 else { return }
    if pool == nil {
      let format: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      ]
      let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, format as CFDictionary, &pool)
      guard status == kCVReturnSuccess else { reportFailure(); return }
    }
    guard let pool else { reportFailure(); return }
    var buffer: CVPixelBuffer?
    let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: poolLimit]
    let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
      kCFAllocatorDefault, pool, limit as CFDictionary, &buffer
    )
    if status == kCVReturnWouldExceedAllocationThreshold {
      // The consumers can hold all pool buffers briefly; release this mpv frame without reusing one.
      var skip: Int32 = 1
      withUnsafeMutablePointer(to: &skip) { flag in
        var params = [
          mpv_render_param(type: MPV_RENDER_PARAM_SKIP_RENDERING, data: flag),
          mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
        ]
        _ = params.withUnsafeMutableBufferPointer { mpv_render_context_render(context, $0.baseAddress) }
      }
      return
    }
    guard status == kCVReturnSuccess, let buffer,
          CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { reportFailure(); return }
    guard let pixels = CVPixelBufferGetBaseAddress(buffer) else {
      CVPixelBufferUnlockBaseAddress(buffer, [])
      reportFailure()
      return
    }
    var stride = CVPixelBufferGetBytesPerRow(buffer)
    var size = [Int32(width), Int32(height)]
    let code = size.withUnsafeMutableBufferPointer { dimensions in
      withUnsafeMutablePointer(to: &stride) { rowBytes in
        "bgr0".withCString { format in
          var params = [
            mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: dimensions.baseAddress),
            mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: UnsafeMutableRawPointer(mutating: format)),
            mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: rowBytes),
            mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: pixels),
            mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
          ]
          return params.withUnsafeMutableBufferPointer { mpv_render_context_render(context, $0.baseAddress) }
        }
      }
    }
    if code >= 0 {
      // mpv writes BGRX; Flutter composites BGRA, so set the fourth byte opaque.
      for y in 0..<height {
        let row = pixels.advanced(by: y * stride).assumingMemoryBound(to: UInt32.self)
        for x in 0..<width { row[x] |= 0xff000000 }
      }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    guard code >= 0 else { reportFailure(); return }
    texture.store(buffer)
    notify()
  }

  private func reportFailure() {
    failed = true
    failure("无法输出视频画面，请重新打开或更换线路。")
  }
}

// Keep the same start, rebuffer and low-throughput thresholds as _Recovery
// in lib/player/engine.dart, with the Android phone's 64 MiB forward cache.
private struct IOSBTRecovery {
  static let budgetMiB = 64
  var bytes: Int64
  private var target: Double?
  private var first: Double?
  private var stall: Double?
  private var last: Double?
  private var hits = 0
  private(set) var seconds = 0.5

  init(bytes: Int64, position: Double) {
    self.bytes = bytes
    self.target = position
  }

  mutating func seek(_ position: Double) {
    target = position
    first = nil
    stall = nil
    seconds = 0.5
  }

  mutating func observe(now: Double, position: Double, duration: Double, waiting: Bool) {
    if let target {
      if first == nil, !waiting, abs(position - target) < 2 { first = position }
      guard let first, position >= first + 0.5 else { return }
      self.target = nil
    }
    if waiting {
      if stall == nil {
        hits = min(2, hits + 1)
        stall = now
      }
      if let stall, now - stall >= 20 { seconds = min(seconds, 6) }
      return
    }
    if stall != nil { last = now }
    stall = nil
    if let last, now - last >= 90 { hits = 0 }
    let capacity = 0.7 * Double(Self.budgetMiB * 1048576)
    let ceiling = bytes > 0 && duration > 0 ? floor(capacity * duration / Double(bytes)) : 24
    seconds = min(Double(12 + 6 * hits), max(2, ceiling))
  }
}

// Match Android's _holdSpeed. mpv deducts speed × output latency from audio-pts.
struct IOSHoldSync {
  private let until: Double
  private let rateChange: Double

  init?(rateChange: Double, ptsJump: Double, now: Double) {
    let queued = ptsJump / rateChange
    guard queued >= 0.15, queued <= 0.5 else { return nil }
    until = now + queued
    self.rateChange = rateChange
  }

  func delay(at now: Double) -> Double? {
    now < until ? (until - now) * rateChange : nil
  }
}

private struct IOSPiPPlaybackState {
  let position: Double
  let duration: Double
  let rate: Double
  let paused: Bool
}

private final class IOSPlaybackSession {
  let texture = IOSVideoTexture()
  let bt: Bool
  var id: Int64 = 0
  var brightness: Double?
  var originalBrightness: CGFloat?
  let frames = DispatchSource.makeUserDataAddSource(queue: .main)
  private var core: IOSMpvCore?
  private var renderer: IOSMpvRenderer?
  private var events: DispatchSourceTimer?
  private var holdTimer: DispatchSourceTimer?
  private static let autosync = "30"
  private var loading = true
  private var started = false
  private var frameReady = false
  private var recovery: IOSBTRecovery?
  private var error = ""
  private var aspect = 16.0 / 9.0
  private var pendingSeek: (target: Double, sent: Double, ticket: Int64?, seen: Bool)?
  private var queuedSeek: DispatchWorkItem?
  private var lastSeek = -1.0
  private var seekPreroll = 0
  private var interruptTicket: Int64?
  private let queue: DispatchQueue
  private var pictureInPictureState: ((IOSPiPPlaybackState?) -> Void)?

  init(queue: DispatchQueue, bt: Bool) {
    self.queue = queue
    self.bt = bt
  }

  func start(input: IOSMediaInput, position: Double, speed: Double, volume: Double,
             paused: Bool, torrentBytes: Int64) throws {
    // Local TS needs preroll to avoid landing on the next keyframe.
    seekPreroll = !input.remote && input.address.lowercased().hasSuffix(".ts") ? 2 : 0
    var options = [
      ("hr-seek-demuxer-offset", String(seekPreroll)),
      ("vo", "libmpv"), ("hwdec", "videotoolbox-copy"), ("keep-open", "yes"),
      ("sub-visibility", "no"), ("sid", "no"), ("osd-level", "0"),
      // Limit old-speed audio before a 2× hold. Changing this on press would reopen the audio output.
      ("audio-buffer", "0.08"), ("autosync", Self.autosync),
      ("pause", paused ? "yes" : "no"),
      ("demuxer-max-bytes", "\(IOSBTRecovery.budgetMiB)MiB"), ("demuxer-max-back-bytes", bt ? "32MiB" : "16MiB"),
      ("speed", String(speed)), ("volume", String(volume * 100)), ("start", String(position)),
    ]
    if bt {
      recovery = IOSBTRecovery(bytes: torrentBytes, position: position)
      options += [
        ("cache", "yes"), ("cache-secs", "240"), ("cache-pause", "yes"),
        ("cache-pause-initial", "no"), ("cache-pause-wait", "0.5"),
      ]
    }
    let core = try IOSMpvCore(input: input, networkTimeout: bt ? 85 : 12, options: options)
    self.core = core
    let renderer = IOSMpvRenderer(texture: texture, notify: { [frames] in frames.add(data: 1) }) { [weak self] message in
      self?.queue.async { [weak self] in
        guard let self, self.core != nil else { return }
        self.error = message
        self.close()
      }
    }
    self.renderer = renderer
    try renderer.start(core)
    try core.command(["loadfile", input.address, "replace"])
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now(), repeating: .milliseconds(80), leeway: .milliseconds(20))
    timer.setEventHandler { [weak self] in self?.readEvents() }
    events = timer
    timer.activate()
  }

  func close() {
    pictureInPictureState?(nil)
    pictureInPictureState = nil
    cancelSeeks()
    holdTimer?.cancel()
    holdTimer = nil
    events?.cancel()
    events = nil
    renderer?.close()
    renderer = nil
    core?.close()
    core = nil
  }

  func suspend() {
    guard let core else { return }
    do {
      try core.set("pause", "yes")
      try resetHoldSync(core)
    } catch let failure {
      if error.isEmpty { error = failure.localizedDescription }
    }
  }

  func observePictureInPicture(_ update: @escaping (IOSPiPPlaybackState?) -> Void) {
    pictureInPictureState = update
    renderer?.reservePictureInPictureBuffers()
    readEvents()
  }

  func pictureInPictureControl(playing: Bool) {
    do {
      _ = try control(playing ? "play" : "pause", [:])
    } catch let failure {
      error = failure.localizedDescription
    }
    readEvents()
  }

  private func readEvents() {
    guard let core else { return }
    defer {
      if let update = pictureInPictureState {
        if error.isEmpty, let position = core.number("time-pos") {
          let paused = core.flag("pause") || core.flag("eof-reached") || core.flag("idle-active")
          let stalled = core.flag("seeking") || core.flag("paused-for-cache")
          update(IOSPiPPlaybackState(position: max(0, position), duration: core.number("duration") ?? 0,
                                     rate: paused || stalled ? 0 : core.number("speed") ?? 1, paused: paused))
        } else {
          update(nil)
        }
      }
    }
    core.forEachEvent { event in
      switch event.event_id {
      case MPV_EVENT_FILE_LOADED:
        loading = false
        if bt, recovery?.bytes == 0 { recovery?.bytes = core.integer("file-size") ?? 0 }
      case MPV_EVENT_SEEK:
        if let seek = pendingSeek, !seek.seen {
          pendingSeek?.seen = true
          interruptTicket = seek.ticket
        }
      case MPV_EVENT_PLAYBACK_RESTART:
        started = true
        if let seek = pendingSeek, seek.seen, let position = core.number("time-pos") {
          let fps = core.number("container-fps") ?? 0
          let tolerance = fps > 0 ? min(0.5, max(0.08, 2 / fps)) : 0.25
          let ahead = core.flag("pause") ? 0 : 0.1 * (core.number("speed") ?? 1)
          let offset = position - seek.target
          if offset >= -tolerance, offset <= tolerance + ahead {
            pendingSeek = nil
            lastSeek = ProcessInfo.processInfo.systemUptime
          }
        }
      case MPV_EVENT_VIDEO_RECONFIG:
        let width = core.number("video-out-params/dw") ?? 0
        let height = core.number("video-out-params/dh") ?? 0
        if width > 0, height > 0 {
          aspect = width / height
          let scale = min(1, 1280 / max(width, height), 720 / min(width, height))
          renderer?.resize(width: max(1, Int(width * scale)), height: max(1, Int(height * scale)))
        }
      case MPV_EVENT_END_FILE:
        loading = false
        started = false
        frameReady = false
        cancelSeeks()
        if let end = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee,
           end.reason == MPV_END_FILE_REASON_ERROR, error.isEmpty {
          error = "播放失败（\(String(cString: mpv_error_string(end.error)))），请检查连接或更换线路。"
        }
      default:
        break
      }
    }
    guard started, error.isEmpty, let previous = recovery?.seconds,
          pendingSeek == nil, queuedSeek == nil, !core.flag("pause"), !core.flag("seeking"),
          !core.flag("eof-reached"), let position = core.number("time-pos") else { return }
    recovery?.observe(now: ProcessInfo.processInfo.systemUptime, position: position,
                      duration: core.number("duration") ?? 0, waiting: core.flag("paused-for-cache"))
    if let seconds = recovery?.seconds, seconds != previous {
      do {
        try core.set("file-local-options/cache-pause-wait", String(seconds))
      } catch let failure {
        error = failure.localizedDescription
      }
    }
  }

  private func cancelSeeks() {
    queuedSeek?.cancel()
    queuedSeek = nil
    pendingSeek = nil
    interruptTicket = nil
  }

  private func seek(_ core: IOSMpvCore, to target: Double, ticket: Int64?) throws {
    queuedSeek?.cancel()
    queuedSeek = nil
    let now = ProcessInfo.processInfo.systemUptime
    // A → B → A during a pending piece read keeps the first A alive.
    if bt, let seek = pendingSeek, seek.target == target, now - seek.sent < 1 { return }
    let distance = target - (core.number("time-pos") ?? 0)
    let distant = abs(distance) > 1 && (distance < 0 || distance > (core.number("demuxer-cache-duration") ?? 0))
    if bt, distant, pendingSeek != nil || now - lastSeek <= 0.4 {
      let work = DispatchWorkItem { [weak self] in
        guard let self, let core = self.core else { return }
        self.readEvents()
        guard self.queuedSeek != nil, self.error.isEmpty else { return }
        self.queuedSeek = nil
        do {
          try self.issueSeek(core, target: target, ticket: ticket)
        } catch {
          self.error = error.localizedDescription
        }
      }
      queuedSeek = work
      queue.asyncAfter(deadline: .now() + .milliseconds(pendingSeek == nil ? 64 : 150), execute: work)
    } else {
      try issueSeek(core, target: target, ticket: ticket)
    }
  }

  private func issueSeek(_ core: IOSMpvCore, target: Double, ticket: Int64?) throws {
    try resetHoldSync(core)
    let interrupt = bt && ticket != nil && core.outsideCache(target)
    if bt {
      try core.set("file-local-options/cache-pause-wait", "0.5")
      recovery?.seek(target)
    }
    try core.command(["seek", String(target), "absolute+exact"])
    interruptTicket = nil
    if bt {
      pendingSeek = (target, ProcessInfo.processInfo.systemUptime, interrupt ? ticket : nil, false)
    }
  }

  private func resetHoldSync(_ core: IOSMpvCore) throws {
    guard let timer = holdTimer else { return }
    timer.cancel()
    holdTimer = nil
    try core.set("autosync", Self.autosync)
    try core.set("audio-delay", "0")
  }

  private func updateHoldSync(_ core: IOSMpvCore, _ sync: IOSHoldSync) throws {
    // AudioUnit stops on pause. Its previous device latency is no longer a
    // reliable estimate for the audio still queued in mpv.
    guard let delay = sync.delay(at: ProcessInfo.processInfo.systemUptime), !core.flag("core-idle") else {
      return try resetHoldSync(core)
    }
    try core.set("audio-delay", String(delay))
    guard holdTimer == nil else { return }
    try core.set("autosync", "3")
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8), leeway: .milliseconds(1))
    timer.setEventHandler { [weak self] in
      guard let self, let core = self.core else { return }
      do {
        try self.updateHoldSync(core, sync)
      } catch {
        self.error = error.localizedDescription
        self.close()
      }
    }
    holdTimer = timer
    timer.activate()
  }

  private func tracks(_ core: IOSMpvCore, _ type: String) -> [[String: Any]] {
    let bitmap: Set<String> = [
      "hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub", "pgssub", "dvdsub", "dvbsub",
    ]
    let count = core.integer("track-list/count") ?? 0
    var rows: [[String: Any]] = []
    var images: [[String: Any]] = []
    for index in 0..<count {
      let path = "track-list/\(index)"
      guard core.text("\(path)/type") == type,
            !core.flag("\(path)/external"),
            let id = core.integer("\(path)/id") else { continue }
      let image = type == "sub" && bitmap.contains(core.text("\(path)/codec")?.lowercased() ?? "")
      let parts = [core.text("\(path)/title"), core.text("\(path)/lang")].compactMap { $0 }
        .filter { !$0.isEmpty && $0 != "und" }
      let label = parts.isEmpty ? (type == "sub" ? "字幕" : "音轨") : parts.joined(separator: " · ")
      var row: [String: Any] = ["id": String(id), "selected": core.flag("\(path)/selected")]
      if type == "sub" { row["image"] = image }
      // Keep existing text labels stable when an earlier bitmap track is present.
      if image {
        row["label"] = "\(label) · 图片 #\(images.count + 1)"
        images.append(row)
      } else {
        row["label"] = "\(label) #\(rows.count + 1)"
        rows.append(row)
      }
    }
    return rows + images
  }

  func control(_ method: String, _ args: [String: Any]) throws -> Any? {
    guard let core else { throw IOSPlaybackError(error.isEmpty ? "播放器会话已关闭。" : error) }
    switch method {
    case "state":
      readEvents()
      let actualPosition = core.number("time-pos")
      let position = actualPosition ?? 0
      let ended = core.flag("eof-reached")
      let duration = core.number("duration") ?? 0
      let buffering = error.isEmpty && !ended &&
        (loading || queuedSeek != nil || core.flag("paused-for-cache") || core.flag("seeking"))
      let width = core.integer("width") ?? 0
      let height = core.integer("height") ?? 0
      if !frameReady, started, width > 0, height > 0, core.hasVideoFrame, texture.currentFrame() != nil {
        frameReady = true
      }
      let subtitles = tracks(core, "sub")
      let showText = subtitles.contains { $0["selected"] as? Bool == true && $0["image"] as? Bool == false }
      let subtitle = showText ? String((core.text("sub-text") ?? "").prefix(4096)) : ""
      var state: [String: Any] = [
        "positionMs": Self.milliseconds(ended ? max(duration, position) : position),
        "durationMs": Self.milliseconds(duration),
        "bufferedMs": Self.milliseconds(max(position, core.number("demuxer-cache-time") ?? 0)),
        "playing": error.isEmpty && !buffering && !ended && !core.flag("pause") && !core.flag("idle-active"),
        "buffering": buffering, "ended": ended, "error": error, "aspect": aspect, "btStats": "",
        "recovery": recovery?.seconds ?? 0,
        "frameReady": frameReady, "width": width, "height": height,
        "subtitle": subtitle,
        "subtitleStartMs": Self.milliseconds(subtitle.isEmpty ? 0 : (core.number("sub-start") ?? 0)),
        "subtitleEndMs": Self.milliseconds(subtitle.isEmpty ? 0 : (core.number("sub-end") ?? 0)),
        "audioTracks": tracks(core, "audio"), "textTracks": subtitles,
      ]
      // positionMs retains its existing end-of-playback display behavior.
      // Expose the real clock separately so Flutter can recognize early EOF.
      state["actualPositionMs"] = actualPosition.map { Self.milliseconds($0) as Any } ?? NSNull()
      if args["diagnostics"] as? Bool == true {
        state["codec"] = core.text("current-tracks/video/codec")
        state["decoder"] = core.text("hwdec-current")
        state["fps"] = core.number("container-fps")
        state["audio"] = core.text("current-tracks/audio/codec")
        state["buffer"] = core.number("demuxer-cache-duration")
        state["dropped"] = core.integer("frame-drop-count")
        state["color"] = ["pixelformat", "primaries", "gamma"]
          .compactMap { core.text("video-params/\($0)") }.joined(separator: " · ")
      }
      if let interruptTicket, queuedSeek == nil {
        state["interruptTicket"] = interruptTicket
        self.interruptTicket = nil
      }
      return state
    case "subtitleCues":
      let position = try MobilePlayer.number(args, "positionMs") / 1000
      guard let smart = args["smart"] as? Bool else { throw IOSPlaybackError("字幕预读模式无效。") }
      return core.subtitleCues(at: position, smart: smart)
    case "play":
      guard error.isEmpty else { throw IOSPlaybackError(error) }
      if core.flag("eof-reached") { try seek(core, to: 0, ticket: nil) }
      try core.set("pause", "no")
    case "pause":
      try core.set("pause", "yes")
      try resetHoldSync(core)
    case "seek":
      readEvents()
      guard !loading, error.isEmpty else { throw IOSPlaybackError("影片还没有加载完成。") }
      let seconds = max(0, try MobilePlayer.number(args, "positionMs") / 1000)
      let duration = core.number("duration") ?? 0
      let target = duration > 0 ? min(seconds, duration) : seconds
      let ticket = (args["ticket"] as? NSNumber)?.int64Value
      try seek(core, to: target, ticket: ticket)
    case "capture":
      readEvents()
      guard let path = args["path"] as? String, started, core.hasVideoFrame, error.isEmpty, queuedSeek == nil,
            !core.flag("seeking"), !core.flag("paused-for-cache"), !core.flag("eof-reached"),
            let frame = texture.currentFrame() else { throw IOSPlaybackError("请在画面就绪后留影。") }
      try IOSPlayerFiles.capture(frame, path: path)
    case "subtitleDelay":
      let seconds = try MobilePlayer.number(args, "seconds")
      try core.set("sub-delay", String(min(600, max(-600, seconds))))
    case "speed":
      let speed = MobilePlayer.speed(try MobilePlayer.number(args, "speed"))
      // A quick release leaves mixed rates in the queue. Drop the first
      // correction before switching back instead of compensating twice.
      guard args["hold"] as? Bool == true, holdTimer == nil,
            let previous = core.number("speed"), let before = core.number("audio-pts") else {
        try resetHoldSync(core)
        try core.set("speed", String(speed))
        return nil
      }
      try core.set("speed", String(speed))
      if let after = core.number("audio-pts"),
         let sync = IOSHoldSync(rateChange: speed - previous, ptsJump: before - after,
                                now: ProcessInfo.processInfo.systemUptime) {
        try updateHoldSync(core, sync)
      }
    case "volume":
      let delta = try MobilePlayer.number(args, "delta")
      let volume = MobilePlayer.level((core.number("volume") ?? 100) / 100 + delta)
      try core.set("volume", String(volume * 100))
      return volume
    case "audio", "subtitle":
      guard let id = args["id"] as? String else { throw IOSPlaybackError("缺少轨道编号。") }
      if method == "subtitle", id.isEmpty {
        try core.set("sub-visibility", "no")
        try core.set("sid", "no")
        try core.set("file-local-options/hr-seek-demuxer-offset", String(seekPreroll))
      } else {
        let rows = tracks(core, method == "subtitle" ? "sub" : "audio")
        guard let track = rows.first(where: { $0["id"] as? String == id }) else {
          throw IOSPlaybackError("轨道已改变，请重新选择。")
        }
        let image = track["image"] as? Bool == true
        if method == "audio" { try resetHoldSync(core) }
        if method == "subtitle", !image { try core.set("sub-visibility", "no") }
        try core.set(method == "subtitle" ? "sid" : "aid", id)
        if method == "subtitle" {
          try core.set("file-local-options/hr-seek-demuxer-offset", String(max(seekPreroll, image ? 1 : 0)))
        }
        if image { try core.set("sub-visibility", "yes") }
      }
    default:
      return FlutterMethodNotImplemented
    }
    return nil
  }

  private static func milliseconds(_ seconds: Double) -> Int64 {
    Int64((max(0, min(seconds, 1_000_000_000)) * 1000).rounded())
  }
}

@MainActor
private final class IOSPiPView: UIView {
  override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
  var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

@MainActor
private final class IOSPictureInPicture: NSObject, AVPictureInPictureControllerDelegate,
                                        @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {
  private let view = IOSPiPView()
  private let timebase: CMTimebase
  private var controller: AVPictureInPictureController!
  private var startResult: FlutterResult?
  private var starting = false
  private var restoring = false
  private var format: CMVideoFormatDescription?
  private(set) var renderFailed = false
  private(set) var automatic = false
  private var aspect = 1.0
  private var state: IOSPiPPlaybackState?
  private let onStarted: () -> Void
  private let onStopped: (Bool) -> Void
  private let setPlaying: (Bool) -> Void

  init(window: UIWindow, onStarted: @escaping () -> Void, onStopped: @escaping (Bool) -> Void,
       setPlaying: @escaping (Bool) -> Void) throws {
    var timebase: CMTimebase?
    guard CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(),
                                          timebaseOut: &timebase) == 0, let timebase else {
      throw IOSPlaybackError("无法建立小窗播放时钟。")
    }
    self.timebase = timebase
    self.onStarted = onStarted
    self.onStopped = onStopped
    self.setPlaying = setPlaying
    super.init()
    view.isUserInteractionEnabled = false
    view.displayLayer.controlTimebase = timebase
    view.displayLayer.videoGravity = .resizeAspect
    // Flutter owns the visible picture. The layer below it is the in-window PiP source.
    window.insertSubview(view, at: 0)
    let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: view.displayLayer,
                                                           playbackDelegate: self)
    controller = AVPictureInPictureController(contentSource: source)
    controller.delegate = self
    // Seeking stays in the main player, which owns BT seek tickets and range interrupts.
    controller.requiresLinearPlayback = true
  }

  var active: Bool { controller.isPictureInPictureActive }

  var mayEnterBackground: Bool {
    active || starting || (controller.canStartPictureInPictureAutomaticallyFromInline &&
                           controller.isPictureInPicturePossible)
  }

  func configure(automatic: Bool, aspect: Double) {
    self.automatic = automatic
    controller.canStartPictureInPictureAutomaticallyFromInline = automatic && !renderFailed
    self.aspect = aspect
    layout()
  }

  private func layout() {
    guard let window = view.window else { return }
    let frame = AVMakeRect(aspectRatio: CGSize(width: aspect, height: 1), insideRect: window.bounds)
    if frame != view.frame { view.frame = frame }
  }

  func enqueue(_ frame: CVPixelBuffer) {
    guard !renderFailed else { return }
    layout()
    let layer = view.displayLayer
    if layer.requiresFlushToResumeDecoding {
      layer.flush()
    } else if layer.status == .failed {
      stopForRenderError(layer.error?.localizedDescription ?? "无法输出小窗画面。")
      return
    }
    guard layer.isReadyForMoreMediaData else { return }
    if format.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: frame) }) ?? true {
      let result = CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: frame,
                                                                formatDescriptionOut: &format)
      guard result == 0 else {
        stopForRenderError("无法创建小窗视频帧格式（\(result)）。")
        return
      }
    }
    var sample: CMSampleBuffer?
    var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTimebaseGetTime(timebase),
                                    decodeTimeStamp: .invalid)
    guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: frame,
                                                    formatDescription: format!, sampleTiming: &timing,
                                                    sampleBufferOut: &sample) == 0, let sample,
          let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) else {
      stopForRenderError("无法封装小窗视频帧。")
      return
    }
    // mpv has already scheduled the frame against audio, so AVKit displays it immediately.
    let attachment = Unmanaged<CFMutableDictionary>.fromOpaque(CFArrayGetValueAtIndex(attachments, 0))
      .takeUnretainedValue()
    CFDictionarySetValue(attachment, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                         Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    layer.enqueue(sample)
  }

  private func stopForRenderError(_ message: String) {
    renderFailed = true
    controller.canStartPictureInPictureAutomaticallyFromInline = false
    NSLog("Togata PiP: %@", message)
    if active { controller.stopPictureInPicture() }
  }

  func updatePlayback(_ state: IOSPiPPlaybackState?) {
    let old = self.state
    self.state = state
    // Let the display clock run between updates. Re-anchor on seeks, rate changes or drift.
    if let state, old?.rate != state.rate || abs(CMTimebaseGetTime(timebase).seconds - state.position) > 0.15 {
      let time = CMTime(seconds: state.position, preferredTimescale: 1_000)
      let clock = CMClockGetTime(CMClockGetHostTimeClock())
      CMTimebaseSetRateAndAnchorTime(timebase, rate: state.rate, anchorTime: time, immediateSourceTime: clock)
    }
    if old?.paused != state?.paused || old?.rate != state?.rate || old?.duration != state?.duration {
      controller.invalidatePlaybackState()
    }
    if state == nil, active { controller.stopPictureInPicture() }
  }

  func enter(aspect: Double, result: @escaping FlutterResult) {
    if active {
      result(true)
      return
    }
    guard !renderFailed else {
      result(FlutterError(code: "pip", message: "无法输出小窗画面，请重新打开视频。", details: nil))
      return
    }
    guard !starting, controller.isPictureInPicturePossible else { result(false); return }
    self.aspect = aspect
    layout()
    startResult = result
    starting = true
    controller.startPictureInPicture()
  }

  func stopWhenBackgroundStartFails() {
    let result = startResult
    startResult = nil
    starting = false
    result?(false)
    onStopped(false)
  }

  func close() {
    let wasShowing = active || starting
    controller.delegate = nil
    controller.canStartPictureInPictureAutomaticallyFromInline = false
    if active { controller.stopPictureInPicture() }
    controller.contentSource = nil
    startResult?(false)
    startResult = nil
    view.displayLayer.flushAndRemoveImage()
    view.removeFromSuperview()
    if wasShowing { onStopped(false) }
  }

  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    starting = true
    onStarted()
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    starting = false
    let result = startResult
    startResult = nil
    result?(true)
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController,
                                  failedToStartPictureInPictureWithError error: Error) {
    NSLog("Togata PiP: %@", error.localizedDescription)
    let result = startResult
    startResult = nil
    starting = false
    result?(FlutterError(code: "pip", message: "系统无法打开小窗。", details: nil))
    onStopped(false)
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController,
                                  restoreUserInterfaceForPictureInPictureStopWithCompletionHandler complete: @escaping @Sendable (Bool) -> Void) {
    restoring = view.window != nil
    complete(restoring)
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    let restored = restoring
    restoring = false
    starting = false
    let result = startResult
    startResult = nil
    result?(false)
    onStopped(restored)
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
    setPlaying(playing)
  }

  func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
    guard let state else { return .invalid }
    let duration = state.duration > 0
      ? CMTimeMaximum(CMTime(seconds: state.duration, preferredTimescale: 1_000), CMTimebaseGetTime(timebase))
      : .positiveInfinity
    return CMTimeRange(start: .zero, duration: duration)
  }

  func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
    state?.paused ?? true
  }

  func pictureInPictureController(_ controller: AVPictureInPictureController,
                                  didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

  func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval interval: CMTime,
                                  completion: @escaping @Sendable () -> Void) {
    completion()
  }

  func pictureInPictureControllerShouldProhibitBackgroundAudioPlayback(_ controller: AVPictureInPictureController) -> Bool {
    true
  }
}

@MainActor
final class MobilePlayer {
  private let registry: FlutterTextureRegistry
  private let queue = DispatchQueue(label: "app.togata.mpv.control", qos: .userInitiated)
  private var current: IOSPlaybackSession?
  private var observers: [NSObjectProtocol] = []
  private var foreground = true
  private var idleTimerWasDisabled: Bool?
  private var pictureInPicture: IOSPictureInPicture?
  private var backgroundCheck: DispatchWorkItem?

  init(registry: FlutterTextureRegistry) {
    self.registry = registry
    foreground = UIApplication.shared.applicationState != .background
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.suspend(background: false) }
      },
      center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.suspend(background: true) }
      },
      center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.foreground = true
          self.backgroundCheck?.cancel()
          self.backgroundCheck = nil
          if let session = self.current {
            self.applyBrightness(session)
            self.registry.textureFrameAvailable(session.id)
            if let picture = self.pictureInPicture, let frame = session.texture.currentFrame() { picture.enqueue(frame) }
          }
        }
      },
    ]
  }

  deinit {
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    guard let current else { return }
    current.frames.cancel()
    let registry = registry
    let idleTimerWasDisabled = idleTimerWasDisabled
    let pictureInPicture = pictureInPicture
    backgroundCheck?.cancel()
    DispatchQueue.main.async {
      pictureInPicture?.close()
      registry.unregisterTexture(current.id)
      if let original = current.originalBrightness { UIScreen.main.brightness = original }
      if let idleTimerWasDisabled { UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled }
    }
    queue.async {
      current.close()
      if pictureInPicture != nil { Self.deactivateAudio() }
    }
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    do {
      if call.method == "open" {
        try open(args, result: result)
        return
      }
      guard let session = current, (args["textureId"] as? NSNumber)?.int64Value == session.id else {
        if call.method == "subtitleCues" {
          result([[String: Any]]())
          return
        }
        result(FlutterError(code: "stale", message: "播放器会话已关闭或切换。", details: nil))
        return
      }
      if !foreground && ["play", "brightness", "capture"].contains(call.method) {
        result(FlutterError(code: "background", message: "应用在后台，不能继续操作播放器。", details: nil))
        return
      }
      switch call.method {
      case "close":
        closeCurrent()
        result(nil)
      case "brightness":
        let delta = try Self.number(args, "delta")
        let value = Self.level(Double(UIScreen.main.brightness) + delta)
        session.brightness = value
        applyBrightness(session)
        result(value)
      default:
        queue.async {
          do {
            let value = try session.control(call.method, args)
            DispatchQueue.main.async {
              if self.current === session, call.method == "state", let state = value as? [String: Any] {
                self.keepAwake(self.foreground && state["playing"] as? Bool == true)
              }
              result(value)
            }
          } catch {
            DispatchQueue.main.async {
              if self.current === session, call.method == "state" { self.keepAwake(false) }
              result(Self.failure(error))
            }
          }
        }
      }
    } catch {
      result(Self.failure(error))
    }
  }

  func handlePictureInPicture(_ call: FlutterMethodCall, from host: UIViewController?,
                              emit: @escaping (String, [String: Any]) -> Void, result: @escaping FlutterResult) {
    guard ["prepare", "update", "enter"].contains(call.method) else { result(FlutterMethodNotImplemented); return }
    guard let args = call.arguments as? [String: Any], let session = current,
          (args["textureId"] as? NSNumber)?.int64Value == session.id else {
      result(FlutterError(code: "stale", message: "播放器会话已关闭或切换。", details: nil))
      return
    }
    do {
      let aspect = try Self.number(args, "aspect")
      guard aspect > 0 else { throw IOSPlaybackError("小窗画幅无效。") }
      if call.method == "enter" {
        guard foreground, let pictureInPicture else { result(false); return }
        pictureInPicture.enter(aspect: aspect, result: result)
        return
      }
      guard let automatic = args["auto"] as? Bool else { throw IOSPlaybackError("缺少小窗自动播放设置。") }
      if call.method == "update" {
        pictureInPicture?.configure(automatic: automatic, aspect: aspect)
        result(nil)
        return
      }
      guard AVPictureInPictureController.isPictureInPictureSupported(), let window = host?.viewIfLoaded?.window else {
        result(false)
        return
      }
      if let pictureInPicture {
        pictureInPicture.configure(automatic: automatic, aspect: aspect)
        result(true)
        return
      }

      let audio = AVAudioSession.sharedInstance()
      try audio.setCategory(.playback, mode: .moviePlayback)
      let picture = try IOSPictureInPicture(window: window, onStarted: {
        emit("started", ["textureId": session.id])
      }, onStopped: { [weak self] restored in
        let background = !restored && UIApplication.shared.applicationState == .background
        guard let self, self.current === session else {
          emit("stopped", ["textureId": session.id, "background": background])
          return
        }
        self.backgroundCheck?.cancel()
        self.backgroundCheck = nil
        if background {
          self.queue.async {
            session.suspend()
            DispatchQueue.main.async { emit("stopped", ["textureId": session.id, "background": true]) }
          }
        } else {
          emit("stopped", ["textureId": session.id, "background": false])
        }
      }, setPlaying: { [queue] playing in
        queue.async { session.pictureInPictureControl(playing: playing) }
      })
      picture.configure(automatic: false, aspect: aspect)
      if let frame = session.texture.currentFrame() { picture.enqueue(frame) }
      guard !picture.renderFailed else {
        picture.close()
        throw IOSPlaybackError("无法输出小窗画面。")
      }
      do {
        try audio.setActive(true)
      } catch {
        picture.close()
        throw error
      }
      pictureInPicture = picture
      picture.configure(automatic: automatic, aspect: aspect)
      queue.async {
        session.observePictureInPicture { [weak picture] state in
          DispatchQueue.main.async { picture?.updatePlayback(state) }
        }
      }
      result(true)
    } catch {
      NSLog("Togata PiP: %@", error.localizedDescription)
      result(FlutterError(code: "pip", message: "无法准备小窗播放。", details: nil))
    }
  }

  private func open(_ args: [String: Any], result: @escaping FlutterResult) throws {
    guard foreground else { throw IOSPlaybackError("应用在后台，不能开始播放。") }
    guard let address = args["url"] as? String else { throw IOSPlaybackError("缺少视频地址。") }
    let bt = args["bt"] as? Bool == true
    let input = try IOSMediaInput(address, hls: args["hls"] as? Bool == true, bt: bt, allowImported: true)
    let torrentBytes = max(0, (args["torrentBytes"] as? NSNumber)?.int64Value ?? 0)
    let paused = args["paused"] as? Bool == true
    let position = max(0, args["positionMs"] == nil ? 0 : try Self.number(args, "positionMs") / 1000)
    let speed = Self.speed(args["speed"] == nil ? 1 : try Self.number(args, "speed"))
    let volume = Self.level(args["volume"] == nil ? 1 : try Self.number(args, "volume"))
    let brightness = args["brightness"] == nil ? nil : Self.level(try Self.number(args, "brightness"))
    closeCurrent()
    let session = IOSPlaybackSession(queue: queue, bt: bt)
    session.frames.setEventHandler { [weak self, weak session] in
      MainActor.assumeIsolated {
        guard let self, let session, self.current === session else { return }
        if self.foreground { self.registry.textureFrameAvailable(session.id) }
        if let picture = self.pictureInPicture, let frame = session.texture.currentFrame() { picture.enqueue(frame) }
      }
    }
    session.frames.activate()
    // FlutterEngine on iOS assigns the first texture ID 0 (nextTextureId++).
    session.id = registry.register(session.texture)
    session.brightness = brightness
    current = session
    applyBrightness(session)
    queue.async {
      do {
        try session.start(input: input, position: position, speed: speed, volume: volume,
                          paused: paused, torrentBytes: torrentBytes)
        DispatchQueue.main.async {
          if self.current === session { result(session.id) }
          else { result(FlutterError(code: "stale", message: "播放器会话已关闭或切换。", details: nil)) }
        }
      } catch {
        DispatchQueue.main.async {
          if self.current === session { self.closeCurrent() }
          result(Self.failure(error))
        }
      }
    }
  }

  private func closeCurrent() {
    guard let session = current else { return }
    current = nil
    backgroundCheck?.cancel()
    backgroundCheck = nil
    let picture = pictureInPicture
    pictureInPicture = nil
    picture?.close()
    keepAwake(false)
    restoreBrightness(session)
    session.frames.cancel()
    registry.unregisterTexture(session.id)
    queue.async {
      session.close()
      if picture != nil { Self.deactivateAudio() }
    }
  }

  private func suspend(background: Bool) {
    foreground = false
    keepAwake(false)
    guard let session = current else { return }
    restoreBrightness(session)
    if let picture = pictureInPicture, picture.mayEnterBackground {
      if background, !picture.active {
        // A swipe can deliver the background notification before AVKit starts PiP. Locking or
        // disabling automatic PiP in iOS can also send this notification without a start callback.
        let check = DispatchWorkItem { [weak self, weak picture] in
          MainActor.assumeIsolated {
            guard let self, let picture, self.pictureInPicture === picture,
                  UIApplication.shared.applicationState == .background, !picture.active else { return }
            picture.stopWhenBackgroundStartFails()
          }
        }
        backgroundCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(1), execute: check)
      }
      return
    }
    if background, let picture = pictureInPicture, picture.automatic {
      picture.stopWhenBackgroundStartFails()
    } else {
      queue.async { session.suspend() }
    }
  }

  private func applyBrightness(_ session: IOSPlaybackSession) {
    guard let brightness = session.brightness else { return }
    if session.originalBrightness == nil { session.originalBrightness = UIScreen.main.brightness }
    UIScreen.main.brightness = CGFloat(brightness)
  }

  private func restoreBrightness(_ session: IOSPlaybackSession) {
    guard let original = session.originalBrightness else { return }
    UIScreen.main.brightness = original
    session.originalBrightness = nil
  }

  private func keepAwake(_ awake: Bool) {
    let application = UIApplication.shared
    if awake {
      if idleTimerWasDisabled == nil { idleTimerWasDisabled = application.isIdleTimerDisabled }
      application.isIdleTimerDisabled = true
    } else if let previous = idleTimerWasDisabled {
      application.isIdleTimerDisabled = previous
      idleTimerWasDisabled = nil
    }
  }

  private nonisolated static func deactivateAudio() {
    do {
      try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    } catch {
      NSLog("Togata PiP: 无法释放音频会话（%@）。", error.localizedDescription)
    }
  }

  fileprivate nonisolated static func number(_ args: [String: Any], _ key: String) throws -> Double {
    guard let value = args[key] as? NSNumber, value.doubleValue.isFinite else {
      throw IOSPlaybackError("缺少或无效的 \(key)。")
    }
    return value.doubleValue
  }

  fileprivate nonisolated static func level(_ value: Double) -> Double { min(1, max(0, value)) }
  fileprivate nonisolated static func speed(_ value: Double) -> Double { min(3, max(0.5, value)) }

  private static func failure(_ error: Error) -> FlutterError {
    FlutterError(code: "player", message: error.localizedDescription, details: nil)
  }
}
