import ActivityKit
import AppIntents
import SwiftUI
import UIKit
import WidgetKit

@main
struct PlaybackWidgetBundle: WidgetBundle {
  var body: some Widget { PlaybackWidget() }
}

struct PlaybackWidget: Widget {
  var body: some WidgetConfiguration {
    ActivityConfiguration(for: PlaybackActivityAttributes.self) { context in
      presentation(context).padding(14)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.bottom) {
          presentation(context, expanded: true)
            .padding(.horizontal, 3)
            .padding(.bottom, 6)
        }
      } compactLeading: {
        appIcon(size: 19)
      } compactTrailing: {
        let stale = isStale(context)
        Image(systemName: stale ? "clock" : (context.state.isPlaying ? "waveform" : "pause.fill"))
          .font(.system(size: 12, weight: .semibold))
          .accessibilityLabel(stale ? "播放状态已过期" : (context.state.isPlaying ? "播放中" : "已暂停"))
      } minimal: {
        appIcon(size: 18)
      }
    }
  }

  private func isStale(_ context: ActivityViewContext<PlaybackActivityAttributes>) -> Bool {
    if #available(iOS 16.2, *) { return context.isStale }
    return false
  }

  @ViewBuilder
  private func presentation(
    _ context: ActivityViewContext<PlaybackActivityAttributes>, expanded: Bool = false
  ) -> some View {
    if isStale(context) {
      Label("播放状态已过期", systemImage: "clock")
        .font(.subheadline)
        .frame(maxWidth: .infinity, alignment: .leading)
    } else {
      player(context, expanded: expanded)
    }
  }

  private func player(
    _ context: ActivityViewContext<PlaybackActivityAttributes>, expanded: Bool = false
  ) -> some View {
    let state = context.state
    return VStack(alignment: .leading, spacing: expanded ? 3 : 7) {
      HStack(spacing: 10) {
        artwork(state, width: expanded ? 36 : 40, height: expanded ? 44 : 52)
        VStack(alignment: .leading, spacing: 2) {
          if !expanded {
            HStack(spacing: 4) {
              appIcon(size: 13)
              Text("K酱")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            }
          }
          HStack(spacing: 5) {
            if expanded { appIcon(size: 13) }
            Text(state.title)
              .font(.system(size: 14, weight: .semibold))
              .lineLimit(1)
          }
          Text(state.episode)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      if state.duration > 0 {
        HStack(spacing: 8) {
          progress(state).frame(maxWidth: .infinity)
          Text(durationLabel(state.duration))
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .accessibilityLabel("总时长 \(durationLabel(state.duration))")
        }
      }
      controls(context).layoutPriority(expanded ? 1 : 0)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func durationLabel(_ seconds: Double) -> String {
    let time = Int(seconds)
    if time >= 3600 {
      return String(format: "%d:%02d:%02d", time / 3600, time / 60 % 60, time % 60)
    }
    return String(format: "%d:%02d", time / 60, time % 60)
  }

  private func appIcon(size: CGFloat) -> some View {
    Image("KchanBadge").resizable().scaledToFit()
      .frame(width: size, height: size)
      .clipShape(RoundedRectangle(cornerRadius: size * 0.24))
      .accessibilityHidden(true)
  }

  private func artwork(
    _ state: PlaybackActivityAttributes.ContentState, width: CGFloat, height: CGFloat
  ) -> some View {
    Group {
      if let encoded = state.artwork, let data = Data(base64Encoded: encoded),
         let image = UIImage(data: data, scale: 2) {
        Image(uiImage: image).resizable().scaledToFill()
      } else {
        Image(systemName: "film")
          .font(.system(size: 15))
          .foregroundStyle(.secondary)
          .frame(width: width, height: height)
          .background(.secondary.opacity(0.14))
      }
    }
    .frame(width: width, height: height)
    .clipShape(RoundedRectangle(cornerRadius: 8))
    .accessibilityHidden(true)
  }

  @ViewBuilder
  private func progress(_ state: PlaybackActivityAttributes.ContentState) -> some View {
    if state.rate > 0 && state.position < state.duration {
      let start = state.updatedAt.addingTimeInterval(-state.position / state.rate)
      let end = start.addingTimeInterval(state.duration / state.rate)
      ProgressView(timerInterval: start...end, countsDown: false) { EmptyView() } currentValueLabel: {
        EmptyView()
      }
      .tint(Color(uiColor: .systemRed))
      .accessibilityLabel("播放进度")
    } else {
      ProgressView(value: min(state.position / state.duration, 1))
        .tint(Color(uiColor: .systemRed))
        .accessibilityLabel("播放进度")
    }
  }

  @ViewBuilder
  private func controls(_ context: ActivityViewContext<PlaybackActivityAttributes>) -> some View {
    if #available(iOS 17.0, *) {
      HStack(spacing: 26) {
        skipButton(context, previous: true)
        Button(intent: PlaybackControlIntent(
          session: context.attributes.session, action: context.state.isPlaying ? "pause" : "play"
        )) {
          Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(Color(uiColor: .systemRed), in: Circle())
        }
        .accessibilityLabel(context.state.isPlaying ? "暂停" : "播放")
        skipButton(context, previous: false)
      }
      .frame(maxWidth: .infinity)
      .buttonStyle(.plain)
    }
  }

  @available(iOS 17.0, *)
  private func skipButton(
    _ context: ActivityViewContext<PlaybackActivityAttributes>, previous: Bool
  ) -> some View {
    let enabled = previous ? context.state.canPrevious : context.state.canNext
    return Button(intent: PlaybackControlIntent(
      session: context.attributes.session, action: previous ? "previous" : "next"
    )) {
      Image(systemName: previous ? "backward.end.fill" : "forward.end.fill")
        .font(.system(size: 13, weight: .semibold))
        .frame(width: 34, height: 34)
        .background(.primary.opacity(0.12), in: Circle())
    }
    .accessibilityLabel(previous ? "上一集" : "下一集")
    .disabled(!enabled)
    .opacity(enabled ? 1 : 0.4)
  }
}
