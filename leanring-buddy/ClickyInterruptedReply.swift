//
//  ClickyInterruptedReply.swift
//  leanring-buddy
//
//  When the user cuts a reply off, works out which part of it they never heard
//  or saw, so Buddy can pick up there. Tested by tools/interrupted_reply_test.swift.
//

import Foundation

nonisolated enum ClickyInterruptedReply {
    /// More than this is not worth sending back.
    private static let maximumCharacters = 5000

    /// The rest of the reply after the last sentence the user heard, with its
    /// board tags in place, plus any drawing from before it that was never
    /// reached. Nil when nothing worth mentioning is left. Marks on the screen
    /// are not part of it: they belong to a screenshot that is old by now.
    static func partNotReached(
        replyText: String,
        sentencesHeard: [String],
        boardMarks: [(characterOffset: Int, rawTagText: String, wasReached: Bool)]
    ) -> String? {
        var endOfPartHeard = replyText.startIndex
        for sentenceHeard in sentencesHeard {
            if let sentenceRange = replyText.range(of: sentenceHeard, range: endOfPartHeard..<replyText.endIndex) {
                endOfPartHeard = sentenceRange.upperBound
            }
        }
        var characterOffset = replyText.distance(from: replyText.startIndex, to: endOfPartHeard)
        var partNotReached = ""
        for boardMark in boardMarks where !boardMark.wasReached {
            if boardMark.characterOffset > characterOffset {
                partNotReached += replyText.dropFirst(characterOffset).prefix(boardMark.characterOffset - characterOffset)
                characterOffset = boardMark.characterOffset
            }
            partNotReached += boardMark.rawTagText
        }
        partNotReached += replyText.dropFirst(characterOffset)
        let trimmedPart = partNotReached.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedPart.count < 15 ? nil : String(trimmedPart.prefix(maximumCharacters))
    }
}
