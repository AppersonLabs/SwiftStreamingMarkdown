//
//  Copyright (c) Microsoft Corporation. All rights reserved.
//  Licensed under the MIT License. See LICENSE in the project root for license information.
//

#if canImport(AppKit)
import AppKit
import iosMath
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

private struct CachedParagraphNSViewSize {
  let size: CGSize
  let targetWidth: CGFloat
}

class ParagraphNSView: NSTextView {
  private static let jsonEncoder = JSONEncoder()
  static let animationDuration: CFTimeInterval = ParagraphAnimationConstants.fadeInDuration

  private(set) var paragraphContents: NSMutableAttributedString = NSMutableAttributedString()
  private(set) var lineSpacing: CGFloat?
  private var activeAnimations: [FadeAnimationData] = []
  private var fadeAnimationDisplayLink: CADisplayLink?
  private var lastWidth: CGFloat?
  private var cachedSize: CachedParagraphNSViewSize?

  var textContextMenu: TextContextMenu?
  var markdownController: MarkdownController?

  var onUrlTap: (URL) -> Void = { NSWorkspace.shared.open($0) }

  /// Handles a click on prose rather than on a link or an attachment. The
  /// document's `MarkdownController` decides whether it runs.
  var onTap: (any MarkdownTaps)?

  convenience init() {
    let textStorage = NSTextStorage()
    let layoutManager = NSLayoutManager()
    textStorage.addLayoutManager(layoutManager)
    let textContainer = NSTextContainer(containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
    textContainer.widthTracksTextView = true
    textContainer.heightTracksTextView = false
    layoutManager.addTextContainer(textContainer)
    self.init(frame: .zero, textContainer: textContainer)
  }

  override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
    super.init(frame: frameRect, textContainer: container)
    setupView()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    setupView()
  }

  deinit {
    tearDownDisplayLink()
    activeAnimations.removeAll()
  }

  // MARK: - Appearance

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    AppAppearance.update(appearance: effectiveAppearance)
  }

  // MARK: - Intrinsic Content Size

  override var intrinsicContentSize: NSSize {
    let targetWidth = bounds.width
    guard targetWidth > 0, targetWidth.isFinite else {
      return CGSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }
    if let cachedSize, cachedSize.targetWidth == targetWidth {
      return cachedSize.size
    }
    let measuredSize = measureSize(fittingWidth: targetWidth)
    cachedSize = CachedParagraphNSViewSize(size: measuredSize, targetWidth: targetWidth)
    return measuredSize
  }

  /// Measures the size required to lay out the current content within `width`.
  ///
  /// Uses a dedicated, throwaway layout stack instead of the view's own text container.
  /// The display container has `widthTracksTextView = true`, so its width follows the
  /// view's frame width regardless of any `containerSize` we set. When the view is
  /// measured before it has been given a frame (e.g. mid navigation transition) that
  /// tracked width is `0`, which yields a zero height and collapses the paragraph. A
  /// standalone container whose width we set directly always measures correctly.
  func measureSize(fittingWidth width: CGFloat) -> CGSize {
    guard let textStorage else {
      return .zero
    }
    return Self.measureSize(of: textStorage, fittingWidth: width)
  }

  /// Measures `attributedString` with optional `lineSpacing` inside a standalone layout stack.
  /// Pure and independent of the view's `textStorage`, so `sizeThatFits` remains accurate even
  /// when SwiftUI queries it before `updateNSView`.
  static func measureSize(
    of attributedString: NSAttributedString,
    lineSpacing: CGFloat? = nil,
    fittingWidth width: CGFloat
  ) -> CGSize {
    guard attributedString.length > 0, width > 0, width.isFinite else {
      return .zero
    }
    let measuringTextStorage = NSTextStorage(attributedString: styledContents(attributedString, lineSpacing: lineSpacing))
    let measuringLayoutManager = NSLayoutManager()
    let measuringContainer = NSTextContainer(size: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude))
    measuringContainer.lineFragmentPadding = 0
    measuringContainer.maximumNumberOfLines = 0
    measuringContainer.lineBreakMode = .byWordWrapping
    measuringLayoutManager.addTextContainer(measuringContainer)
    measuringTextStorage.addLayoutManager(measuringLayoutManager)
    measuringLayoutManager.ensureLayout(for: measuringContainer)
    let usedRect = measuringLayoutManager.usedRect(for: measuringContainer)
    return CGSize(width: usedRect.width.rounded(.up), height: usedRect.height.rounded(.up))
  }

  override func layout() {
    super.layout()
    guard lastWidth != bounds.width else { return }
    lastWidth = bounds.width
    invalidateCachedSize()
    invalidateIntrinsicContentSize()
  }

  // MARK: - Content Update

  func setParagraphContents(_ newContents: NSMutableAttributedString, lineSpacing: CGFloat? = nil, animatedByWord: Bool) {
    AppAppearance.update(appearance: effectiveAppearance)

    guard paragraphContents != newContents || self.lineSpacing != lineSpacing else {
      return
    }
    self.paragraphContents = newContents
    self.lineSpacing = lineSpacing

    let oldLength = textStorage?.length ?? 0
    let finalString = Self.styledContents(newContents, lineSpacing: lineSpacing)

    tearDownDisplayLink()
    invalidateCachedSize()
    textStorage?.setAttributedString(finalString)

    configureAccessibility(for: finalString)

    invalidateIntrinsicContentSize()

    let newContentLength = (textStorage?.length ?? 0) - oldLength

    if animatedByWord, newContentLength > 0 {
      let newContentRange = NSRange(location: oldLength, length: newContentLength)
      let wordRanges = finalString.splitIntoWords(withIn: newContentRange)
      let wordCount = wordRanges.count
      let delayBetweenWords: Double = ParagraphAnimationConstants.delayBetweenWordsRatio / Double(max(wordCount, 1))
      let baseStartTime = CACurrentMediaTime()
      for (index, wordRange) in wordRanges.enumerated() {
        let animationData = FadeAnimationData(
          startTime: baseStartTime + Double(index) * delayBetweenWords,
          duration: Self.animationDuration,
          range: wordRange
        )
        activeAnimations.append(animationData)
      }

      updateTextViewWithCurrentAnimations()

      if fadeAnimationDisplayLink == nil {
        setUpDisplayLink()
      }
    } else {
      activeAnimations.removeAll()
    }
  }

  // MARK: - Line Spacing

  static func styledContents(_ attributedString: NSAttributedString, lineSpacing: CGFloat?) -> NSAttributedString {
    guard let lineSpacing else {
      return attributedString
    }
    let result = NSMutableAttributedString(attributedString: attributedString)
    let paragraphStyle = NSMutableParagraphStyle()
    paragraphStyle.lineSpacing = lineSpacing
    paragraphStyle.alignment = .left
    result.addAttribute(.paragraphStyle, value: paragraphStyle, range: NSRange(location: 0, length: result.length))
    return result
  }

  // MARK: - View Setup

  private func setupView() {
    if NSTextAttachment.textAttachmentViewProviderClass(forFileType: UTType.data.identifier) == nil {
      NSTextAttachment.registerViewProviderClass(LatexViewProvider.self, forFileType: UTType.data.identifier)
    }

    isEditable = false
    isSelectable = true
    drawsBackground = false
    textContainer?.lineFragmentPadding = 0
    textContainer?.widthTracksTextView = true
    textContainer?.heightTracksTextView = false
    textContainer?.maximumNumberOfLines = 0
    textContainer?.lineBreakMode = .byWordWrapping

    isVerticallyResizable = true
    isHorizontallyResizable = false

    linkTextAttributes = [:]

    setContentHuggingPriority(.defaultHigh, for: .vertical)
    setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
    setContentHuggingPriority(.defaultLow, for: .horizontal)
    setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    NotificationCenter.default.addObserver(self, selector: #selector(attachmentChanged(_:)), name: .markdownAttachmentChanged, object: nil)
  }

  @objc private func attachmentChanged(_ notification: Notification) {
    guard let attachment = notification.object as? NSTextAttachment, textStorage?.redraw(attachment) == true else { return }
    needsDisplay = true
  }

  // MARK: - Copying

  /// Copies and drags the words without decorations such as link icons.
  override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
    guard let textStorage, textStorage.hasDecoration(in: selectedRange()) else {
      return super.writeSelection(to: pboard, type: type)
    }
    let selection = textStorage.withoutDecorations(in: selectedRange())
    let range = NSRange(location: 0, length: selection.length)
    switch type {
    case .string:
      return pboard.setString(selection.string, forType: .string)
    case .rtf:
      return selection.rtf(from: range).map { pboard.setData($0, forType: .rtf) } ?? false
    case .rtfd:
      return selection.rtfd(from: range).map { pboard.setData($0, forType: .rtfd) } ?? false
    default:
      return false
    }
  }

  // MARK: - Accessibility

  private func generateAccessibilityContent(from attributedString: NSAttributedString) -> (label: String?, actions: [() -> Void])? {
    var labelComponents: [String] = []
    var hasAttachments = false
    let fullRange = NSRange(location: 0, length: attributedString.length)

    attributedString.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
      if let attachment = attrs[.attachment] as? InlineCitationAttachment,
         let citationData = attachment.citationData {
        labelComponents.append(citationData.accessibilityLabel)
        hasAttachments = true
      } else if attrs[.markdownDecoration] == nil {
        let text = attributedString.attributedSubstring(from: range).string
        if !text.isEmpty {
          labelComponents.append(text)
        }
      }
    }

    guard hasAttachments else { return nil }
    let label = labelComponents.isEmpty ? nil : labelComponents.joined()
    return (label: label, actions: [])
  }

  private func configureAccessibility(for attributedString: NSAttributedString) {
    if let content = generateAccessibilityContent(from: attributedString) {
      setAccessibilityLabel(content.label)
    } else {
      setAccessibilityLabel(attributedString.plainText)
    }
  }

  // MARK: - Fade Animation

  @objc private func updateFadeAnimation() {
    let currentTime = CACurrentMediaTime()
    var completedAnimations: [UUID] = []

    updateTextViewWithCurrentAnimations()

    for animation in activeAnimations {
      let elapsed = currentTime - animation.startTime
      let progress = elapsed / animation.duration
      if progress >= 1.0 {
        completedAnimations.append(animation.id)
      }
    }
    activeAnimations.removeAll { completedAnimations.contains($0.id) }

    if activeAnimations.isEmpty {
      tearDownDisplayLink()
    }
  }

  private func updateTextViewWithCurrentAnimations() {
    guard let textStorage else { return }
    let currentTime = CACurrentMediaTime()

    textStorage.beginEditing()
    defer { textStorage.endEditing() }

    for animation in activeAnimations {
      guard animation.range.location + animation.range.length <= textStorage.length else {
        continue
      }
      let elapsed = currentTime - animation.startTime
      let animatedAlpha: CGFloat

      if elapsed < 0 {
        animatedAlpha = 0.0
      } else {
        let progress = min(max(elapsed / animation.duration, 0.0), 1.0)
        let easedProgress = paragraphEaseOut(progress)
        animatedAlpha = easedProgress
      }

      let defaultColor = NSColor(Color.Theme.Foreground.Primary.Primary750)
      textStorage.enumerateAttribute(.foregroundColor, in: animation.range, options: []) { value, range, _ in
        let baseColor = (value as? NSColor) ?? defaultColor
        textStorage.addAttribute(.foregroundColor, value: baseColor.withAlphaComponent(animatedAlpha), range: range)
      }
    }
  }

  private func setUpDisplayLink() {
    let link = displayLink(
      target: self,
      selector: #selector(updateFadeAnimation)
    )
    link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    link.add(to: .main, forMode: .common)
    fadeAnimationDisplayLink = link
  }

  private func tearDownDisplayLink() {
    fadeAnimationDisplayLink?.invalidate()
    fadeAnimationDisplayLink = nil
  }

  private func invalidateCachedSize() {
    cachedSize = nil
  }

  func setTextContextMenu(_ menu: TextContextMenu?) {
    textContextMenu = menu
  }

  func setMarkdownController(_ controller: MarkdownController?) {
    guard controller !== markdownController else { return }
    clearSelection()
    markdownController = controller
  }

  // MARK: - Link Clicks

  // swiftlint:disable:next no_any
  override func clicked(onLink link: Any, at charIndex: Int) {
    if let url = link as? URL {
      onUrlTap(url)
    } else if let string = link as? String, let url = URL.fromMixedEncodingString(string) {
      onUrlTap(url)
    }
  }

  // MARK: - Prose Clicks

  override func mouseDown(with event: NSEvent) {
    let wasSelected = hasSelection || markdownController?.hasSelection == true
    // Returns once the mouse is up: the text view tracks the drag itself.
    super.mouseDown(with: event)
    let point = convert(event.locationInWindow, from: nil)
    guard event.clickCount == 1, !hasSelection else { return }
    if let url = decorationLink(at: point) {
      onUrlTap(url)
    } else if !isInteractive(at: point) {
      markdownController?.tap(onTap, wasSelected: wasSelected)
    }
  }

  /// The destination of a decoration, such as a link icon, drawn under `point`.
  private func decorationLink(at point: NSPoint) -> URL? {
    guard let layoutManager, let textContainer, let textStorage else { return nil }
    let location = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
    let glyph = layoutManager.glyphIndex(for: location, in: textContainer)
    guard layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer).contains(location) else {
      return nil
    }
    return textStorage.decorationLink(at: layoutManager.characterIndexForGlyph(at: glyph))
  }

  override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
    super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
    markdownController?.select(self)
  }

  /// Whether a link or an attachment sits on either side of `point`.
  private func isInteractive(at point: NSPoint) -> Bool {
    guard let textStorage else { return false }
    let index = characterIndexForInsertion(at: point)
    return [index - 1, index].contains { index in
      guard index >= 0, index < textStorage.length else { return false }
      let attributes = textStorage.attributes(at: index, effectiveRange: nil)
      return attributes[.link] != nil || attributes[.attachment] != nil
    }
  }

  // MARK: - Context Menu

  override func menu(for event: NSEvent) -> NSMenu? {
    guard let textContextMenu, let textStorage else {
      return super.menu(for: event)
    }

    let selectedText = textStorage.plainText(in: selectedRange())

    // Start from the native context menu so system items (Copy, Look Up,
    // Translate, Share, Services, …) are preserved, then inject the configured
    // groups at the top, above the system items.
    let menu = super.menu(for: event) ?? NSMenu()

    var injected: [NSMenuItem] = []
    // The built-in "Select more text" group (when enabled) is prepended by
    // `MarkdownRenderConfig.resolvedTextContextMenu`, so it renders first.
    for group in textContextMenu.menuGroups {
      if group.displayInline {
        for item in group.items {
          injected.append(makeMenuItem(for: item, selectedText: selectedText))
        }
      } else {
        let submenu = NSMenu(title: group.title ?? "")
        for item in group.items {
          submenu.addItem(makeMenuItem(for: item, selectedText: selectedText))
        }
        let submenuItem = NSMenuItem(title: group.title ?? "", action: nil, keyEquivalent: "")
        submenuItem.submenu = submenu
        injected.append(submenuItem)
      }
      injected.append(.separator())
    }

    // Insert the block in order at the top; its trailing separator divides it
    // from the native items (Copy, …) that follow.
    var insertAt = 0
    for item in injected {
      menu.insertItem(item, at: insertAt)
      insertAt += 1
    }

    // Notify controller of menu appearance (excluding the built-in item)
    if let markdownController {
      for group in textContextMenu.menuGroups {
        for item in group.items where item.id != TextSelectionConfig.selectMoreItemID {
          markdownController.onContextMenuAppear(id: item.id, selectedContent: selectedText)
        }
      }
    }

    return menu
  }

  private func makeMenuItem(for item: TextContextMenuItem, selectedText: String) -> NSMenuItem {
    if item.id == TextSelectionConfig.selectMoreItemID {
      let menuItem = NSMenuItem(title: item.title, action: #selector(selectMoreTextTapped), keyEquivalent: "")
      menuItem.target = self
      return menuItem
    }
    let menuItem = NSMenuItem(title: item.title, action: #selector(contextMenuItemTapped(_:)), keyEquivalent: "")
    menuItem.representedObject = ContextMenuAction(id: item.id, selectedText: selectedText)
    menuItem.target = self
    return menuItem
  }

  @objc private func selectMoreTextTapped() {
    markdownController?.requestTextSelection()
  }

  @objc private func contextMenuItemTapped(_ sender: NSMenuItem) {
    guard let action = sender.representedObject as? ContextMenuAction else { return }
    markdownController?.onContextMenuTap(id: action.id, selectedContent: action.selectedText)
  }
}

extension ParagraphNSView: ProseSelection {
  var hasSelection: Bool { selectedRange().length > 0 }

  func clearSelection() {
    guard hasSelection else { return }
    setSelectedRange(NSRange(location: selectedRange().location, length: 0))
  }
}

// MARK: - Context Menu Action Helper

private struct ContextMenuAction {
  let id: String
  let selectedText: String
}

#endif
