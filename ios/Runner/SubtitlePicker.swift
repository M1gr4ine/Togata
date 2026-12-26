import Flutter
import UIKit
import UniformTypeIdentifiers

@MainActor
final class SubtitlePicker: NSObject, UIDocumentPickerDelegate {
    private var pendingResult: FlutterResult?

    func pick(from controller: UIViewController, result: @escaping FlutterResult) {
        guard pendingResult == nil else {
            result(FlutterError(code: "busy", message: "文件选择器正在打开。", details: nil))
            return
        }
        guard controller.viewIfLoaded?.window != nil, controller.presentedViewController == nil else {
            result(FlutterError(code: "picker", message: "无法打开系统文件选择器。", details: nil))
            return
        }

        // Some providers report subtitles under a generic file type.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
        picker.delegate = self
        picker.isModalInPresentation = true
        pendingResult = result
        controller.present(picker, animated: true)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(nil)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else {
            finish(nil)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let response = Self.read(url)
            DispatchQueue.main.async { self.finish(response) }
        }
    }

    private func finish(_ response: Any?) {
        let result = pendingResult
        pendingResult = nil
        result?(response)
    }

    private nonisolated static func read(_ url: URL) -> Any {
        let invalid = FlutterError(code: "subtitle", message: "请选取不超过 2 MB 的 UTF-8 SRT、WebVTT、ASS 或 SSA 字幕。", details: nil)
        guard ["srt", "vtt", "ass", "ssa"].contains(url.pathExtension.lowercased()) else { return invalid }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let limit = 2 * 1024 * 1024
        var response: Any = invalid
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { file in
            do {
                let attributes = try file.resourceValues(forKeys: [.isRegularFileKey])
                guard attributes.isRegularFile == true else { return }
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                guard let bytes = try handle.read(upToCount: limit + 1),
                      !bytes.isEmpty, bytes.count <= limit, !bytes.contains(0),
                      String(data: bytes, encoding: .utf8) != nil else { return }
                response = ["name": url.lastPathComponent, "data": FlutterStandardTypedData(bytes: bytes)] as [String: Any]
            } catch {
                response = FlutterError(code: "subtitle", message: "无法读取所选字幕。", details: nil)
            }
        }
        if coordinationError != nil {
            return FlutterError(code: "subtitle", message: "无法从文件提供方读取所选字幕。", details: nil)
        }
        return response
    }
}
