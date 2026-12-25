import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let project = FlutterDartProject()
    project.dartEntrypointArguments = CommandLine.arguments.dropFirst().filter {
      !$0.hasPrefix("-psn_")
    }
    let flutterViewController = FlutterViewController(project: project)
    self.contentViewController = flutterViewController
    contentMinSize = NSSize(width: 800, height: 530)
    let available = screen?.visibleFrame.size ?? frame.size
    setContentSize(NSSize(width: min(1280, available.width), height: min(800, available.height - 36)))
    center()
    collectionBehavior.insert(.fullScreenPrimary)
    isRestorable = false

    RegisterGeneratedPlugins(registry: flutterViewController)
    configureTogata(self, flutterViewController.engine)

    super.awakeFromNib()
  }
}
