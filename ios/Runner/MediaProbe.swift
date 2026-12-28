import Flutter
import Libmpv
import UIKit

private final class IOSProbeJob {
  let input: IOSMediaInput
  let btStream: String?
  let result: FlutterResult
  var core: IOSMpvCore?
  var deadline: DispatchTime?
  var started: Double?

  init(_ input: IOSMediaInput, btStream: String?, result: @escaping FlutterResult) {
    self.input = input
    self.btStream = btStream
    self.result = result
  }
}

// Like the Android bridge, this queue allows two active, silent probes per engine.
final class MediaProbe {
  private let queue = DispatchQueue(label: "app.togata.mpv.probe", qos: .utility)
  private var jobs: [IOSProbeJob] = []
  private var ticker: DispatchSourceTimer?
  private var background: NSObjectProtocol?

  init() {
    background = NotificationCenter.default.addObserver(
      forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.queue.async { [weak self] in self?.cancelAll() }
    }
  }

  deinit {
    if let background { NotificationCenter.default.removeObserver(background) }
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "probe":
      let args = call.arguments as? [String: Any]
      guard let address = args?["url"] as? String else {
        result(Self.failure("缺少视频地址。"))
        return
      }
      do {
        let hls = args?["hls"] as? Bool == true
        let stream = args?["btStream"] as? String
        if args?["btStream"] != nil {
          guard let stream, !hls,
                address.range(of: #"^http://127\.0\.0\.1:[1-9][0-9]{3,4}/[a-f0-9]{48}/video\.(mp4|m4v|mov|mkv|webm|avi|ts|m2ts|flv)\z"#,
                              options: .regularExpression) != nil,
                address.split(separator: "/")[2] == stream else {
            result(Self.failure("无效的 BT 核验地址。"))
            return
          }
        }
        let input = try IOSMediaInput(address, hls: hls, bt: stream != nil)
        probe(input, btStream: stream, result: result)
      } catch {
        result(Self.failure(error.localizedDescription))
      }
    case "cancelProbe":
      let stream = (call.arguments as? [String: Any])?["btStream"] as? String
      queue.async {
        for job in self.jobs where job.btStream == stream {
          self.complete(job, with: Self.failure("已取消视频核验。"))
        }
        self.startAvailable()
        DispatchQueue.main.async { result(nil) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func probe(_ input: IOSMediaInput, btStream: String?, result: @escaping FlutterResult) {
    queue.async {
      guard self.jobs.count < 8 else {
        DispatchQueue.main.async { result(Self.failure("视频核验队列已满。")) }
        return
      }
      self.jobs.append(IOSProbeJob(input, btStream: btStream, result: result))
      self.startAvailable()
    }
  }

  private func startAvailable() {
    for job in jobs.prefix(2) where job.core == nil {
      do {
        let bt = job.btStream != nil
        job.deadline = .now() + .seconds(bt ? 60 : 12)
        var options = [
          ("vo", "null"), ("ao", "null"), ("aid", bt ? "auto" : "no"), ("sid", "no"),
          ("pause", bt ? "no" : "yes"), ("mute", "yes"), ("hwdec", "no"), ("keep-open", "yes"),
        ]
        if bt { options += [("demuxer-max-bytes", "4MiB"), ("cache-pause", "no")] }
        let core = try IOSMpvCore(input: job.input, networkTimeout: bt ? 60 : 12, options: options)
        job.core = core
        try core.command(["loadfile", job.input.address, "replace"])
      } catch {
        complete(job, with: Self.failure(error.localizedDescription))
      }
    }
    if !jobs.isEmpty, ticker == nil {
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
      timer.setEventHandler { [weak self] in self?.poll() }
      ticker = timer
      timer.activate()
    }
  }

  private func poll() {
    for job in jobs.prefix(2) {
      guard let core = job.core, let deadline = job.deadline else { continue }
      var ended = false
      core.forEachEvent { event in
        ended = ended || event.event_id == MPV_EVENT_END_FILE
        if event.event_id == MPV_EVENT_PLAYBACK_RESTART { job.started = core.number("time-pos") ?? 0 }
      }
      let position = core.number("time-pos") ?? 0
      let decoded = job.btStream == nil || (!ended && position >= 0.35 &&
        job.started.map { position - $0 >= 0.25 } == true && (core.number("audio-params/samplerate") ?? 0) > 0)
      // mpv publishes track and decoder properties independently during startup.
      // Poll again if dimensions are ready before the selected codec.
      if decoded, let width = core.integer("video-params/w"), width > 0,
         let height = core.integer("video-params/h"), height > 0,
         let duration = core.number("duration"), duration >= 1, duration < Double(Int32.max),
         let codec = core.text("video-format") ?? core.text("current-tracks/video/codec"),
         !codec.isEmpty {
        complete(job, with: [
          "width": width, "height": height, "duration": Int64(duration), "codec": codec,
          "decoded": job.btStream != nil,
        ] as [String: Any])
      } else if ended {
        complete(job, with: FlutterError(code: "probe", message: "无法核验视频尺寸和时长。", details: "unmeasured"))
      } else if DispatchTime.now() >= deadline {
        complete(job, with: Self.failure("视频核验超时，请检查连接或更换线路。"))
      }
    }
    startAvailable()
  }

  private func complete(_ job: IOSProbeJob, with value: Any) {
    jobs.removeAll { $0 === job }
    job.core?.close()
    job.core = nil
    if jobs.isEmpty {
      ticker?.cancel()
      ticker = nil
    }
    DispatchQueue.main.async { job.result(value) }
  }

  private func cancelAll() {
    for job in jobs { complete(job, with: Self.failure("已取消视频核验。")) }
  }

  private static func failure(_ message: String) -> FlutterError {
    FlutterError(code: "probe", message: message, details: nil)
  }
}
