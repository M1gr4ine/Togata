import Darwin
import Foundation
import Testing

struct RunnerTests {
  @Test func desktopSymbolsAreVisibleToDart() throws {
    let process = try #require(dlopen(nil, RTLD_NOW))
    defer { dlclose(process) }
    for symbol in [
      "listenWindow", "windowCommand", "openWebsite", "protectSettings", "cacheBudget",
      "videoWindow", "attachVideo", "detachVideo", "mpv_create", "apple_bt_command", "apple_bt_free"
    ] {
      #expect(dlsym(process, symbol) != nil, "Missing FFI symbol: \(symbol)")
    }
  }
}
