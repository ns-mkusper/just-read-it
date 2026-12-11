# Intended reader behavior

This file records the intended behavior of the reader. An item here is not a
claim that the behavior is already implemented. Linked issues track the work.

## Reading and seeking

- By default, highlight the sentence that is being read. Give the current word
  a distinctly contrasting highlight within that sentence, with readable text.
- Automatically scroll to keep the current spoken position visible as playback
  moves through the text, including when the sentence changes.
- Track visual contrast and automatic scrolling in [issue #20](https://github.com/ns-mkusper/just-read-it/issues/20).
- Keep the highlighted sentence and word in sync with the spoken audio. A tap
  on a word should seek playback to that word.
- Target at least 99% of word highlights and word seeks between 30 ms early and
  50 ms late relative to the acoustic word onset, with median absolute error
  below 20 ms. Report results separately at 1.0× and 1.5× for the Pixel 9a
  speaker and Bluetooth headphones. Measure Android multi-word marker spans
  against the first spoken word's onset.
- Measure against the audio, rather than treating the app's own timing estimates
  as ground truth. Report the reference method's uncertainty and keep playback
  responsive.
- Do not infer or interpolate word timings for Flite. Use only starts from its
  synthesized utterance. Highlight the last reported word whose start is at or
  before the audio position, and hold it until the next reported start, Stop,
  or a seek. Never invent a start for a word with no timing.
- Read the player's position on each display frame. A late or missing sample
  does not clear the highlight or advance it by an estimated amount.
- If an Android voice supplies one timing marker for several words, highlight
  the entire reported range while keeping the sentence highlight. Do not split
  or re-synthesize the speech, or invent timing inside the range.
- Follow the actual presented-audio playback clock, including Bluetooth output,
  without applying a guessed delay. Verify synchronization on the Pixel 9a and
  its Bluetooth headphones, as well as against the actual synthesized audio.
- Track synchronization and word seeking in [issue #12](https://github.com/ns-mkusper/just-read-it/issues/12).

## Reported bugs and open verification

- On a Pixel 9a with Bluetooth headphones at 1.5×, Flite highlighting lagged
  behind speech. The Android default voice lagged even more. The requested
  timing target has not yet been verified on the Pixel speaker or headphones.
- A stale or unavailable playback position has cleared the word highlight
  temporarily during emulator tests. The in-progress fix must retain the last
  highlight and pass the Flite tests without relaxing their timing checks.
- In the in-progress implementation, managed word highlights are unavailable
  on iOS and other platforms without the native position snapshot.
- In the in-progress Markdown implementation, Piper does not provide word
  markers for formatted content, so exact word highlighting and seeking are
  unavailable for that voice. Unsupported platform WAV formats fail rather than
  omit required pauses.
- Removing formatting can leave literal characters, such as paired asterisks,
  that formatted playback later interprets as Markdown. The action must not
  change the saved reading setting; this ambiguity still needs a solution.
- Stop, visual contrast, automatic scrolling, and Markdown behavior are tracked
  by the issues linked below. An issue remains open until its behavior is
  verified, not merely implemented.

## Player screen

- Show no title on the player screen.
- Place a draggable seek bar above the controls. Its thumb marks the current
  word; releasing it seeks to that word. Do not show a “Word N of M” label.
- Show only Play/Pause, Stop and a settings toggle by default. Speed and pitch
  appear only after the toggle expands the bottom panel.

## Stop

- On the first press of Stop, stop playback and return to the start of the
  current audio block. Visually indicate the resulting reading position. A block
  is a queued audio chunk; a single audio file is one block.
- On a second consecutive press of Stop, return to the beginning of the text.
  Show the same position in the audio and the text. When Play is pressed next,
  audio must begin at the start of the text, not at the previous block.
- A consecutive press means another Stop before Play or a word seek, with no
  time limit. Track this behavior in [issue #19](https://github.com/ns-mkusper/just-read-it/issues/19).

## Markdown read-aloud

- Parse Markdown into a document structure and map every spoken span to the
  displayed text. Preserve sentence and word highlights and tap-to-seek; the
  same acoustic timing target applies to Markdown.
- Persist a setting named “Formatting”, shown as a one-tap switch, with “Read as formatted” as the default
  and “Read literally” for the existing behavior. Put it in the editor's
  hamburger menu, not under the text box. The one setting covers any pasted
  formatting the reader recognizes; Markdown is the only one today. In formatted mode, display
  styled headings and emphasis without syntax markers.
- Speak headings without `#`. Make each heading a block, with roughly 600 ms
  of silence before it (longer for H1 and H2) and 300 ms after it. Insert
  silence into the audio rather than estimating its timing or changing voice.
- Read emphasized, bold and struck-through text without their markers. Read
  links as their text without the URL; read bare URLs as “link to <domain>”.
  Read images as “Image: <alt text>”, or skip them when alt text is empty.
- Drop unordered-list markers but speak ordered-list numbers. Treat each list
  item as a sentence with a short pause. Read blockquotes without `>` and
  inline code without its markers.
- Read a fenced code block as “Code block, skipped”, while displaying the
  contents. A tap inside the block seeks to the next readable block.
- Read tables row by row as “<header>: <cell>” pairs, pausing between rows.
  A horizontal rule adds only a pause. Remove HTML tags and footnote references,
  and unescape backslash escapes.
- When pasted text has at least two distinct Markdown signals, show “Markdown
  detected” with “Remove formatting” and Undo. Removal converts the text to
  plain text without changing the saved reading setting. A single asterisk or
  hyphen is not enough to trigger the banner.
- Track this feature in [issue #17](https://github.com/ns-mkusper/just-read-it/issues/17).
