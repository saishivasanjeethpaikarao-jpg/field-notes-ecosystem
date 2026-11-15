//! Microphone capture for the laptop owner's own voice.
//!
//! Why this exists: meeting notes without the father's own voice are
//! incomplete - his voice goes INTO the meeting app, never through loopback
//! playback, so app-audio capture alone loses him. Mic is an INDEPENDENT
//! consent (CaptureScope::Microphone), default OFF, per meeting. The cpal
//! stream is created only inside a started session with mic consent - never
//! at app startup, so the OS mic-permission prompt and the mic itself are
//! only touched after an explicit user grant.
//!
//! Speaker-source honesty: mic audio is mixed INTO the mono meeting chunk
//! (with loopback ducking). After mixing, source separation is lost, so we
//! never claim speaker attribution beyond what the Worker's own diarization
//! returns; the session status records mic_live as a scope fact only.
//!
//! Static-reviewed only; never run. First verification is the next
//! authorized CI compile, then a runtime check with NON-private test audio.

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

/// Shared drain target: mono s16 samples at SAMPLE_RATE (after conversion).
pub struct MicDrain {
    pub samples: Arc<Mutex<VecDeque<i16>>>,
    stream: Option<cpal::Stream>,
    pub actual_rate: u32,
}

/// Start mic capture on the default input device. Mono conversion averages
/// channels; rate mismatch is handled by nearest-sample pick (speech-grade;
/// rubato upgrade is a marked refinement, matching the existing dependency).
pub fn start(target_rate: u32) -> Result<MicDrain, String> {
    let host = cpal::default_host();
    let device = host
        .default_input_device()
        .ok_or("no default input device (mic permission off or no mic)")?;

    let supported = device
        .supported_input_configs()
        .map_err(|e| format!("mic configs: {e}"))?
        .collect::<Vec<_>>();
    // Prefer 1ch s16 at the target rate; fall back to the closest config.
    let chosen = supported
        .iter()
        .find(|c| {
            c.channels() == 1
                && c.sample_format() == cpal::SampleFormat::I16
                && c.min_sample_rate().0 <= target_rate
                && c.max_sample_rate().0 >= target_rate
        })
        .or_else(|| supported.iter().find(|c| c.channels() == 1))
        .or_else(|| supported.first())
        .ok_or("mic exposes no input configs")?;
    let actual_rate = target_rate
        .max(chosen.min_sample_rate().0)
        .min(chosen.max_sample_rate().0);
    let config = chosen.with_sample_rate(cpal::SampleRate(actual_rate));
    let stream_config: cpal::StreamConfig = config.clone().into();
    let channels = stream_config.channels as usize;
    let format = config.sample_format();

    let samples: Arc<Mutex<VecDeque<i16>>> = Arc::new(Mutex::new(VecDeque::new()));
    let sink = samples.clone();
    let push = move |frame: &[i16]| {
        if let Ok(mut q) = sink.lock() {
            // Bound the queue: a stalled consumer must not grow memory
            // without limit. 30s of speech at 16kHz mono.
            const MAX: usize = 16_000 * 30;
            if q.len() + frame.len() > MAX {
                let drop_n = (q.len() + frame.len()) - MAX;
                let n = drop_n.min(q.len());
                q.drain(..n);
            }
            q.extend(frame.iter().copied());
        }
    };

    let err_fn = |e| log::error!("mic stream error: {e}");
    let stream = match format {
        cpal::SampleFormat::I16 => device.build_input_stream(
            &stream_config,
            move |data: &[i16], _| {
                let mono: Vec<i16> = data
                    .chunks(channels.max(1))
                    .map(|f| {
                        (f.iter().map(|&v| v as i32).sum::<i32>() / f.len() as i32) as i16
                    })
                    .collect();
                push(&mono);
            },
            err_fn,
            None,
        ),
        cpal::SampleFormat::F32 => device.build_input_stream(
            &stream_config,
            move |data: &[f32], _| {
                let mono: Vec<i16> = data
                    .chunks(channels.max(1))
                    .map(|f| {
                        let v = f.iter().sum::<f32>() / f.len() as f32;
                        (v.clamp(-1.0, 1.0) * i16::MAX as f32) as i16
                    })
                    .collect();
                push(&mono);
            },
            err_fn,
            None,
        ),
        other => return Err(format!("unsupported mic sample format: {other:?}")),
    }
    .map_err(|e| format!("mic stream build failed: {e}"))?;

    stream.play().map_err(|e| format!("mic stream start failed: {e}"))?;

    Ok(MicDrain {
        samples,
        stream: Some(stream),
        actual_rate,
    })
}

impl MicDrain {
    /// Take up to n samples; short if the mic callback is behind.
    pub fn take(&self, n: usize) -> Vec<i16> {
        let mut out = Vec::with_capacity(n);
        if let Ok(mut q) = self.samples.lock() {
            let k = n.min(q.len());
            out.extend(q.drain(..k));
        }
        out
    }

    /// Stop capture and release the mic (stream dropped = OS indicator off).
    pub fn stop(mut self) {
        if let Some(s) = self.stream.take() {
            drop(s);
        }
        self.samples.lock().map(|mut q| q.clear()).ok();
    }
}
