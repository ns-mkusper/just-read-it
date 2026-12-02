# Intended reader behavior

This file records the intended behavior of the reader. An item here is not a
claim that the behavior is already implemented. Linked issues track the work.

## Reading and seeking

- By default, highlight the sentence that is being read. Give the current word
  a distinct color within that sentence.
- Keep the highlighted sentence and word in sync with the spoken audio. A tap
  on a word should seek playback to that word.
- Track synchronization and word seeking in [issue #12](https://github.com/ns-mkusper/just-read-it/issues/12).

## Stop

- On the first press of Stop, stop playback and return to the current block.
  Visually indicate the resulting reading position.
- On a second consecutive press of Stop, return to the beginning of the text.
  Show the same position in the audio and the text.
- Track this behavior in [issue #19](https://github.com/ns-mkusper/just-read-it/issues/19).
  The block boundary, visual treatment, and timing rules still need to be defined.

## Markdown read-aloud

- When reading Markdown, offer an option to skip its syntax but still read the
  meaningful text. Save the option so that it persists across app sessions.
- Track this feature in [issue #17](https://github.com/ns-mkusper/just-read-it/issues/17).
