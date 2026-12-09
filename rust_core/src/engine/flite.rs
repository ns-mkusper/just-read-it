use std::ffi::{c_char, c_void, CString};
use std::ptr;
use std::sync::Once;

use parking_lot::Mutex;

use super::{AudioFrame, TTSEngine};
use crate::api::WordTiming;

#[repr(C)]
struct CstWave {
    _type: *const c_char,
    sample_rate: i32,
    num_samples: i32,
    num_channels: i32,
    samples: *mut i16,
}

#[repr(C)]
struct CstVoice {
    _private: [u8; 0],
}
#[repr(C)]
struct CstUtterance {
    _private: [u8; 0],
}

extern "C" {
    fn flite_init() -> i32;
    fn register_cmu_us_kal(voxdir: *const c_char) -> *mut CstVoice;
    fn unregister_cmu_us_kal(voice: *mut CstVoice);
    fn flite_synth_text(text: *const c_char, voice: *mut CstVoice) -> *mut CstUtterance;
    fn utt_wave(utterance: *mut CstUtterance) -> *mut CstWave;
    fn delete_utterance(utterance: *mut CstUtterance);
    fn jri_flite_token_timings(
        utterance: *mut CstUtterance,
        text: *const c_char,
        emit: extern "C" fn(*mut c_void, usize, usize, f32, f32),
        context: *mut c_void,
    ) -> i32;
    #[cfg(test)]
    fn flite_text_to_wave(text: *const c_char, voice: *mut CstVoice) -> *mut CstWave;
    #[cfg(test)]
    fn delete_wave(wave: *mut CstWave);
}

// Flite's KAL voice and regex state are process-global.
static FLITE_LOCK: Mutex<()> = Mutex::new(());
static FLITE_INIT: Once = Once::new();

struct Voice(*mut CstVoice);
impl Drop for Voice {
    fn drop(&mut self) {
        unsafe { unregister_cmu_us_kal(self.0) }
    }
}
struct Utterance(*mut CstUtterance);
impl Drop for Utterance {
    fn drop(&mut self) {
        unsafe { delete_utterance(self.0) }
    }
}

#[derive(Debug)]
struct RawTiming {
    start: usize,
    end: usize,
    start_seconds: f32,
    end_seconds: f32,
}

extern "C" fn collect_timing(
    context: *mut c_void,
    start: usize,
    end: usize,
    start_seconds: f32,
    end_seconds: f32,
) {
    // The callback is synchronous and context points to the Vec owned by synthesize.
    unsafe { &mut *(context as *mut Vec<RawTiming>) }.push(RawTiming {
        start,
        end,
        start_seconds,
        end_seconds,
    });
}

fn validated_timings(
    text: &str,
    raw: Vec<RawTiming>,
    sample_count: usize,
    sample_rate: u32,
) -> Vec<WordTiming> {
    let duration_micros = (sample_count as u64).saturating_mul(1_000_000) / u64::from(sample_rate);
    let mut timings = Vec::new();
    for timing in raw {
        let Some(prefix) = text.get(..timing.start) else {
            continue;
        };
        let Some(through_token) = text.get(..timing.end) else {
            continue;
        };
        if timing.start >= timing.end
            || !timing.start_seconds.is_finite()
            || !timing.end_seconds.is_finite()
            || timing.start_seconds < 0.0
            || timing.end_seconds <= timing.start_seconds
        {
            continue;
        }
        let start_micros = (f64::from(timing.start_seconds) * 1_000_000.0).round() as u64;
        let end_micros = (f64::from(timing.end_seconds) * 1_000_000.0).round() as u64;
        let Ok(text_start) = u32::try_from(prefix.encode_utf16().count()) else {
            continue;
        };
        let Ok(text_end) = u32::try_from(through_token.encode_utf16().count()) else {
            continue;
        };
        if end_micros > duration_micros || start_micros >= end_micros {
            continue;
        }
        if let Some(previous) = timings.last() {
            let previous: &WordTiming = previous;
            if text_start < previous.text_end || start_micros < previous.end_micros {
                continue;
            }
        }
        timings.push(WordTiming {
            text_start,
            text_end,
            start_micros,
            end_micros,
        });
    }
    timings
}

pub struct FliteEngine {}
impl FliteEngine {
    pub const fn new() -> Self {
        Self {}
    }
}
impl Default for FliteEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl TTSEngine for FliteEngine {
    fn synthesize(&self, text: &str) -> Result<Vec<AudioFrame>, String> {
        let c_text = CString::new(text)
            .map_err(|_| "Flite text contains an interior NUL byte".to_string())?;
        let _guard = FLITE_LOCK.lock();
        FLITE_INIT.call_once(|| unsafe {
            flite_init();
        });
        unsafe {
            let voice = register_cmu_us_kal(ptr::null());
            if voice.is_null() {
                return Err("Failed to register embedded Flite cmu_us_kal voice".to_string());
            }
            let voice = Voice(voice);
            let utterance = flite_synth_text(c_text.as_ptr(), voice.0);
            if utterance.is_null() {
                return Err("Embedded Flite returned no audio".to_string());
            }
            let utterance = Utterance(utterance);
            let wave = utt_wave(utterance.0);
            if wave.is_null()
                || (*wave).sample_rate <= 0
                || (*wave).num_samples <= 0
                || (*wave).num_channels <= 0
                || (*wave).samples.is_null()
            {
                return Err("Embedded Flite produced empty audio".to_string());
            }
            let sample_rate = (*wave).sample_rate as u32;
            let sample_count = (*wave).num_samples as usize;
            let channels = (*wave).num_channels as usize;
            let raw_samples = std::slice::from_raw_parts((*wave).samples, sample_count * channels);
            let samples = if channels == 1 {
                raw_samples.to_vec()
            } else {
                raw_samples
                    .chunks(channels)
                    .map(|frame| {
                        let sample = frame.iter().map(|sample| *sample as i32).sum::<i32>()
                            / channels as i32;
                        sample.clamp(i16::MIN as i32, i16::MAX as i32) as i16
                    })
                    .collect()
            };
            let mut raw_timings = Vec::new();
            let valid = jri_flite_token_timings(
                utterance.0,
                c_text.as_ptr(),
                collect_timing,
                &mut raw_timings as *mut _ as *mut c_void,
            );
            let word_timings = if valid != 0 {
                validated_timings(text, raw_timings, sample_count, sample_rate)
            } else {
                Vec::new()
            };
            Ok(vec![AudioFrame {
                samples,
                sample_rate,
                associated_text_idx: 0,
                word_timings,
            }])
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn legacy_samples(text: &str) -> (u32, Vec<i16>) {
        let _guard = FLITE_LOCK.lock();
        FLITE_INIT.call_once(|| unsafe {
            flite_init();
        });
        let input = CString::new(text).unwrap();
        unsafe {
            let voice = Voice(register_cmu_us_kal(ptr::null()));
            assert!(!voice.0.is_null());
            let wave = flite_text_to_wave(input.as_ptr(), voice.0);
            assert!(!wave.is_null());
            let sample_rate = (*wave).sample_rate as u32;
            assert_eq!((*wave).num_channels, 1);
            let samples =
                std::slice::from_raw_parts((*wave).samples, (*wave).num_samples as usize).to_vec();
            delete_wave(wave);
            (sample_rate, samples)
        }
    }

    #[test]
    fn bundled_flite_preserves_pcm_and_exposes_nonuniform_timings() {
        for text in [
            "Hello, world! 123 cats.",
            "A long unbelievable elephant.",
            "Repeated repeated words.",
        ] {
            let expected = legacy_samples(text);
            let frame = FliteEngine::new().synthesize(text).unwrap().remove(0);
            assert_eq!(
                (frame.sample_rate, &frame.samples),
                (expected.0, &expected.1)
            );
            assert!(!frame.word_timings.is_empty());
            let utf16: Vec<u16> = text.encode_utf16().collect();
            let tokens: Vec<_> = frame
                .word_timings
                .iter()
                .map(|timing| {
                    assert!(timing.start_micros < timing.end_micros);
                    assert!(
                        timing.end_micros
                            <= frame.samples.len() as u64 * 1_000_000
                                / u64::from(frame.sample_rate)
                    );
                    String::from_utf16(&utf16[timing.text_start as usize..timing.text_end as usize])
                        .unwrap()
                })
                .collect();
            if text.starts_with("Hello") {
                assert_eq!(tokens, ["Hello", "world", "123", "cats"]);
            }
            if text.starts_with("A long") {
                assert_eq!(tokens, ["A", "long", "unbelievable", "elephant"]);
                let cues = &frame.word_timings;
                assert!(
                    cues[2].end_micros - cues[2].start_micros
                        > cues[0].end_micros - cues[0].start_micros
                );
                assert!(cues[0].start_micros > 0);
            }
        }
    }

    #[test]
    fn bundled_flite_maps_exact_input_offsets() {
        let text = "  (Hello,) 123.\nHello";
        let frame = FliteEngine::new().synthesize(text).unwrap().remove(0);
        let utf16: Vec<_> = text.encode_utf16().collect();
        let spans: Vec<_> = frame
            .word_timings
            .iter()
            .map(|cue| {
                (
                    cue.text_start,
                    cue.text_end,
                    String::from_utf16(&utf16[cue.text_start as usize..cue.text_end as usize])
                        .unwrap(),
                )
            })
            .collect();
        assert_eq!(
            spans,
            [
                (3, 8, "Hello".to_string()),
                (11, 14, "123".to_string()),
                (16, 21, "Hello".to_string())
            ]
        );
    }

    #[test]
    fn bundled_flite_keeps_utf16_offsets_after_supplementary_characters() {
        let text = "  😀 hello";
        let frame = FliteEngine::new().synthesize(text).unwrap().remove(0);
        let hello = frame.word_timings.iter().find(|cue| cue.text_start == 5);
        assert_eq!(hello.map(|cue| cue.text_end), Some(10));
    }

    #[test]
    fn utf16_conversion_and_invalid_ranges_are_safe() {
        let raw = vec![
            RawTiming {
                start: 0,
                end: 1,
                start_seconds: 0.0,
                end_seconds: 0.1,
            },
            RawTiming {
                start: 3,
                end: 5,
                start_seconds: 0.1,
                end_seconds: 0.2,
            }, // mid-codepoint
            RawTiming {
                start: 7,
                end: 11,
                start_seconds: 0.2,
                end_seconds: 0.3,
            },
        ];
        let cues = validated_timings("A 🙂 word", raw, 8000, 8000);
        assert_eq!(cues.len(), 2);
        assert_eq!((cues[1].text_start, cues[1].text_end), (5, 9));
    }

    #[test]
    fn mismatched_token_replay_is_rejected() {
        let _guard = FLITE_LOCK.lock();
        FLITE_INIT.call_once(|| unsafe {
            flite_init();
        });
        unsafe {
            let voice = Voice(register_cmu_us_kal(ptr::null()));
            assert!(!voice.0.is_null());
            let input = CString::new("one two").unwrap();
            let other = CString::new("one three").unwrap();
            let utterance = Utterance(flite_synth_text(input.as_ptr(), voice.0));
            assert!(!utterance.0.is_null());
            let mut collected: Vec<RawTiming> = Vec::new();
            let valid = jri_flite_token_timings(
                utterance.0,
                other.as_ptr(),
                collect_timing,
                &mut collected as *mut _ as *mut c_void,
            );
            assert_eq!(valid, 0);
            assert!(!collected.is_empty()); // Production discards all of it on mismatch.
        }
    }

    #[test]
    fn flite_calls_are_safe_under_concurrent_synthesis() {
        let handles: Vec<_> = (0..4)
            .map(|_| {
                std::thread::spawn(|| {
                    FliteEngine::new()
                        .synthesize("One two three.")
                        .unwrap()
                        .remove(0)
                })
            })
            .collect();
        let frames: Vec<_> = handles
            .into_iter()
            .map(|handle| handle.join().unwrap())
            .collect();
        for frame in &frames[1..] {
            assert_eq!(frame.samples, frames[0].samples);
            assert_eq!(frame.word_timings, frames[0].word_timings);
        }
    }
}
