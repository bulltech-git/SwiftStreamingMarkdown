//
//  MarkdownHighlightTests.swift
//  SwiftStreamingMarkdown (makeness fork)
//
//  What is covered: `.markdownHighlight` — the phrase a host wants marked
//  (e.g. the sentence a voice is reading) is found in a paragraph's rendered
//  text even though the host's copy was cleaned differently, and shading it
//  never loses an existing background (inline code keeps its own).
//
//  Rules:
//  • matching ignores everything but letters and digits, and case;
//  • the range returned covers the original characters (UTF-16), emoji and
//    accents included;
//  • too-short phrases never match (they would match by accident);
//  • clearing the shading puts back the backgrounds it covered.
//
//  Pure string work: runs with `swift test` on macOS, no snapshots.
//

import Foundation
@testable import SwiftStreamingMarkdown
import XCTest

final class MarkdownHighlightTests: XCTestCase {

  /// The phrase comes from speech-cleaned text (no punctuation, no markdown):
  /// it must still land on the rendered words.
  func testLooseMatchIgnoresPunctuationAndCase() {
    let rendered = "Those molecules scatter short waves, like blue and violet."
    let needle = MarkdownHighlight(phrase: "those molecules scatter short waves", color: .yellow).needle
    let range = LooseTextMatch.range(of: needle, in: rendered)
    XCTAssertEqual(range.map { (rendered as NSString).substring(with: $0) }, "Those molecules scatter short waves")
  }

  /// Offsets are UTF-16: an emoji before the phrase must not shift the range.
  func testRangeIsCorrectAfterEmojiAndAccents() {
    let rendered = "🎉 Café crème, très bien!"
    let needle = MarkdownHighlight(phrase: "Café crème", color: .yellow).needle
    let range = LooseTextMatch.range(of: needle, in: rendered)
    XCTAssertEqual(range.map { (rendered as NSString).substring(with: $0) }, "Café crème")
  }

  /// "a", "ok": too short to place — no highlight rather than a wrong one.
  func testTooShortPhraseNeverMatches() {
    let needle = MarkdownHighlight(phrase: "ok", color: .yellow).needle
    XCTAssertNil(LooseTextMatch.range(of: needle, in: "ok, that works"))
  }

  func testAbsentPhraseDoesNotMatch() {
    let needle = MarkdownHighlight(phrase: "not in this paragraph", color: .yellow).needle
    XCTAssertNil(LooseTextMatch.range(of: needle, in: "Something else entirely."))
  }

  /// Inline code has its own background: shading over it and clearing again
  /// must give it back.
  func testClearingRestoresCoveredBackgrounds() {
    let storage = NSMutableAttributedString(string: "Run the swift build command now")
    let codeRange = (storage.string as NSString).range(of: "swift build")
    storage.addAttribute(.backgroundColor, value: "code-bg", range: codeRange)

    var state = HighlightState()
    state.applied = MarkdownHighlight(phrase: "the swift build command", color: .yellow)
    let shaded = state.apply(in: storage, color: "highlight")
    XCTAssertNotNil(shaded)
    XCTAssertEqual(storage.attribute(.backgroundColor, at: codeRange.location, effectiveRange: nil) as? String, "highlight")

    state.clear(in: storage)
    XCTAssertEqual(storage.attribute(.backgroundColor, at: codeRange.location, effectiveRange: nil) as? String, "code-bg")
    XCTAssertNil(storage.attribute(.backgroundColor, at: 0, effectiveRange: nil))
  }

  /// The follower stays out of the way once the reader scrolled elsewhere,
  /// and comes back when the phrase is visible again.
  @MainActor
  func testFollowStopsWhenTheReaderScrolledAway() {
    let scrollView = NSObject()
    // Never followed yet, phrase off screen: leave it (the reader is elsewhere).
    XCTAssertFalse(HighlightFollow.shouldFollow(scrollView: scrollView, currentOffset: 0, phraseIsVisible: false))
    HighlightFollow.didScroll(scrollView, to: 300)
    // Untouched since our scroll: keep following.
    XCTAssertTrue(HighlightFollow.shouldFollow(scrollView: scrollView, currentOffset: 300, phraseIsVisible: false))
    // The reader moved away: stop.
    XCTAssertFalse(HighlightFollow.shouldFollow(scrollView: scrollView, currentOffset: 1200, phraseIsVisible: false))
    // They scrolled back to it: follow again.
    XCTAssertTrue(HighlightFollow.shouldFollow(scrollView: scrollView, currentOffset: 1200, phraseIsVisible: true))
  }
}
