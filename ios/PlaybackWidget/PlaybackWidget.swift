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
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          artwork(context.state, width: 36, height: 48)
          titles(context.state)
          Spacer(minLength: 0)
          controls(context)
        }
        progress(context.state)
      }
      .padding(14)
    } dynamicIsland: { context in
      DynamicIsland {
        DynamicIslandExpandedRegion(.leading) {
          artwork(context.state, width: 34, height: 42)
        }
        DynamicIslandExpandedRegion(.center) {
          titles(context.state)
        }
        DynamicIslandExpandedRegion(.bottom) {
          HStack(spacing: 12) {
            progress(context.state)
            controls(context)
          }
          .padding(.horizontal, 7)
        }
      } compactLeading: {
        artwork(context.state, width: 19, height: 19)
      } compactTrailing: {
        Image(systemName: context.state.isPlaying ? "play.fill" : "pause.fill")
          .accessibilityLabel(context.state.isPlaying ? "播放中" : "已暂停")
      } minimal: {
        artwork(context.state, width: 18, height: 18)
      }
    }
  }

  private func titles(_ state: PlaybackActivityAttributes.ContentState) -> some View {
    VStack(alignment: .leading, spacing: 3) {
      Text(state.title).font(.subheadline.weight(.semibold)).lineLimit(1)
      Text(state.episode).font(.caption).foregroundStyle(.secondary).lineLimit(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func artwork(
    _ state: PlaybackActivityAttributes.ContentState, width: CGFloat, height: CGFloat
  ) -> some View {
    Group {
      if let data = state.artwork, let image = UIImage(data: data, scale: 2) {
        Image(uiImage: image).resizable().scaledToFill()
      } else {
        Image(systemName: "play.rectangle").font(.caption)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(.secondary.opacity(0.15))
      }
    }
    .frame(width: width, height: height)
    .clipShape(RoundedRectangle(cornerRadius: 5))
    .accessibilityHidden(true)
  }

  @ViewBuilder
  private func progress(_ state: PlaybackActivityAttributes.ContentState) -> some View {
    if state.duration > 0 {
      if state.rate > 0 && state.position < state.duration {
        let start = state.updatedAt.addingTimeInterval(-state.position / state.rate)
        let end = start.addingTimeInterval(state.duration / state.rate)
        ProgressView(timerInterval: start...end, countsDown: false) { EmptyView() } currentValueLabel: {
          EmptyView()
        }
        .accessibilityLabel("播放进度")
      } else {
        ProgressView(value: min(state.position / state.duration, 1))
          .accessibilityLabel("播放进度")
      }
    } else {
      ProgressView(value: 0).accessibilityLabel("播放进度")
    }
  }

  @ViewBuilder
  private func controls(_ context: ActivityViewContext<PlaybackActivityAttributes>) -> some View {
    if #available(iOS 17.0, *) {
      HStack(spacing: 5) {
        Button(intent: PlaybackControlIntent(
          session: context.attributes.session, action: context.state.isPlaying ? "pause" : "play"
        )) {
          Image(systemName: context.state.isPlaying ? "pause.fill" : "play.fill")
            .frame(width: 32, height: 32)
        }
        .accessibilityLabel(context.state.isPlaying ? "暂停" : "播放")
        Button(intent: PlaybackControlIntent(session: context.attributes.session, action: "next")) {
          Image(systemName: "forward.end.fill").frame(width: 32, height: 32)
        }
        .accessibilityLabel("下一集")
        .disabled(!context.state.canNext)
        .opacity(context.state.canNext ? 1 : 0.4)
      }
      .buttonStyle(.borderless)
    }
  }
}
