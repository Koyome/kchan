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
      player(context).padding(14)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          HStack(spacing: 4) {
            appIcon(size: 17)
            Text("K酱").font(.system(size: 11, weight: .semibold))
              .fixedSize()
          }
          .padding(.leading, 4)
        }
        DynamicIslandExpandedRegion(.bottom) {
          player(context)
            .padding(.horizontal, 5)
            .padding(.bottom, 3)
        }
      } compactLeading: {
        appIcon(size: 19)
      } compactTrailing: {
        Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
          .font(.system(size: 12, weight: .semibold))
          .accessibilityLabel(context.state.isPlaying ? "播放中" : "已暂停")
      } minimal: {
        appIcon(size: 18)
      }
    }
  }

  private func player(_ context: ActivityViewContext<PlaybackActivityAttributes>) -> some View {
    let state = context.state
    return VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        artwork(state)
        VStack(alignment: .leading, spacing: 3) {
          Text(state.title)
            .font(.system(size: 14, weight: .semibold))
            .lineLimit(1)
          Text(state.episode)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        controls(context)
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

  private func artwork(_ state: PlaybackActivityAttributes.ContentState) -> some View {
    Group {
      if let data = state.artwork, let image = UIImage(data: data, scale: 2) {
        Image(uiImage: image).resizable().scaledToFill()
      } else {
        appIcon(size: 24)
          .frame(width: 40, height: 52)
          .background(.secondary.opacity(0.14))
      }
    }
    .frame(width: 40, height: 52)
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
      HStack(spacing: 6) {
        Button(intent: PlaybackControlIntent(
          session: context.attributes.session, action: context.state.isPlaying ? "pause" : "play"
        )) {
          Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 38, height: 38)
            .background(Color(uiColor: .systemRed), in: Circle())
        }
        .accessibilityLabel(context.state.isPlaying ? "暂停" : "播放")
        Button(intent: PlaybackControlIntent(session: context.attributes.session, action: "next")) {
          Image(systemName: "forward.end.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: 34, height: 34)
            .background(.primary.opacity(0.12), in: Circle())
        }
        .accessibilityLabel("下一集")
        .disabled(!context.state.canNext)
        .opacity(context.state.canNext ? 1 : 0.4)
      }
      .buttonStyle(.plain)
    }
  }
}
