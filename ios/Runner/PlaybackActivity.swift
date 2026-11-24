import ActivityKit
import AppIntents
import Foundation

@available(iOS 16.1, *)
struct PlaybackActivityAttributes: ActivityAttributes {
  let session: String

  struct ContentState: Codable, Hashable {
    let title: String
    let episode: String
    let isPlaying: Bool
    let canNext: Bool
    let canPrevious: Bool
    let position: Double
    let duration: Double
    let rate: Double
    let updatedAt: Date
    let artwork: String?
  }
}

@MainActor
enum PlaybackIntentBridge {
  static var dispatch: ((String, String) -> Void)?
}

@available(iOS 17.0, *)
struct PlaybackControlIntent: LiveActivityIntent, AudioPlaybackIntent {
  static let title: LocalizedStringResource = "控制 K酱播放"

  @Parameter(title: "播放会话") var session: String
  @Parameter(title: "操作") var action: String

  init() {}

  init(session: String, action: String) {
    self.session = session
    self.action = action
  }

  @MainActor
  func perform() async throws -> some IntentResult {
    PlaybackIntentBridge.dispatch?(session, action)
    return .result()
  }
}
