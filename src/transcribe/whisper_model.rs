//! Whisper model naming and download URLs.
//!
//! Kept independent of whisper-rs so setup and configuration commands remain
//! available in inference-minimal builds.

pub fn get_model_filename(model: &str) -> String {
    match model {
        "tiny" => "ggml-tiny.bin",
        "tiny.en" => "ggml-tiny.en.bin",
        "base" => "ggml-base.bin",
        "base.en" => "ggml-base.en.bin",
        "small" => "ggml-small.bin",
        "small.en" => "ggml-small.en.bin",
        "medium" => "ggml-medium.bin",
        "medium.en" => "ggml-medium.en.bin",
        "large-v3" => "ggml-large-v3.bin",
        "large-v3-turbo" => "ggml-large-v3-turbo.bin",
        other => other,
    }
    .to_string()
}

pub fn get_model_url(model: &str) -> String {
    let filename = get_model_filename(model);
    format!("https://huggingface.co/ggerganov/whisper.cpp/resolve/main/{filename}")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn standard_model_names_map_to_whisper_cpp_files() {
        assert_eq!(get_model_filename("base.en"), "ggml-base.en.bin");
        assert!(get_model_url("base.en").ends_with("ggml-base.en.bin"));
    }
}
