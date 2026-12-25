import CoreVideo
import Flutter
import Libmpv
import UIKit

struct IOSPlaybackError: LocalizedError {
  let message: String
  var errorDescription: String? { message }

  init(_ message: String) { self.message = message }
}

struct IOSMediaInput {
  let address: String
  let hls: Bool
  let remote: Bool

  init(_ value: String, hls: Bool) throws {
    if value.hasPrefix("/"), !hls,
       let resources = Bundle.main.resourceURL {
      let root = resources.appendingPathComponent("content/videos", isDirectory: true)
        .resolvingSymlinksInPath().standardizedFileURL
      let file = URL(fileURLWithPath: value).resolvingSymlinksInPath().standardizedFileURL
      guard file.path.hasPrefix(root.path + "/"),
            try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
        throw IOSPlaybackError("只支持应用随附的视频文件。")
      }
      self.address = file.path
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

  func text(_ name: String) -> String? {
    guard let value = mpv_get_property_string(handle, name) else { return nil }
    defer { mpv_free(value) }
    return String(cString: value)
  }

  func outsideCache(_ seconds: Double) -> Bool {
    var cache = mpv_node()
    guard mpv_get_property(handle, "demuxer-cache-state", MPV_FORMAT_NODE, &cache) >= 0 else { return false }
    defer { mpv_free_node_contents(&cache) }

    func field(_ map: mpv_node, _ name: String) -> mpv_node? {
      guard map.format == MPV_FORMAT_NODE_MAP, let entries = map.u.list?.pointee,
            let keys = entries.keys, let values = entries.values else { return nil }
      for index in 0..<Int(entries.num) {
        if let key = keys[index], String(cString: key) == name { return values[index] }
      }
      return nil
    }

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

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    lock.lock()
    defer { lock.unlock() }
    return frame.map { Unmanaged.passRetained($0) }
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
    let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: 4]
    let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
      kCFAllocatorDefault, pool, limit as CFDictionary, &buffer
    )
    if status == kCVReturnWouldExceedAllocationThreshold {
      // Flutter can hold all pool buffers briefly; release this mpv frame without reusing one.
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
  private var loading = true
  private var error = ""
  private var aspect = 16.0 / 9.0
  private var seekTicket: Int64?
  private var interruptTicket: Int64?
  private let queue: DispatchQueue

  init(queue: DispatchQueue, bt: Bool) {
    self.queue = queue
    self.bt = bt
  }

  func start(input: IOSMediaInput, position: Double, speed: Double, volume: Double) throws {
    let core = try IOSMpvCore(input: input, networkTimeout: bt ? 75 : 12, options: [
      ("vo", "libmpv"), ("hwdec", "videotoolbox-copy"), ("keep-open", "yes"),
      ("sub-visibility", "no"), ("sid", "no"), ("osd-level", "0"),
      ("demuxer-max-bytes", "64MiB"), ("demuxer-max-back-bytes", "16MiB"),
      ("speed", String(speed)), ("volume", String(volume * 100)), ("start", String(position)),
    ])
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
    events?.cancel()
    events = nil
    renderer?.close()
    renderer = nil
    core?.close()
    core = nil
  }

  func suspend(endTransfer: Bool) {
    guard let core else { return }
    do {
      if endTransfer {
        seekTicket = nil
        interruptTicket = nil
        error = "应用进入后台，BT 会话已停止，请重新打开。"
        try core.command(["stop"])
      } else {
        try core.set("pause", "yes")
      }
    } catch let failure {
      if error.isEmpty { error = failure.localizedDescription }
    }
  }

  private func readEvents() {
    guard let core else { return }
    core.forEachEvent { event in
      switch event.event_id {
      case MPV_EVENT_FILE_LOADED:
        loading = false
      case MPV_EVENT_SEEK:
        if let seekTicket {
          interruptTicket = seekTicket
          self.seekTicket = nil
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
        seekTicket = nil
        interruptTicket = nil
        if let end = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee,
           end.reason == MPV_END_FILE_REASON_ERROR, error.isEmpty {
          error = "播放失败（\(String(cString: mpv_error_string(end.error)))），请检查连接或更换线路。"
        }
      default:
        break
      }
    }
  }

  private func tracks(_ core: IOSMpvCore, _ type: String) -> [[String: Any]] {
    let bitmap: Set<String> = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"]
    let count = core.integer("track-list/count") ?? 0
    var rows: [[String: Any]] = []
    for index in 0..<count {
      let path = "track-list/\(index)"
      guard core.text("\(path)/type") == type,
            !core.flag("\(path)/external"),
            let id = core.integer("\(path)/id"),
            type != "sub" || !bitmap.contains(core.text("\(path)/codec") ?? "") else { continue }
      let parts = [core.text("\(path)/title"), core.text("\(path)/lang")].compactMap { $0 }
        .filter { !$0.isEmpty && $0 != "und" }
      let label = parts.isEmpty ? (type == "sub" ? "字幕" : "音轨") : parts.joined(separator: " · ")
      rows.append(["id": String(id), "label": "\(label) #\(rows.count + 1)", "selected": core.flag("\(path)/selected")])
    }
    return rows
  }

  func control(_ method: String, _ args: [String: Any]) throws -> Any? {
    guard let core else { throw IOSPlaybackError(error.isEmpty ? "播放器会话已关闭。" : error) }
    switch method {
    case "state":
      readEvents()
      let position = core.number("time-pos") ?? 0
      let ended = core.flag("eof-reached")
      let duration = core.number("duration") ?? 0
      let buffering = error.isEmpty && !ended && (loading || core.flag("paused-for-cache") || core.flag("seeking"))
      var state: [String: Any] = [
        "positionMs": Self.milliseconds(ended ? max(duration, position) : position),
        "durationMs": Self.milliseconds(duration),
        "bufferedMs": Self.milliseconds(max(position, core.number("demuxer-cache-time") ?? 0)),
        "playing": error.isEmpty && !buffering && !ended && !core.flag("pause") && !core.flag("idle-active"),
        "buffering": buffering, "ended": ended, "error": error, "aspect": aspect, "btStats": "",
        "subtitle": String((core.text("sub-text") ?? "").prefix(4096)),
        "audioTracks": tracks(core, "audio"), "textTracks": tracks(core, "sub"),
      ]
      if let interruptTicket {
        state["interruptTicket"] = interruptTicket
        self.interruptTicket = nil
      }
      return state
    case "play":
      guard error.isEmpty else { throw IOSPlaybackError(error) }
      if core.flag("eof-reached") { try core.command(["seek", "0", "absolute+exact"]) }
      try core.set("pause", "no")
    case "pause":
      try core.set("pause", "yes")
    case "seek":
      readEvents()
      let seconds = max(0, try MobilePlayer.number(args, "positionMs") / 1000)
      let target = min(seconds, core.number("duration") ?? seconds)
      let ticket = (args["ticket"] as? NSNumber)?.int64Value
      let interrupt = bt && ticket != nil && core.outsideCache(target)
      seekTicket = nil
      interruptTicket = nil
      try core.command(["seek", String(target), "absolute+exact"])
      if interrupt { seekTicket = ticket }
    case "speed":
      try core.set("speed", String(MobilePlayer.speed(try MobilePlayer.number(args, "speed"))))
    case "volume":
      let delta = try MobilePlayer.number(args, "delta")
      let volume = MobilePlayer.level((core.number("volume") ?? 100) / 100 + delta)
      try core.set("volume", String(volume * 100))
      return volume
    case "audio", "subtitle":
      guard let id = args["id"] as? String else { throw IOSPlaybackError("缺少轨道编号。") }
      if method == "subtitle", id.isEmpty {
        try core.set("sid", "no")
      } else {
        let rows = tracks(core, method == "subtitle" ? "sub" : "audio")
        guard rows.contains(where: { $0["id"] as? String == id }) else {
          throw IOSPlaybackError("轨道已改变，请重新选择。")
        }
        try core.set(method == "subtitle" ? "sid" : "aid", id)
      }
    default:
      return FlutterMethodNotImplemented
    }
    return nil
  }

  private static func milliseconds(_ seconds: Double) -> Int64 {
    Int64(max(0, min(seconds, 1_000_000_000)) * 1000)
  }
}

final class MobilePlayer {
  private let registry: FlutterTextureRegistry
  private let queue = DispatchQueue(label: "app.togata.mpv.control", qos: .userInitiated)
  private var current: IOSPlaybackSession?
  private var observers: [NSObjectProtocol] = []
  private var foreground = true
  private var idleTimerWasDisabled: Bool?

  init(registry: FlutterTextureRegistry) {
    self.registry = registry
    foreground = UIApplication.shared.applicationState != .background
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
        self?.suspend(background: false)
      },
      center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
        self?.suspend(background: true)
      },
      center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        self?.foreground = true
        if let self, let session = self.current { self.applyBrightness(session) }
      },
    ]
  }

  deinit {
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    guard let current else { return }
    current.frames.cancel()
    let registry = registry
    let idleTimerWasDisabled = idleTimerWasDisabled
    DispatchQueue.main.async {
      registry.unregisterTexture(current.id)
      if let original = current.originalBrightness { UIScreen.main.brightness = original }
      if let idleTimerWasDisabled { UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled }
    }
    queue.async { current.close() }
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    do {
      if call.method == "open" {
        try open(args, result: result)
        return
      }
      guard let session = current, (args["textureId"] as? NSNumber)?.int64Value == session.id else {
        result(FlutterError(code: "stale", message: "播放器会话已关闭或切换。", details: nil))
        return
      }
      if !foreground && ["play", "brightness"].contains(call.method) {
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

  private func open(_ args: [String: Any], result: @escaping FlutterResult) throws {
    guard foreground else { throw IOSPlaybackError("应用在后台，不能开始播放。") }
    guard let address = args["url"] as? String else { throw IOSPlaybackError("缺少视频地址。") }
    let input = try IOSMediaInput(address, hls: args["hls"] as? Bool == true)
    let position = max(0, args["positionMs"] == nil ? 0 : try Self.number(args, "positionMs") / 1000)
    let speed = Self.speed(args["speed"] == nil ? 1 : try Self.number(args, "speed"))
    let volume = Self.level(args["volume"] == nil ? 1 : try Self.number(args, "volume"))
    let brightness = args["brightness"] == nil ? nil : Self.level(try Self.number(args, "brightness"))
    closeCurrent()
    let session = IOSPlaybackSession(queue: queue, bt: args["bt"] as? Bool == true)
    session.frames.setEventHandler { [weak self, weak session] in
      guard let self, let session, self.current === session else { return }
      self.registry.textureFrameAvailable(session.id)
    }
    session.frames.activate()
    // FlutterEngine on iOS assigns the first texture ID 0 (nextTextureId++).
    session.id = registry.register(session.texture)
    session.brightness = brightness
    current = session
    applyBrightness(session)
    queue.async {
      do {
        try session.start(input: input, position: position, speed: speed, volume: volume)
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
    keepAwake(false)
    restoreBrightness(session)
    session.frames.cancel()
    registry.unregisterTexture(session.id)
    queue.async { session.close() }
  }

  private func suspend(background: Bool) {
    foreground = false
    keepAwake(false)
    guard let session = current else { return }
    restoreBrightness(session)
    queue.async { session.suspend(endTransfer: background && session.bt) }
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

  fileprivate static func number(_ args: [String: Any], _ key: String) throws -> Double {
    guard let value = args[key] as? NSNumber, value.doubleValue.isFinite else {
      throw IOSPlaybackError("缺少或无效的 \(key)。")
    }
    return value.doubleValue
  }

  fileprivate static func level(_ value: Double) -> Double { min(1, max(0, value)) }
  fileprivate static func speed(_ value: Double) -> Double { min(3, max(0.5, value)) }

  private static func failure(_ error: Error) -> FlutterError {
    FlutterError(code: "player", message: error.localizedDescription, details: nil)
  }
}
