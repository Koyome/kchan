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
    var canPrevious: Bool
    let updatedAt = Date()
  }

  private let channel: FlutterMethodChannel
  private let commands = MPRemoteCommandCenter.shared()
  private var owner: Int?
  private var generation: Int?
  private var session = UUID().uuidString
  private var snapshot: Snapshot?
  private var artwork: MPMediaItemArtwork?
  private var thumbnail: String?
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
    register(commands.previousTrackCommand, action: "previous")
    register(commands.changePlaybackPositionCommand, action: "seek")
    configureCommands()
    PlaybackIntentBridge.dispatch = { [weak self] session, action in
      guard let self, self.session == session else { return }
      self.send(action)
    }
    if #available(iOS 16.1, *) {
      let leftover = Activity<PlaybackActivityAttributes>.activities
      if !leftover.isEmpty { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
      Task {
        for activity in leftover { await Self.end(activity) }
      }
    }
  }

  func refreshActivity() {
    if #available(iOS 16.1, *), let snapshot {
      publishActivity(snapshot)
    }
  }

  func endOnTermination() {
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    if #available(iOS 16.1, *) {
      let activities = Activity<PlaybackActivityAttributes>.activities
      guard !activities.isEmpty else { return }
      // UIKit may still terminate the process without delivering this callback.
      let sent = DispatchSemaphore(value: 0)
      Task.detached(priority: .userInitiated) {
        for activity in activities { await Self.end(activity) }
        sent.signal()
      }
      _ = sent.wait(timeout: .now() + .milliseconds(400))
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
        duration: duration, playing: playing, rate: rate,
        canNext: args["canNext"] as? Bool == true, canPrevious: args["canPrevious"] as? Bool == true
      )
      publish()
    case "artwork":
      if let bytes = args["artwork"] as? FlutterStandardTypedData, bytes.data.count <= 2_000_000 {
        setArtwork(bytes.data)
      }
    case "suspend":
      generation = nil
      snapshot?.playing = false
      snapshot?.rate = 0
      snapshot?.canNext = false
      snapshot?.canPrevious = false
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
    commands.previousTrackCommand.isEnabled = available && snapshot?.canPrevious == true
    commands.changePlaybackPositionCommand.isEnabled = available && (snapshot?.duration ?? 0) > 0
  }

  private func send(_ requested: String, seconds: Double? = nil) {
    guard let owner, let generation, let snapshot else { return }
    let action = requested == "toggle" ? (snapshot.playing ? "pause" : "play") : requested
    let switching = action == "next" || action == "previous"
    guard ["play", "pause", "next", "previous", "seek"].contains(action),
          action != "next" || snapshot.canNext,
          action != "previous" || snapshot.canPrevious else { return }
    if action == "play" || switching { activateAudio() }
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
    // Switching episodes can briefly leave the player without an audio stream.
    if switching {
      task = UIApplication.shared.beginBackgroundTask(withName: "Kchan switch episode") { finishTask() }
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
    if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    refreshActivity()
  }

  @available(iOS 16.1, *)
  private func publishActivity(_ snapshot: Snapshot) {
    let appState = UIApplication.shared.applicationState
    // A paused player may be suspended before Flutter can dispose its route.
    if appState == .background && !snapshot.playing && generation != nil {
      endPlaybackActivity()
      return
    }
    let state = PlaybackActivityAttributes.ContentState(
      title: String(String.UnicodeScalarView(snapshot.title.unicodeScalars.prefix(64))),
      episode: String(String.UnicodeScalarView(snapshot.episode.unicodeScalars.prefix(64))),
      isPlaying: snapshot.playing, canNext: snapshot.canNext, canPrevious: snapshot.canPrevious,
      position: snapshot.position, duration: snapshot.duration, rate: snapshot.rate,
      updatedAt: snapshot.updatedAt, artwork: thumbnail
    )
    if let live = liveActivity as? Activity<PlaybackActivityAttributes> {
      guard live.activityState != .ended && live.activityState != .dismissed else { return }
      let previous = liveTask
      let staleDate = appState == .background ? Date().addingTimeInterval(90) : nil
      liveTask = Task {
        await previous?.value
        if #available(iOS 16.2, *) {
          await live.update(ActivityContent(state: state, staleDate: staleDate))
        } else {
          await live.update(using: state)
        }
      }
      return
    }
    guard generation != nil, snapshot.playing, appState == .active,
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
  nonisolated private static func end(_ activity: Activity<PlaybackActivityAttributes>) async {
    if #available(iOS 16.2, *) {
      await activity.end(nil, dismissalPolicy: .immediate)
    } else {
      await activity.end(using: nil, dismissalPolicy: .immediate)
    }
  }

  private func endPlaybackActivity() {
    guard #available(iOS 16.1, *),
          let live = liveActivity as? Activity<PlaybackActivityAttributes> else { return }
    liveActivity = nil
    var backgroundTask = UIBackgroundTaskIdentifier.invalid
    func finish() {
      guard backgroundTask != .invalid else { return }
      UIApplication.shared.endBackgroundTask(backgroundTask)
      backgroundTask = .invalid
    }
    if UIApplication.shared.applicationState != .active {
      backgroundTask = UIApplication.shared.beginBackgroundTask(
        withName: "Kchan dismiss playback activity", expirationHandler: finish
      )
    }
    let previous = liveTask
    liveTask = Task {
      defer { finish() }
      await previous?.value
      await Self.end(live)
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
    endPlaybackActivity()
    if wasActive {
      Task {
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard owner == nil else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      }
    }
  }

  private func setArtwork(_ data: Data) {
    let expected = session
    artworkTask?.cancel()
    artworkTask = Task {
      let decoded = await Task.detached(priority: .utility) {
        Self.decodeArtwork(data)
      }.value
      guard !Task.isCancelled, session == expected, owner != nil, let decoded else { return }
      let image = decoded.image
      artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
      thumbnail = decoded.thumbnail?.base64EncodedString()
      publish()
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
