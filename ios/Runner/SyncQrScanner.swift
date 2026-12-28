import AVFoundation
import Flutter
import UIKit

final class SyncQrScanner: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
  private let device: AVCaptureDevice
  private let session = AVCaptureSession()
  private let captureQueue = DispatchQueue(label: "app.togata.sync.qr", qos: .userInitiated)
  private var preview: AVCaptureVideoPreviewLayer?
  private var result: FlutterResult?
  private var observers: [NSObjectProtocol] = []

  static func show(from controller: UIViewController?, result: @escaping FlutterResult) {
    guard let controller, controller.viewIfLoaded?.window != nil,
          controller.presentedViewController == nil else {
      result(FlutterError(code: "scan_failed", message: "无法打开二维码扫描。", details: nil))
      return
    }
    guard let device = AVCaptureDevice.default(for: .video) else {
      result(FlutterError(code: "camera_unavailable", message: "此设备没有可用的摄像头。", details: nil))
      return
    }
    let scanner = SyncQrScanner(device: device, result: result)
    scanner.modalPresentationStyle = .fullScreen
    controller.present(scanner, animated: true)
  }

  private init(device: AVCaptureDevice, result: @escaping FlutterResult) {
    self.device = device
    self.result = result
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("The QR scanner is presented programmatically.")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black

    let modes = UISegmentedControl(items: ["扫码", "手动输入"])
    modes.selectedSegmentIndex = 0
    modes.overrideUserInterfaceStyle = .dark
    modes.accessibilityLabel = "同步配置方式"
    modes.addTarget(self, action: #selector(selectMode(_:)), for: .valueChanged)
    let cancel = UIButton(type: .system)
    cancel.setTitle("取消", for: .normal)
    cancel.setTitleColor(.white, for: .normal)
    cancel.addTarget(self, action: #selector(cancelScan), for: .touchUpInside)
    cancel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
    cancel.setContentCompressionResistancePriority(.required, for: .horizontal)

    let actions = UIStackView(arrangedSubviews: [modes, cancel])
    actions.alignment = .center
    actions.spacing = 12
    let hint = UILabel()
    hint.text = "只扫自己电脑的二维码，扫码后将自动合并两端记录"
    hint.textColor = .white
    hint.font = .preferredFont(forTextStyle: .subheadline)
    hint.adjustsFontForContentSizeCategory = true
    hint.numberOfLines = 0
    hint.textAlignment = .center
    let header = UIStackView(arrangedSubviews: [actions, hint])
    header.axis = .vertical
    header.spacing = 4
    header.backgroundColor = UIColor.black.withAlphaComponent(0.8)
    header.isLayoutMarginsRelativeArrangement = true
    header.layoutMargins = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
    header.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(header)
    let safe = view.safeAreaLayoutGuide
    NSLayoutConstraint.activate([
      header.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
      header.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 16),
      header.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -16),
      modes.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
      cancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
      cancel.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard observers.isEmpty, result != nil else { return }
    let center = NotificationCenter.default
    observers = [
      center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
        DispatchQueue.main.async { [weak self] in
          self?.finish(FlutterError(code: "scan_failed", message: "摄像头扫描失败，请重试。", details: nil))
        }
      },
      center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] notification in
        let reason = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber
        // AVFoundation suspends capture in the background and resumes when the app returns.
        if reason?.intValue != AVCaptureSession.InterruptionReason.videoDeviceNotAvailableInBackground.rawValue {
          DispatchQueue.main.async { [weak self] in
            self?.finish(FlutterError(code: "camera_unavailable", message: "摄像头暂不可用。", details: nil))
          }
        }
      },
    ]
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      startCapture(allowed: true)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
        DispatchQueue.main.async { [weak self] in self?.startCapture(allowed: granted) }
      }
    default:
      startCapture(allowed: false)
    }
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    updatePreview()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if isBeingDismissed || presentingViewController == nil {
      finish(FlutterError(code: "scan_failed", message: "二维码扫描已中断。", details: nil))
    }
  }

  private func startCapture(allowed: Bool) {
    guard result != nil else { return }
    guard allowed else {
      finish(FlutterError(code: "camera_denied", message: "请在系统设置中允许 Togata 使用摄像头。", details: nil))
      return
    }
    captureQueue.async { [self, session, device, captureQueue] in
      let error = Self.configure(session, device: device, delegate: self, queue: captureQueue)
      DispatchQueue.main.async {
        guard self.result != nil else { return }
        if let error {
          self.finish(error)
          return
        }
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        self.view.layer.insertSublayer(preview, at: 0)
        self.preview = preview
        self.updatePreview()
        captureQueue.async { session.startRunning() }
      }
    }
  }

  private nonisolated static func configure(
    _ session: AVCaptureSession, device: AVCaptureDevice,
    delegate: AVCaptureMetadataOutputObjectsDelegate, queue: DispatchQueue
  ) -> FlutterError? {
    let unavailable = FlutterError(code: "camera_unavailable", message: "无法启动摄像头。", details: nil)
    do {
      let input = try AVCaptureDeviceInput(device: device)
      guard session.canAddInput(input) else { return unavailable }
      session.addInput(input)
    } catch {
      return unavailable
    }
    let metadata = AVCaptureMetadataOutput()
    guard session.canAddOutput(metadata) else { return unavailable }
    session.addOutput(metadata)
    guard metadata.availableMetadataObjectTypes.contains(.qr) else {
      return FlutterError(code: "scan_failed", message: "此摄像头无法识别二维码。", details: nil)
    }
    metadata.setMetadataObjectsDelegate(delegate, queue: queue)
    metadata.metadataObjectTypes = [.qr]
    return nil
  }

  private func updatePreview() {
    guard let preview else { return }
    preview.frame = view.bounds
    guard let orientation = view.window?.windowScene?.interfaceOrientation,
          let connection = preview.connection, connection.isVideoOrientationSupported else { return }
    switch orientation {
    case .portrait: connection.videoOrientation = .portrait
    case .portraitUpsideDown: connection.videoOrientation = .portraitUpsideDown
    case .landscapeLeft: connection.videoOrientation = .landscapeLeft
    case .landscapeRight: connection.videoOrientation = .landscapeRight
    default: break
    }
  }

  nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                                  from connection: AVCaptureConnection) {
    for case let code as AVMetadataMachineReadableCodeObject in metadataObjects {
      guard let text = code.stringValue, !text.isEmpty else { continue }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.view.window?.windowScene?.activationState == .foregroundActive else { return }
        self.finish(text)
      }
      break
    }
  }

  @objc private func cancelScan() {
    finish(nil)
  }

  @objc private func selectMode(_ modes: UISegmentedControl) {
    guard modes.selectedSegmentIndex == 1 else { return }
    modes.isEnabled = false
    finish(["mode": "manual"])
  }

  private func finish(_ response: Any?) {
    guard let result else { return }
    self.result = nil
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    observers.removeAll()
    captureQueue.async { [self, session] in
      session.stopRunning()
      DispatchQueue.main.async {
        self.preview?.session = nil
        if self.presentingViewController != nil, !self.isBeingDismissed {
          self.dismiss(animated: true) { result(response) }
        } else {
          result(response)
        }
      }
    }
  }
}
