//
//  Copyright (c) Microsoft Corporation. All rights reserved.
//  Licensed under the MIT License. See LICENSE in the project root for license information.
//

#if canImport(UIKit)
import iosMath
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct AccessibilityContent {
  let label: String?
  let actions: [UIAccessibilityCustomAction]
}

private struct CachedParagraphUIViewSize {
  let size: CGSize
  let targetWidth: CGFloat
}

class ParagraphUIView: UITextView {
  private static let jsonEncoder = JSONEncoder()
  static let animationDuration: CFTimeInterval = ParagraphAnimationConstants.fadeInDuration

  private(set) var paragraphContents: NSMutableAttributedString = NSMutableAttributedString()
  private(set) var lineSpacing: CGFloat?
  private var activeAnimations: [FadeAnimationData] = []
  private var fadeAnimationDisplayLink: CADisplayLink?
  private var cachedSize: CachedParagraphUIViewSize?

  var textContextMenu: TextContextMenu?
  var markdownController: MarkdownController?
  private var textSelectionMenuStyle: TextSelectionMenuStyle = .system
  private var canSelectMore = false
  /// The request whose menu the host is showing, until the selection moves on.
  private weak var selectionMenuRequest: TextSelectionMenuRequest?
  /// The phrase shaded in this paragraph, see `MarkdownHighlight`.
  private var highlightState = HighlightState()

  // To override the behaviour of this property, do so on ParagraphView's SwiftUI wrapper.
  var onUrlTap: (URL) -> Void = { UIApplication.shared.open($0) }

  override init(frame: CGRect, textContainer: NSTextContainer?) {
    super.init(frame: frame, textContainer: textContainer)
    delegate = self
    setupView()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    delegate = self
    setupView()
  }

  deinit {
    tearDownDisplayLink()
    activeAnimations.removeAll()
  }

  override func willMove(toWindow newWindow: UIWindow?) {
    super.willMove(toWindow: newWindow)
    // Fix for crash: "UIPreviewTarget requires that the container view is in a window". When the view is removed from the window (e.g. scrolled out in LazyVStack), we should clear the selection to prevent any pending menu or drag interactions from trying to reference the detached view.
    if newWindow == nil {
      selectedTextRange = nil
    }
  }

  override func resignFirstResponder() -> Bool {
    let result = super.resignFirstResponder()
    if result {
      selectedTextRange = nil
    }
    return result
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    if traitCollection.userInterfaceStyle != previousTraitCollection?.userInterfaceStyle {
      AppAppearance.update(style: traitCollection.userInterfaceStyle)
    }
  }

  override var intrinsicContentSize: CGSize {
    if let cachedSize {
      return cachedSize.size
    }
    var targetWidth = bounds.width
    if targetWidth <= 0 || targetWidth.isInfinite {
      // When bounds.width is not valid, we have to give a best guess, otherwise Chat becomes blank in some cases sometimes. It may be related to LazyVStack.
      // UIScreen has no meaning in visionOS's windowed, unbounded space, so
      // fall back to the window's own bounds there instead.
      #if os(visionOS)
      targetWidth = window?.bounds.width ?? 400
      #else
      targetWidth = UIScreen.main.bounds.width
      #endif
    }
    let targetSize = CGSize(width: targetWidth, height: .greatestFiniteMagnitude)
    let contentSize = sizeThatFits(targetSize)
    let roundedUpSize = CGSize(width: contentSize.width.rounded(.up), height: contentSize.height.rounded(.up))
    cachedSize = CachedParagraphUIViewSize(size: roundedUpSize, targetWidth: targetWidth)
    return roundedUpSize
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if bounds.width != cachedSize?.targetWidth {
      invalidateCachedSize()
    }
    invalidateIntrinsicContentSize()
  }

  func setParagraphContents(_ newContents: NSMutableAttributedString, lineSpacing: CGFloat? = nil, animatedByWord: Bool) {
    // Keep the cached interface style up to date for citation preview rendering.
    // This runs on the main thread so it's safe to read traitCollection here.
    AppAppearance.update(style: traitCollection.userInterfaceStyle)

    guard paragraphContents != newContents || self.lineSpacing != lineSpacing else {
      return
    }
    self.paragraphContents = newContents
    self.lineSpacing = lineSpacing

    let oldAttributedString: NSAttributedString = attributedText
    let finalString: NSMutableAttributedString
    if lineSpacing != nil {
      finalString = applyLineSpacing(to: newContents, lineSpacing: lineSpacing)
    } else {
      finalString = newContents
    }

    guard finalString != oldAttributedString else {
      return
    }

    // Stop display link update before updating the attributed string
    tearDownDisplayLink()
    invalidateCachedSize()
    attributedText = finalString
    // The new string carries no shading: find the phrase again in it.
    highlightState.range = nil
    highlightState.coveredBackgrounds = []
    applyHighlight(follow: false)

    configureAccessibility(for: finalString)

    invalidateIntrinsicContentSize()

    let newContentLength = attributedText.length - oldAttributedString.length

    if animatedByWord,
       newContentLength > 0 {
      // Animate word by word
      let newContentRange = NSRange(location: oldAttributedString.length, length: newContentLength)
      let wordRanges = attributedText.splitIntoWords(withIn: newContentRange)
      let wordCount = wordRanges.count
      let delayBetweenWords: Double = ParagraphAnimationConstants.delayBetweenWordsRatio / Double(wordCount)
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
      // If no animation needed anymore, clean up all existings animations if any.
      activeAnimations.removeAll()
    }
  }

  private func applyLineSpacing(to attributedString: NSMutableAttributedString, lineSpacing: CGFloat?) -> NSMutableAttributedString {
    let result = NSMutableAttributedString(attributedString: attributedString)
    if let lineSpacing {
      result.setLineSpacing(lineSpacing)
    }
    return result
  }

  private func setupView() {
    // Only register if not already registered to prevent conflicts
    if NSTextAttachment.textAttachmentViewProviderClass(forFileType: UTType.data.identifier) == nil {
      NSTextAttachment.registerViewProviderClass(LatexViewProvider.self, forFileType: UTType.data.identifier)
    }

    isEditable = false
    isSelectable = true
    isScrollEnabled = false
    // .natural (not .left) so TextKit resolves alignment per paragraph from
    // the text's own script — RTL content (Arabic, Hebrew, ...) reads right,
    // independent of the device's locale/region.
    textAlignment = .natural
    backgroundColor = .clear
    if #available(iOS 18.0, visionOS 2.4, *) {
      writingToolsBehavior = .none
    }

    setContentHuggingPriority(.defaultHigh, for: .vertical)
    setContentCompressionResistancePriority(.defaultHigh, for: .vertical)
    setContentHuggingPriority(.defaultLow, for: .horizontal)
    setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    textContainerInset = .zero
    textContainer.lineFragmentPadding = 0
    textContainer.widthTracksTextView = true
    textContainer.heightTracksTextView = true
    textContainer.maximumNumberOfLines = 0
    textContainer.lineBreakMode = .byWordWrapping

    // When this is empty, UITextView will not override the styles set by attributes
    self.linkTextAttributes = [:]

    // Disable drag interaction to prevent crashes related to dragging from a view that might disappear
    textDragInteraction?.isEnabled = false
  }

  /// Creates a custom accessibility action that forwards activation to `onUrlTap`.
  private func makeAccessibilityAction(name: String, url: URL) -> UIAccessibilityCustomAction {
    return UIAccessibilityCustomAction(name: name) { [weak self] _ in
      guard let self else { return false }
      self.onUrlTap(url)
      return true
    }
  }

  /// Generate accessibility label and actions in a single pass (optimized)
  private func generateAccessibilityContent(from attributedString: NSAttributedString) -> AccessibilityContent? {
    var labelComponents: [String] = []
    var actions: [UIAccessibilityCustomAction] = []
    let fullRange = NSRange(location: 0, length: attributedString.length)

    attributedString.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
      // Handle citation attachments
      if let attachment = attrs[.attachment] as? InlineCitationAttachment,
         let citationData = attachment.citationData {
        // Add to accessibility label
        labelComponents.append(citationData.accessibilityLabel)

        // Create accessibility action for citations
        let actionName = String.openCitation(citationLabel: citationData.accessibilityLabel)
        let action = makeAccessibilityAction(name: actionName, url: citationData.url)
        actions.append(action)
      } else {
        // Add the regular text for this range
        let substring = attributedString.attributedSubstring(from: range)
        let text = substring.string
        if !text.isEmpty {
          labelComponents.append(text)
        }
      }
    }

    let accessibilityLabel = labelComponents.isEmpty ? nil : labelComponents.joined()

    // Return nil if no attachments were found
    guard !actions.isEmpty else { return nil }

    return AccessibilityContent(label: accessibilityLabel, actions: actions)
  }

  /// Configure accessibility properties for the text view
  private func configureAccessibility(for attributedString: NSAttributedString) {
    // Generate the full accessibility content directly
    if let accessibilityContent = generateAccessibilityContent(from: attributedString) {
      // We have citations, use the generated content
      accessibilityLabel = accessibilityContent.label
      accessibilityCustomActions = accessibilityContent.actions
    } else {
      // No citations found, just use the plain text
      accessibilityLabel = attributedString.string
      accessibilityCustomActions = nil
    }
  }

  @objc private func updateFadeAnimation() {
    let currentTime = CACurrentMediaTime()
    var completedAnimations: [UUID] = []

    updateTextViewWithCurrentAnimations()

    // Remove completed animations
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

      // Apply alpha to this animation's range, preserving each span's
      // existing foreground color. Spans with no foreground color get a
      // sensible default so they still fade in instead of disappearing.
      let defaultColor = UIColor(Color.Theme.Foreground.Primary.Primary750)
      textStorage.enumerateAttribute(.foregroundColor, in: animation.range, options: []) { value, range, _ in
        let baseColor = (value as? UIColor) ?? defaultColor
        textStorage.addAttribute(.foregroundColor, value: baseColor.withAlphaComponent(animatedAlpha), range: range)
      }
    }
  }

  private func setUpDisplayLink() {
    fadeAnimationDisplayLink = CADisplayLink(target: self, selector: #selector(updateFadeAnimation))
    fadeAnimationDisplayLink?.preferredFramesPerSecond = 60
    fadeAnimationDisplayLink?.add(to: .main, forMode: .common)
  }

  private func tearDownDisplayLink() {
    fadeAnimationDisplayLink?.remove(from: .main, forMode: .common)
    fadeAnimationDisplayLink = nil
  }

  private func invalidateCachedSize() {
    cachedSize = nil
  }

  func setTextContextMenu(_ menu: TextContextMenu?) {
    textContextMenu = menu
  }

  func setMarkdownController(_ controller: MarkdownController?) {
    markdownController = controller
  }

  func setTextSelectionMenuStyle(_ style: TextSelectionMenuStyle, canSelectMore: Bool) {
    textSelectionMenuStyle = style
    self.canSelectMore = canSelectMore
  }

  /// Packs the current selection for `MarkdownListener.onSelectionMenuRequest`.
  func makeSelectionMenuRequest(for range: NSRange) -> TextSelectionMenuRequest {
    let clampedRange = NSIntersectionRange(range, NSRange(location: 0, length: attributedText.length))
    return TextSelectionMenuRequest(
      selectedContent: attributedText.attributedSubstring(from: clampedRange).string,
      anchorRect: selectionBoundsInWindow(for: clampedRange),
      canSelectMore: canSelectMore,
      selectedRange: clampedRange,
      selectMore: { [weak controller = markdownController] in controller?.requestTextSelection() },
      clearSelection: { [weak self] in self?.selectedTextRange = nil }
    )
  }

  /// Union of the selection's line rects, in window coordinates. Falls back to
  /// the whole paragraph when the range can't be placed (e.g. mid-relayout).
  private func selectionBoundsInWindow(for range: NSRange) -> CGRect {
    guard let start = position(from: beginningOfDocument, offset: range.location),
          let end = position(from: start, offset: range.length),
          let textRange = textRange(from: start, to: end) else {
      return convert(bounds, to: nil)
    }
    let union = selectionRects(for: textRange)
      .map(\.rect)
      .filter { !$0.isEmpty }
      .reduce(CGRect.null) { $0.union($1) }
    return convert(union.isNull ? bounds : union, to: nil)
  }
}

// MARK: - UITextViewDelegate
extension ParagraphUIView: UITextViewDelegate {
  func textView(_ textView: UITextView, shouldInteractWith URL: URL, in characterRange: NSRange, interaction: UITextItemInteraction) -> Bool {
    self.onUrlTap(URL)
    return false
  }

  // Apple marks this specific UITextViewDelegate overload unavailable on
  // visionOS (attachment-tap interaction isn't part of its restricted UIKit
  // text system) — everything else in this file is shared normally via
  // canImport(UIKit). Citation-attachment taps are simply not wired on
  // visionOS as a result.
  #if !os(visionOS)
  func textView(_ textView: UITextView, shouldInteractWith textAttachment: NSTextAttachment, in characterRange: NSRange) -> Bool {
    // Check if this is our custom citation attachment with pre-decoded data
    if let citationAttachment = textAttachment as? InlineCitationAttachment,
       let citationData = citationAttachment.citationData {
      self.onUrlTap(citationData.url)
      return false
    }

    return false
  }
  #endif

  func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
    // The host presents its own menu: hand it the selection and show nothing.
    // Without a controller there is nobody to hand it to, so the system menu
    // stays rather than leaving a selection with no menu at all.
    if textSelectionMenuStyle == .custom, let markdownController {
      // UIKit asks again for a selection it already asked about (a tap on it,
      // a handle drag that ends): the newer request takes over, quietly.
      selectionMenuRequest?.end()
      let request = makeSelectionMenuRequest(for: range)
      selectionMenuRequest = request
      markdownController.onSelectionMenuRequest(request)
      return UIMenu(children: [])
    }
    guard let textContextMenu else { return nil }
    return textContextMenu.buildUIMenu(
      textView: textView,
      selectedRange: range,
      suggestedActions: suggestedActions,
      markdownController: markdownController
    )
  }

  func textViewDidChangeSelection(_ textView: UITextView) {
    // The reader moved on from the selection the host's menu acts on. Also
    // fires as that selection itself lands, hence the range check.
    guard let request = selectionMenuRequest, textView.selectedRange != request.selectedRange else { return }
    selectionMenuRequest = nil
    // Already over when the host cleared it itself: nothing to tell.
    guard request.isCurrent else { return }
    request.end()
    markdownController?.onSelectionMenuEnd(request)
  }

  func textView(_ textView: UITextView, willPresentEditMenuWith animator: any UIEditMenuInteractionAnimating) {
    guard let textContextMenu, let markdownController else { return }
    let clampedRange = NSIntersectionRange(textView.selectedRange, NSRange(location: 0, length: textView.attributedText.length))
    let selectedText = textView.attributedText.attributedSubstring(from: clampedRange).string
    for group in textContextMenu.menuGroups {
      for item in group.items where item.id != TextSelectionConfig.selectMoreItemID {
        markdownController.onContextMenuAppear(id: item.id, selectedContent: selectedText)
      }
    }
  }
}

fileprivate extension NSMutableAttributedString {
  func setLineSpacing(_ lineSpacing: CGFloat) {
    let paragraphStyle = NSMutableParagraphStyle()
    paragraphStyle.lineSpacing = lineSpacing
    paragraphStyle.alignment = .natural
    addAttribute(.paragraphStyle, value: paragraphStyle, range: NSRange(location: 0, length: length))
  }
}

// MARK: - Highlight

extension ParagraphUIView {
  /// Shades `highlight`'s phrase if this paragraph contains it (and keeps it
  /// in view when asked); removes the previous shading either way.
  func setHighlight(_ highlight: MarkdownHighlight?) {
    guard highlight != highlightState.applied else { return }
    highlightState.clear(in: textStorage)
    highlightState.applied = highlight
    applyHighlight(follow: true)
  }

  fileprivate func applyHighlight(follow: Bool) {
    guard let highlight = highlightState.applied,
          let range = highlightState.apply(in: textStorage, color: UIColor(highlight.color)) else { return }
    if follow, highlight.keepsInView {
      // After this pass's layout, so the phrase's position is final.
      DispatchQueue.main.async { [weak self] in self?.bringIntoView(range) }
    }
  }

  private func bringIntoView(_ range: NSRange) {
    guard window != nil, highlightState.range == range,
          let scrollView = enclosingVerticalScrollView(),
          !scrollView.isTracking, !scrollView.isDecelerating,
          let start = position(from: beginningOfDocument, offset: range.location),
          let end = position(from: start, offset: range.length),
          let textRange = textRange(from: start, to: end) else { return }

    let lineRects = selectionRects(for: textRange).map(\.rect).filter { !$0.isEmpty && !$0.isNull }
    guard let first = lineRects.first else { return }
    let phrase = convert(lineRects.dropFirst().reduce(first) { $0.union($1) }, to: scrollView)

    let insets = scrollView.adjustedContentInset
    let visibleMinY = scrollView.contentOffset.y + insets.top
    let visibleHeight = scrollView.bounds.height - insets.top - insets.bottom
    guard visibleHeight > 0 else { return }

    if HighlightFollow.isComfortable(phraseMinY: phrase.minY, phraseMaxY: phrase.maxY,
                                     visibleMinY: visibleMinY, visibleHeight: visibleHeight) {
      HighlightFollow.didScroll(scrollView, to: scrollView.contentOffset.y)
      return
    }
    let isVisible = phrase.maxY > visibleMinY && phrase.minY < visibleMinY + visibleHeight
    guard HighlightFollow.shouldFollow(scrollView: scrollView, currentOffset: scrollView.contentOffset.y,
                                       phraseIsVisible: isVisible) else { return }

    let target = HighlightFollow.targetOffset(
      phraseTop: phrase.minY - insets.top, visibleHeight: visibleHeight,
      minOffset: -insets.top,
      maxOffset: scrollView.contentSize.height - scrollView.bounds.height + insets.bottom)
    HighlightFollow.didScroll(scrollView, to: target)
    scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: target),
                                animated: !UIAccessibility.isReduceMotionEnabled)
  }

  /// The nearest ancestor that scrolls vertically (skips horizontal strips
  /// such as a wide table, and this text view itself).
  private func enclosingVerticalScrollView() -> UIScrollView? {
    var view = superview
    while let current = view {
      if let scroll = current as? UIScrollView, !(scroll is UITextView),
         scroll.contentSize.height > scroll.bounds.height + 1 {
        return scroll
      }
      view = current.superview
    }
    return nil
  }
}
#endif
