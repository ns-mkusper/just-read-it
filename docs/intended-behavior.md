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
- Target at least 99% of word highlights and word seeks within 120 ms of the
  corresponding spoken word. Measure against the audio, rather than treating
  the app's own timing estimates as ground truth. Keep playback responsive.
- Do not use a highlight-timing or speed heuristic unless it is proven to work
  for every utterance of the voice and can be reused for other voices. Otherwise,
  use another method rather than estimated word positions.
- Track synchronization and word seeking in [issue #12](https://github.com/ns-mkusper/just-read-it/issues/12).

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

- When reading Markdown, offer an option to skip its syntax but still read the
  meaningful text. Save the option so that it persists across app sessions.
- Track this feature in [issue #17](https://github.com/ns-mkusper/just-read-it/issues/17).
