//
//  MarkdownHighlight.swift
//  SwiftStreamingMarkdown (makeness fork)
//
//  Marks one phrase in the rendered text — for example the sentence a voice is
//  reading — and can keep it in view inside the enclosing scroll view.
//
//  The phrase usually comes from another copy of the text (markdown stripped,
//  punctuation cleaned for a speech engine), so it is matched loosely: only
//  letters and digits count, case-insensitively. Each paragraph looks for the
//  phrase in its own text; the paragraph that contains it shades it.
//

import Foundation
import SwiftUI

public struct MarkdownHighlight: Equatable, Sendable {
  /// What to mark, as written anywhere (cleaned or not).
  public let phrase: String
  /// Shading drawn behind the phrase. Keep it light: the text stays on top.
  public let color: Color
  /// Scroll the enclosing scroll view so the phrase stays in view — unless the
  /// reader has scrolled away from it; following resumes when they scroll back.
  public let keepsInView: Bool

  /// The letters and digits of `phrase`, lowercased: what is searched for.
  let needle: [Character]

  public init(phrase: String, color: Color, keepsInView: Bool = true) {
    self.phrase = phrase
    self.color = color
    self.keepsInView = keepsInView
    self.needle = LooseTextMatch.fold(phrase).characters
  }

  public static func == (lhs: MarkdownHighlight, rhs: MarkdownHighlight) -> Bool {
    lhs.phrase == rhs.phrase && lhs.color == rhs.color && lhs.keepsInView == rhs.keepsInView
  }
}

extension EnvironmentValues {
  /// The phrase descendant Markdown views shade, if any.
  @Entry public var markdownHighlight: MarkdownHighlight?
}

extension View {
  /// Shades `highlight`'s phrase wherever it appears in the Markdown below.
  /// Pass nil to remove it.
  public func markdownHighlight(_ highlight: MarkdownHighlight?) -> some View {
    environment(\.markdownHighlight, highlight)
  }
}

/// Loose search: letters and digits only, lowercased.
enum LooseTextMatch {
  /// Shorter needles match too much by accident ("a", "ok").
  static let minimumNeedleLength = 3

  /// The folded characters of `text`, each with the UTF-16 offset and length
  /// it came from (so a match maps back to an NSRange of the original).
  static func fold(_ text: String) -> (characters: [Character], offsets: [Int], lengths: [Int]) {
    var characters: [Character] = []
    var offsets: [Int] = []
    var lengths: [Int] = []
    var utf16Offset = 0
    for character in text {
      let width = character.utf16.count
      if character.isLetter || character.isNumber {
        // One slot per character even when lowercasing expands (ẞ → ss).
        characters.append(String(character).lowercased().first ?? character)
        offsets.append(utf16Offset)
        lengths.append(width)
      }
      utf16Offset += width
    }
    return (characters, offsets, lengths)
  }

  /// The range of `text` covering the first loose occurrence of `needle`.
  static func range(of needle: [Character], in text: String) -> NSRange? {
    guard needle.count >= minimumNeedleLength else { return nil }
    let haystack = fold(text)
    let chars = haystack.characters
    guard chars.count >= needle.count else { return nil }
    let first = needle[0]
    for start in 0...(chars.count - needle.count) where chars[start] == first {
      var matched = true
      for offset in 1..<needle.count where chars[start + offset] != needle[offset] {
        matched = false
        break
      }
      if matched {
        let end = start + needle.count - 1
        let location = haystack.offsets[start]
        return NSRange(location: location, length: haystack.offsets[end] + haystack.lengths[end] - location)
      }
    }
    return nil
  }
}

/// Shared by the UIKit and AppKit paragraph views: what is shaded, and what
/// the shading covered up (inline code has a background of its own, put back
/// when the highlight moves on).
struct HighlightState {
  var applied: MarkdownHighlight?
  var range: NSRange?
  var coveredBackgrounds: [(NSRange, Any)] = []

  /// Puts back whatever the last shading replaced.
  mutating func clear(in storage: NSMutableAttributedString) {
    defer { range = nil; coveredBackgrounds = [] }
    guard let range, NSMaxRange(range) <= storage.length else { return }
    storage.removeAttribute(.backgroundColor, range: range)
    for (covered, value) in coveredBackgrounds where NSMaxRange(covered) <= storage.length {
      storage.addAttribute(.backgroundColor, value: value, range: covered)
    }
  }

  /// Shades the phrase in `storage` if it is there; returns its range.
  mutating func apply(in storage: NSMutableAttributedString, color: Any) -> NSRange? {
    guard let highlight = applied,
          let found = LooseTextMatch.range(of: highlight.needle, in: storage.string) else { return nil }
    storage.enumerateAttribute(.backgroundColor, in: found) { value, sub, _ in
      if let value { coveredBackgrounds.append((sub, value)) }
    }
    storage.addAttribute(.backgroundColor, value: color, range: found)
    range = found
    return found
  }
}

/// Where the follower last left each scroll view. If the scroll view is still
/// there, the reader has not moved it and following goes on; if it moved and
/// the phrase is out of sight, the reader is looking elsewhere — leave them.
@MainActor
enum HighlightFollow {
  /// Weak keys: a scroll view that goes away takes its entry with it.
  private static let lastOffsets = NSMapTable<AnyObject, NSNumber>.weakToStrongObjects()

  /// Whether to bring the phrase into view, given where it is.
  static func shouldFollow(scrollView: AnyObject, currentOffset: CGFloat, phraseIsVisible: Bool) -> Bool {
    if phraseIsVisible { return true }
    guard let last = lastOffsets.object(forKey: scrollView) else { return false }
    return abs(CGFloat(last.doubleValue) - currentOffset) < 2
  }

  static func didScroll(_ scrollView: AnyObject, to offset: CGFloat) {
    lastOffsets.setObject(NSNumber(value: Double(offset)), forKey: scrollView)
  }

  /// Where the phrase should sit: a quarter of the way down the visible area.
  static func targetOffset(phraseTop: CGFloat, visibleHeight: CGFloat, minOffset: CGFloat, maxOffset: CGFloat) -> CGFloat {
    min(max(phraseTop - visibleHeight * 0.25, minOffset), max(minOffset, maxOffset))
  }

  /// The comfortable band: below the top tenth, above the bottom third (where
  /// players, composers and toolbars float).
  static func isComfortable(phraseMinY: CGFloat, phraseMaxY: CGFloat, visibleMinY: CGFloat, visibleHeight: CGFloat) -> Bool {
    phraseMinY >= visibleMinY + visibleHeight * 0.1 && phraseMaxY <= visibleMinY + visibleHeight * 0.66
  }
}
