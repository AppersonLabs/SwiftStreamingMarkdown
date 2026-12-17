//
//  Copyright (c) Microsoft Corporation. All rights reserved.
//  Licensed under the MIT License. See LICENSE in the project root for license information.
//

#if canImport(AppKit)
import SwiftUI

struct ParagraphView: NSViewRepresentable {
  @Environment(\.openURL) var openURL
  @Environment(\.markdownConfig) var config: MarkdownRenderConfig
  @Environment(\.markdownController) var markdownController: MarkdownController?
  @Environment(\.markdownTap) var onTap

  var contents: NSMutableAttributedString
  var lineSpacing: CGFloat?

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  func makeNSView(context: Context) -> ParagraphNSView {
    let openUrlFunction = openURL.callAsFunction(_:)
    // Do not reuse paragraph views on macOS. Reused NSTextView instances can retain
    // stale attachment subviews (e.g. LaTeX views vended by LatexViewProvider) from a
    // previously displayed document, which then render at the wrong positions. Each
    // paragraph gets its own view instead.
    let view = ParagraphNSView()
    view.onUrlTap = openUrlFunction
    view.onTap = onTap
    view.setParagraphContents(contents, lineSpacing: lineSpacing, animatedByWord: false)
    view.setTextContextMenu(config.resolvedTextContextMenu)
    view.setMarkdownController(markdownController)

    if config.shouldAnimateText {
      view.alphaValue = 0
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = ParagraphNSView.animationDuration
        view.animator().alphaValue = 1
      }
    }

    return view
  }

  func updateNSView(_ view: ParagraphNSView, context: Context) {
    if view.paragraphContents != contents || view.lineSpacing != lineSpacing {
      let shouldAnimate = view.window != nil && config.shouldAnimateText
      view.setParagraphContents(contents, lineSpacing: lineSpacing, animatedByWord: shouldAnimate)
    }
    view.setTextContextMenu(config.resolvedTextContextMenu)
    view.setMarkdownController(markdownController)
    view.onTap = onTap
  }

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: ParagraphNSView, context: Context) -> CGSize? {
    fittedSize(for: proposal, coordinator: context.coordinator)
  }

  /// Measures `contents` directly rather than `nsView.textStorage` so querying `sizeThatFits`
  /// before `updateNSView` cannot cache the previous text's height under the new contents.
  func fittedSize(for proposal: ProposedViewSize, coordinator: Coordinator) -> CGSize? {
    if proposal.width == nil {
      let size = ParagraphNSView.styledContents(contents, lineSpacing: lineSpacing).size()
      return CGSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
    }
    guard let width = proposal.width, width > 0, width.isFinite else {
      return nil
    }

    if coordinator.lastContents?.isEqual(to: contents) != true || lineSpacing != coordinator.lastLineSpacing {
      coordinator.fit = nil
      coordinator.lastContents = NSAttributedString(attributedString: contents)
      coordinator.lastLineSpacing = lineSpacing
    }

    let cacheKey = (width * 10).rounded() / 10

    if let fit = coordinator.fit, fit.width == cacheKey {
      return fit.size
    }

    let calculatedSize = ParagraphNSView.measureSize(of: contents, lineSpacing: lineSpacing, fittingWidth: width)

    coordinator.fit = (cacheKey, calculatedSize)
    return calculatedSize
  }

  class Coordinator {
    var fit: (width: CGFloat, size: CGSize)?
    var lastContents: NSAttributedString?
    var lastLineSpacing: CGFloat?
  }
}

extension ParagraphView: Equatable {
  static func == (lhs: ParagraphView, rhs: ParagraphView) -> Bool {
    lhs.contents.isEqual(to: rhs.contents) && lhs.lineSpacing == rhs.lineSpacing
  }
}
#endif
