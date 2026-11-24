import ActivityKit
import AVFoundation
import Flutter
import ImageIO
import MediaPlayer
import UIKit

@MainActor
final class IosSystemPlayback {
  private struct Snapshot {
    let title: String
    let episode: String
    let position: Double
    let duration: Double
    var playing: Bool
    var rate: Double
    var canNext: Bool
    let updatedAt = Date()
  }

  private let channel: FlutterMethodChannel
  private let commands = MPRemoteCommandCenter.shared()
  private var owner: Int?
  private var generation: Int?
  private var session = UUID().uuidString
  private var snapshot: Snapshot?
  private var artwork: UIImage?
  private var thumbnail: Data?
  private var artworkTask: Task<Void, Never>?
  private var liveActivity: Any?
  private var liveTask: Task<Void, Never>?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "me.koyome.kchan/ios_system_playback",
                                   binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result)
    }
    register(commands.playCommand, action: "play")
    register(commands.pauseCommand, action: "pause")
    register(commands.togglePlayPauseCommand, action: "toggle")
    register(commands.nextTrackCommand, action: "next")
    register(commands.changePlaybackPositionCommand, action: "seek")
    configureCommands()
    PlaybackIntentBridge.dispatch = { [weak self] session, action in
      guard let self, self.session == session else { return }
      self.send(action)
    }
    if #available(iOS 16.1, *) {
      let leftover = Activity<PlaybackActivityAttributes>.activities
      Task {
        for activity in leftover { await Self.end(activity) }
      }
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: FlutterResult) {
    defer { result(nil) }
    guard let args = call.arguments as? [String: Any], let caller = args["owner"] as? Int else { return }
    if call.method == "prepare", let generation = args["generation"] as? Int {
      if owner != caller {
        clear()
        session = UUID().uuidString
        owner = caller
      }
      self.generation = generation
      activateAudio()
      return
    }
    guard caller == owner else { return }
    switch call.method {
    case "sync":
      guard let number = args["generation"] as? Int, number == generation else { return }
      let duration = seconds(args["durationMs"])
      let position = seconds(args["positionMs"])
      let playing = args["playing"] as? Bool == true
      let speed = (args["speed"] as? NSNumber)?.doubleValue ?? 1
      let rate = playing && args["buffering"] as? Bool != true && speed.isFinite ? max(0, speed) : 0
      snapshot = Snapshot(
        title: args["title"] as? String ?? "K酱",
        episode: args["episode"] as? String ?? "",
        position: duration > 0 ? min(position, duration) : position,
        duration: duration, playing: playing, rate: rate, canNext: args["canNext"] as? Bool == true
      )
      publish()
      if artwork == nil && artworkTask == nil, let covers = args["covers"] as? [String] {
        fetchArtwork(covers)
      }
    case "suspend":
      generation = nil
      snapshot?.playing = false
      snapshot?.rate = 0
      snapshot?.canNext = false
      publish()
    case "clear":
      clear()
    default:
      break
    }
  }

  private func seconds(_ raw: Any?) -> Double {
    max(0, (raw as? NSNumber)?.doubleValue ?? 0) / 1000
  }

  private func activateAudio() {
    let audio = AVAudioSession.sharedInstance()
    do {
      try audio.setCategory(.playback, mode: .moviePlayback)
      try audio.setActive(true)
    } catch {
      NSLog("[Kchan playback] Audio session unavailable: %@", error.localizedDescription)
    }
  }

  private func register(_ command: MPRemoteCommand, action: String) {
    command.addTarget { [weak self] event in
      let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
      Task { @MainActor in self?.send(action, seconds: position) }
      return .success
    }
  }

  private func configureCommands() {
    let available = generation != nil && snapshot != nil
    commands.playCommand.isEnabled = available
    commands.pauseCommand.isEnabled = available
    commands.togglePlayPauseCommand.isEnabled = available
    commands.nextTrackCommand.isEnabled = available && snapshot?.canNext == true
    commands.changePlaybackPositionCommand.isEnabled = available && (snapshot?.duration ?? 0) > 0
  }

  private func send(_ requested: String, seconds: Double? = nil) {
    guard let owner, let generation, let snapshot else { return }
    let action = requested == "toggle" ? (snapshot.playing ? "pause" : "play") : requested
    guard ["play", "pause", "next", "seek"].contains(action),
          action != "next" || snapshot.canNext else { return }
    if action == "play" || action == "next" { activateAudio() }
    var args: [String: Any] = ["owner": owner, "generation": generation]
    if let seconds, seconds.isFinite, action == "seek" {
      args["positionMs"] = Int((min(max(0, seconds), snapshot.duration) * 1000).rounded())
    }
    var task: UIBackgroundTaskIdentifier = .invalid
    func finishTask() {
      guard task != .invalid else { return }
      UIApplication.shared.endBackgroundTask(task)
      task = .invalid
    }
    // A remote next command can briefly leave the player without an audio stream.
    if action == "next" {
      task = UIApplication.shared.beginBackgroundTask(withName: "Kchan next episode") { finishTask() }
    }
    channel.invokeMethod(action, arguments: args) { _ in
      DispatchQueue.main.async { finishTask() }
    }
  }

  private func publish() {
    configureCommands()
    guard let snapshot else { return }
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: snapshot.title,
      MPMediaItemPropertyArtist: snapshot.episode,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
      MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.position,
      MPNowPlayingInfoPropertyPlaybackRate: snapshot.rate,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: 1,
    ]
    if snapshot.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = snapshot.duration }
    if let artwork {
      info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    if #available(iOS 16.1, *) { publishActivity(snapshot) }
  }

  @available(iOS 16.1, *)
  private func publishActivity(_ snapshot: Snapshot) {
    let state = PlaybackActivityAttributes.ContentState(
      title: String(String.UnicodeScalarView(snapshot.title.unicodeScalars.prefix(64))),
      episode: String(String.UnicodeScalarView(snapshot.episode.unicodeScalars.prefix(64))),
      isPlaying: snapshot.playing, canNext: snapshot.canNext,
      position: snapshot.position, duration: snapshot.duration, rate: snapshot.rate,
      updatedAt: snapshot.updatedAt, artwork: thumbnail
    )
    if let live = liveActivity as? Activity<PlaybackActivityAttributes> {
      guard live.activityState != .ended && live.activityState != .dismissed else { return }
      let previous = liveTask
      liveTask = Task {
        await previous?.value
        if #available(iOS 16.2, *) {
          await live.update(ActivityContent(state: state, staleDate: nil))
        } else {
          await live.update(using: state)
        }
      }
      return
    }
    guard generation != nil, snapshot.playing, UIApplication.shared.applicationState == .active,
          ActivityAuthorizationInfo().areActivitiesEnabled else { return }
    do {
      let attrs = PlaybackActivityAttributes(session: session)
      if #available(iOS 16.2, *) {
        liveActivity = try Activity.request(
          attributes: attrs, content: ActivityContent(state: state, staleDate: nil), pushType: nil)
      } else {
        liveActivity = try Activity.request(attributes: attrs, contentState: state, pushType: nil)
      }
    } catch {
      NSLog("[Kchan playback] Live Activity unavailable: %@", error.localizedDescription)
    }
  }

  @available(iOS 16.1, *)
  private static func end(_ activity: Activity<PlaybackActivityAttributes>) async {
    if #available(iOS 16.2, *) {
      await activity.end(nil, dismissalPolicy: .immediate)
    } else {
      await activity.end(using: nil, dismissalPolicy: .immediate)
    }
  }

  private func clear() {
    let wasActive = owner != nil
    owner = nil
    generation = nil
    snapshot = nil
    artworkTask?.cancel()
    artworkTask = nil
    artwork = nil
    thumbnail = nil
    configureCommands()
    if wasActive { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
    if #available(iOS 16.1, *), let live = liveActivity as? Activity<PlaybackActivityAttributes> {
      let previous = liveTask
      liveTask = Task {
        await previous?.value
        await Self.end(live)
      }
    }
    liveActivity = nil
    if wasActive {
      Task {
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard owner == nil else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      }
    }
  }

  private func fetchArtwork(_ covers: [String]) {
    let expected = session
    artworkTask = Task {
      for value in covers {
        guard !Task.isCancelled, let url = URL(string: value), url.scheme == "https" else { continue }
        do {
          var request = URLRequest(url: url, timeoutInterval: 4)
          request.setValue("kchan/2.3.2 (https://github.com/Koyome/kchan)", forHTTPHeaderField: "User-Agent")
          let (data, response) = try await URLSession.shared.data(for: request)
          guard !Task.isCancelled, session == expected, owner != nil,
                (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 2_000_000
          else { continue }
          let decoded = await Task.detached(priority: .utility) {
            Self.decodeArtwork(data)
          }.value
          guard !Task.isCancelled, session == expected, owner != nil,
                let decoded else { continue }
          artwork = decoded.image
          thumbnail = decoded.thumbnail
          publish()
          return
        } catch { continue }
      }
    }
  }

  nonisolated private static func decodeArtwork(_ data: Data) -> (image: UIImage, thumbnail: Data?)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = image(source, maxPixels: 280) else { return nil }
    // Leave room for the titles and playback state within ActivityKit's 4 KB budget.
    for size in [80, 64, 48, 36] {
      if let jpeg = Self.image(source, maxPixels: size)?.jpegData(compressionQuality: 0.48),
         jpeg.count <= 1800 {
        return (image, jpeg)
      }
    }
    return (image, nil)
  }

  nonisolated private static func image(_ source: CGImageSource, maxPixels: Int) -> UIImage? {
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixels,
    ] as CFDictionary) else { return nil }
    return UIImage(cgImage: cgImage)
  }
}
