import Darwin
import Foundation
import Testing

struct RunnerTests {
  @Test func desktopSymbolsAreVisibleToDart() throws {
    let process = try #require(dlopen(nil, RTLD_NOW))
    defer { dlclose(process) }
    for symbol in [
      "listenWindow", "windowCommand", "openWebsite", "protectSettings", "cacheBudget",
      "videoWindow", "attachVideo", "detachVideo", "mpv_create", "togata_core_command", "togata_core_free"
    ] {
      #expect(dlsym(process, symbol) != nil, "Missing FFI symbol: \(symbol)")
    }
  }
}
