import Darwin
import Flutter
import Foundation
import Testing
import UIKit
@testable import Runner

private final class FixtureBundle: NSObject {}

struct RunnerTests {
  @Test func holdSpeedTracksOnlyUnplayedAudio() throws {
    #expect(IOSHoldSync(rateChange: 1, ptsJump: 0.09, now: 1) == nil)
    let press = try #require(IOSHoldSync(rateChange: 0.75, ptsJump: 0.1875, now: 2))
    #expect(press.delay(at: 2) == 0.1875)
    #expect(press.delay(at: 2.125) == 0.09375)
    #expect(press.delay(at: 2.25) == nil)
    let release = try #require(IOSHoldSync(rateChange: -0.75, ptsJump: -0.1875, now: 3))
    #expect(release.delay(at: 3.125) == -0.09375)
  }

  @MainActor private func importFixture() throws -> String {
    let source = try #require(Bundle(for: FixtureBundle.self).url(forResource: "probe", withExtension: "mp4"))
    let path = try #require(AppDelegate.paths()["profile"])
    let imports = URL(fileURLWithPath: path).appendingPathComponent("imports", isDirectory: true)
    let name = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    let target = imports.appendingPathComponent(name + ".mp4")
    let files = FileManager.default
    try files.createDirectory(at: imports, withIntermediateDirectories: true)
    try files.copyItem(at: source, to: target)
    let resolved = try #require(realpath(target.path, nil))
    defer { free(resolved) }
    return String(cString: resolved)
  }

  private func removeFixture(_ path: String) {
    do {
      try FileManager.default.removeItem(atPath: path)
    } catch {
      Issue.record(error)
    }
  }

  @MainActor @Test(.timeLimit(.minutes(1))) func playsImportedMovieThroughFlutterTexture() async throws {
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
    let view = try #require(windows.compactMap { $0.rootViewController as? FlutterViewController }.first)
    let player = MobilePlayer(registry: view.engine.textureRegistry)
    let path = try importFixture()
    defer { removeFixture(path) }

    func call(_ method: String, _ args: [String: Any]) async throws -> Any? {
      try await withCheckedThrowingContinuation { reply in
        player.handle(FlutterMethodCall(methodName: method, arguments: args)) { value in
          if let error = value as? FlutterError {
            reply.resume(throwing: IOSPlaybackError(error.message ?? error.code))
          } else {
            reply.resume(returning: value)
          }
        }
      }
    }

    let result = try await call("open", ["url": path, "volume": 0.0])
    let id = try #require(result as? Int64)
    let args = ["textureId": id]
    defer { player.handle(FlutterMethodCall(methodName: "close", arguments: args)) { _ in } }
    for _ in 0..<150 {
      let reply = try await call("state", args)
      let state = try #require(reply as? [String: Any])
      if let error = state["error"] as? String, !error.isEmpty { throw IOSPlaybackError(error) }
      if let position = state["positionMs"] as? Int64, position > 250, state["playing"] as? Bool == true {
        return
      }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    Issue.record("播放器已打开，但导入的样片没有开始播放。")
  }

  @MainActor @Test func launchCatalogAndMediaBoundary() throws {
    let paths = try AppDelegate.paths()
    let content = try #require(paths["content"])
    #expect(FileManager.default.fileExists(atPath: content + "/discover.json"))
    let path = try importFixture()
    defer { removeFixture(path) }
    let film = try IOSMediaInput(path, hls: false, allowImported: true)
    #expect(!film.remote)
    #expect(throws: IOSPlaybackError.self) {
      try IOSMediaInput(path, hls: false)
    }
    #expect(throws: IOSPlaybackError.self) {
      try IOSMediaInput(content + "/discover.json", hls: false, allowImported: true)
    }
    #expect(throws: IOSPlaybackError.self) {
      let alternate = (path as NSString).deletingLastPathComponent + "/../imports/" + (path as NSString).lastPathComponent
      try IOSMediaInput(alternate, hls: false, allowImported: true)
    }
    #expect(throws: IOSPlaybackError.self) {
      try IOSMediaInput("https://example.org/unverified.m3u8", hls: true)
    }
    let token = String(repeating: "abc123", count: 8)
    let relayed = try IOSMediaInput("http://127.0.0.1:40123/\(token)/0.m3u8", hls: true)
    #expect(relayed.remote)
    #expect(throws: IOSPlaybackError.self) {
      try IOSMediaInput("http://127.0.0.1:40123/0.m3u8", hls: true)
    }
  }

  @MainActor @Test(.timeLimit(.minutes(1))) func probesFixtureMetadata() async throws {
    let path = try importFixture()
    defer { removeFixture(path) }
    let input = try IOSMediaInput(path, hls: false, allowImported: true)
    let probe = MediaProbe()
    typealias Metadata = (width: Int64, height: Int64, duration: Int64, codec: String)
    let details: Metadata = try await withCheckedThrowingContinuation { continuation in
      probe.probe(input, btStream: nil) { result in
        if let failure = result as? FlutterError {
          continuation.resume(throwing: IOSPlaybackError(failure.message ?? failure.code))
          return
        }
        guard let values = result as? [String: Any],
              let width = values["width"] as? Int64, let height = values["height"] as? Int64,
              let duration = values["duration"] as? Int64, let codec = values["codec"] as? String else {
          continuation.resume(throwing: IOSPlaybackError("核验结果缺少视频元数据。"))
          return
        }
        continuation.resume(returning: (width, height, duration, codec))
      }
    }
    withExtendedLifetime(probe) {
      #expect(details.width == 320)
      #expect(details.height == 180)
      #expect(details.duration == 3)
      #expect(details.codec == "h264")
    }
  }

  @MainActor @Test func externalPlayerReceivesOneCompleteURL() throws {
    let source = URL(string: "https://example.org/demo.mp4?a=1&b=x%2By+z")!
    for player in ["VLC", "Infuse"] {
      let target = try #require(AppDelegate.playerLink(player, source: source))
      let items = URLComponents(url: target, resolvingAgainstBaseURL: false)?.queryItems
      #expect(items == [URLQueryItem(name: "url", value: source.absoluteString)])
    }
    #expect(AppDelegate.playerLink("VLC", source: URL(fileURLWithPath: "/private/movie.mp4")) == nil)
  }
}
