import Flutter
import Libmpv
import UIKit

private final class IOSProbeJob {
  let input: IOSMediaInput
  let result: FlutterResult
  var core: IOSMpvCore?
  var deadline: DispatchTime?

  init(_ input: IOSMediaInput, result: @escaping FlutterResult) {
    self.input = input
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
        let input = try IOSMediaInput(address, hls: args?["hls"] as? Bool == true)
        queue.async {
          guard self.jobs.count < 8 else {
            DispatchQueue.main.async { result(Self.failure("视频核验队列已满。")) }
            return
          }
          self.jobs.append(IOSProbeJob(input, result: result))
          self.startAvailable()
        }
      } catch {
        result(Self.failure(error.localizedDescription))
      }
    case "cancelProbe":
      queue.async {
        self.cancelAll()
        DispatchQueue.main.async { result(nil) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startAvailable() {
    for job in jobs.prefix(2) where job.core == nil {
      do {
        job.deadline = .now() + .seconds(12)
        let core = try IOSMpvCore(input: job.input, options: [
          ("vo", "null"), ("ao", "null"), ("aid", "no"), ("sid", "no"), ("pause", "yes"),
          ("hwdec", "no"), ("keep-open", "yes"),
        ])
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
      core.forEachEvent { event in ended = ended || event.event_id == MPV_EVENT_END_FILE }
      if let width = core.integer("video-params/w"), width > 0,
         let height = core.integer("video-params/h"), height > 0,
         let duration = core.number("duration"), duration >= 1, duration < Double(Int32.max) {
        complete(job, with: [
          "width": width, "height": height, "duration": Int64(duration), "codec": core.text("video-format") ?? "",
        ] as [String: Any])
      } else if ended {
        complete(job, with: Self.failure("无法核验视频尺寸和时长。"))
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
