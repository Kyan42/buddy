# What changed in how Buddy explains, and what was put back

On 2026-12-10 an update made Buddy's explanations worse, so everything in it that affected explaining or drawing was taken out the same day. This is the record, for trying any of it again later.

- The version that explained well: `daa52ba`
- The version that explained worse: `94095cd` (see it with `git show 94095cd:leanring-buddy/CompanionManager.swift`)

## Put back to how it was

| What the update did | What we saw | Now |
|---|---|---|
| Told Buddy to always write code in a self-typing editor on the board, one line at a time, "never words in text()" | Nearly every answer became lines of code with a label beside each, instead of simple pictures | Removed, editor included. The drawing instructions are the old ones, word for word |
| Sent Buddy its own list of repeated complaints with every question | "Restart?" was logged as "didn't understand", and that advice went into the next answers | No longer sent |
| Had Buddy write down feedback in the middle of a reply | Replies started by analyzing the complaint | The tag now goes at the very end of a reply |
| After an interruption, had Buddy go back and finish what it was saying | Part of the same update; not seen as a cause by itself | Off by default. "Pick up after I cut in" in the panel turns it on |
| Told Buddy about earlier boards it could reopen | Part of the same update; not seen as a cause by itself | Not mentioned to Buddy. The arrows on the board still work |
| Put instructions for teaching from project files in every conversation | Part of the same update; not seen as a cause by itself | Only sent while a project is on |
| Told Buddy to keep hands-free answers short | Part of the same update; not seen as a cause by itself | Removed. Hands-free answers follow the normal instructions |

Several of these changed at once, so we can't say for certain which one did the most harm. The code editor is the likeliest, because it shows in almost every answer.

## Kept, because it isn't about explaining

- Hands-free conversation, and going quiet with no reply when told to stop
- Projects, and the feedback list (as a record only)
- The arrows for flipping between boards
- Remembering more of the conversation: 30 exchanges instead of 10 carried over each time Claude's process restarts, including replies that were cut off

## If we try any of it again

Change one thing at a time, ask the same few questions before and after, and keep the old version if it isn't clearly better.
