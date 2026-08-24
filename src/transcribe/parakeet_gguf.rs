//! Parakeet Unified GGUF backend powered by transcribe.cpp.
//!
//! This backend keeps Voxtype's public Parakeet configuration and daemon
//! lifecycle while replacing ONNX inference with a quantized GGUF runtime.

use std::path::PathBuf;

use tokio::sync::{mpsc, oneshot};

use transcribe_cpp::{
    CommitPolicy, Model, ParakeetBufferedStreamOptions, RunOptions, StreamExtension, StreamOptions,
};

use super::{StreamHandle, StreamingEvent, StreamingTranscriber, Transcriber};
use crate::config::{Config, ParakeetConfig};
use crate::error::TranscribeError;

#[derive(Debug)]
pub struct GgufParakeetTranscriber {
    model: Model,
    streaming: bool,
    stream_options: StreamOptions,
}

impl GgufParakeetTranscriber {
    pub fn new(config: &ParakeetConfig) -> Result<Self, TranscribeError> {
        let model_path = resolve_model_path(&config.model);
        if !model_path.is_file() {
            return Err(TranscribeError::ModelNotFound(format!(
                "Parakeet GGUF model '{}' was not found at {}",
                config.model,
                model_path.display()
            )));
        }

        transcribe_cpp::init_logging();
        let model = Model::load(&model_path).map_err(|error| {
            TranscribeError::InitFailed(format!(
                "failed to load Parakeet GGUF model {}: {error}",
                model_path.display()
            ))
        })?;

        let capabilities = model.capabilities();
        if config.streaming && !capabilities.supports_streaming {
            return Err(TranscribeError::ConfigError(format!(
                "GGUF model '{}' does not support streaming",
                config.model
            )));
        }

        let stream_options = StreamOptions {
            commit_policy: CommitPolicy::Auto,
            stable_prefix_agreement_n: 0,
            family: Some(StreamExtension::ParakeetBuffered(
                ParakeetBufferedStreamOptions {
                    left_ms: Some(seconds_to_ms(config.streaming_left_context_secs)?),
                    chunk_ms: Some(seconds_to_ms(config.streaming_chunk_secs)?),
                    right_ms: Some(seconds_to_ms(config.streaming_right_context_secs)?),
                },
            )),
        };

        tracing::info!(
            path = %model_path.display(),
            streaming = config.streaming,
            "Loaded Parakeet Unified GGUF model"
        );

        Ok(Self {
            model,
            streaming: config.streaming,
            stream_options,
        })
    }
}

impl Transcriber for GgufParakeetTranscriber {
    fn transcribe(&self, samples: &[f32]) -> Result<String, TranscribeError> {
        if samples.is_empty() {
            return Err(TranscribeError::AudioFormat("Empty audio buffer".into()));
        }

        let mut session = self
            .model
            .session()
            .map_err(|error| TranscribeError::InitFailed(error.to_string()))?;
        let transcript = session
            .run(samples, &RunOptions::default())
            .map_err(|error| {
                TranscribeError::InferenceFailed(format!(
                    "transcribe.cpp inference failed: {error}"
                ))
            })?;
        Ok(transcript.text.trim().to_string())
    }

    fn as_streaming(&self) -> Option<&dyn StreamingTranscriber> {
        self.streaming.then_some(self)
    }
}

impl StreamingTranscriber for GgufParakeetTranscriber {
    fn start_stream(
        &self,
        mut samples_rx: mpsc::Receiver<Vec<f32>>,
    ) -> Result<StreamHandle, TranscribeError> {
        if !self.streaming {
            return Err(TranscribeError::ConfigError(
                "Parakeet GGUF streaming is disabled".into(),
            ));
        }

        let model = self.model.clone();
        let stream_options = self.stream_options.clone();
        let (events_tx, events_rx) = mpsc::channel(64);
        let (cancel_tx, mut cancel_rx) = oneshot::channel();

        let worker = tokio::task::spawn_blocking(move || -> Result<(), TranscribeError> {
            let runtime = tokio::runtime::Handle::current();
            let mut session = model
                .session()
                .map_err(|error| TranscribeError::InitFailed(error.to_string()))?;
            let mut stream = session
                .stream(&RunOptions::default(), &stream_options)
                .map_err(|error| {
                    TranscribeError::InitFailed(format!(
                        "failed to start Parakeet GGUF stream: {error}"
                    ))
                })?;

            let segment_id = 0;
            let mut last_display = String::new();
            let mut cancelled = false;

            loop {
                match cancel_rx.try_recv() {
                    Ok(()) | Err(oneshot::error::TryRecvError::Closed) => {
                        cancelled = true;
                        break;
                    }
                    Err(oneshot::error::TryRecvError::Empty) => {}
                }

                let Some(chunk) = runtime.block_on(samples_rx.recv()) else {
                    break;
                };
                if chunk.is_empty() {
                    continue;
                }

                if let Err(error) = stream.feed(&chunk) {
                    let error = TranscribeError::InferenceFailed(format!(
                        "Parakeet GGUF streaming inference failed: {error}"
                    ));
                    let _ = runtime.block_on(events_tx.send(StreamingEvent::Error(error)));
                    let _ = runtime.block_on(events_tx.send(StreamingEvent::Ended));
                    return Ok(());
                }

                let display = stream.text().display().trim().to_string();
                if !display.is_empty() && display != last_display {
                    last_display.clone_from(&display);
                    let _ = runtime.block_on(events_tx.send(StreamingEvent::Partial {
                        text: display,
                        segment_id,
                    }));
                }
            }

            if !cancelled {
                if let Err(error) = stream.finalize() {
                    let error = TranscribeError::InferenceFailed(format!(
                        "failed to finalize Parakeet GGUF stream: {error}"
                    ));
                    let _ = runtime.block_on(events_tx.send(StreamingEvent::Error(error)));
                } else {
                    let final_text = stream.text().full.trim().to_string();
                    if !final_text.is_empty() {
                        let _ = runtime.block_on(events_tx.send(StreamingEvent::Final {
                            text: final_text,
                            segment_id,
                        }));
                    }
                }
            }

            let _ = runtime.block_on(events_tx.send(StreamingEvent::Ended));
            Ok(())
        });

        let task = tokio::spawn(async move {
            worker.await.map_err(|error| {
                TranscribeError::InferenceFailed(format!(
                    "Parakeet GGUF streaming worker panicked: {error}"
                ))
            })?
        });

        Ok(StreamHandle {
            events: events_rx,
            cancel: cancel_tx,
            task,
        })
    }
}

fn resolve_model_path(model: &str) -> PathBuf {
    let configured = PathBuf::from(model);
    if configured.is_absolute() || configured.exists() {
        configured
    } else {
        Config::models_dir().join(configured)
    }
}

fn seconds_to_ms(seconds: f32) -> Result<i32, TranscribeError> {
    if !seconds.is_finite() || seconds <= 0.0 {
        return Err(TranscribeError::ConfigError(format!(
            "streaming context must be a positive finite number, got {seconds}"
        )));
    }
    let millis = (seconds * 1000.0).round();
    if millis > i32::MAX as f32 {
        return Err(TranscribeError::ConfigError(format!(
            "streaming context is too large: {seconds}s"
        )));
    }
    Ok(millis as i32)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_names_resolve_below_the_standard_models_directory() {
        assert_eq!(
            resolve_model_path("parakeet.gguf"),
            Config::models_dir().join("parakeet.gguf")
        );
    }

    #[test]
    fn streaming_seconds_are_converted_to_milliseconds() {
        assert_eq!(seconds_to_ms(0.16).unwrap(), 160);
        assert_eq!(seconds_to_ms(5.6).unwrap(), 5600);
        assert!(seconds_to_ms(0.0).is_err());
    }
}
