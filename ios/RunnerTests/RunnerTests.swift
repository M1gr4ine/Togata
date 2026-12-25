import Flutter
import Foundation
import Testing
import UIKit
@testable import Runner

struct RunnerTests {
  @MainActor @Test(.timeLimit(.minutes(1))) func playsBundledMovieThroughFlutterTexture() async throws {
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
    let view = try #require(windows.compactMap { $0.rootViewController as? FlutterViewController }.first)
    let player = MobilePlayer(registry: view.engine.textureRegistry)
    let paths = try AppDelegate.paths()
    let content = try #require(paths["content"])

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

    let result = try await call("open", ["url": content + "/videos/dailydweebs.mp4", "volume": 0.0])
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
    Issue.record("播放器已打开，但随包视频没有开始播放。")
  }

  @MainActor @Test func launchCatalogAndMediaBoundary() throws {
    let paths = try AppDelegate.paths()
    let content = try #require(paths["content"])
    let film = try IOSMediaInput(content + "/videos/dailydweebs.mp4", hls: false)
    #expect(!film.remote)
    #expect(throws: IOSPlaybackError.self) {
      try IOSMediaInput(content + "/videos/../films.json", hls: false)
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

  @MainActor @Test(.timeLimit(.minutes(1))) func probesBundledMovieMetadata() async throws {
    let paths = try AppDelegate.paths()
    let content = try #require(paths["content"])
    let call = FlutterMethodCall(
      methodName: "probe", arguments: ["url": content + "/videos/dailydweebs.mp4", "hls": false]
    )
    let probe = MediaProbe()
    typealias Metadata = (width: Int64, height: Int64, duration: Int64, codec: String)
    let details: Metadata = try await withCheckedThrowingContinuation { continuation in
      probe.handle(call) { result in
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
      #expect(details.width == 1920)
      #expect(details.height == 1080)
      #expect(details.duration == 60)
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
