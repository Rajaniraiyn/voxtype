# Omarchy-native GGUF build

This fork leaves Voxtype's CLI, Hyprland bindings, bar status, audio capture,
OSD, feedback, and config format in place. It replaces the local inference
runtime with `transcribe-cpp` and Parakeet Unified GGUF.

The Q4_K_M model is 477 MB. One model handles batch transcription and buffered
streaming.

## Install

Clone the fork, check out this branch, and run the installer from a terminal:

```bash
git clone https://github.com/Rajaniraiyn/voxtype.git
cd voxtype
git switch feature/transcribe-cpp-omarchy
./install-omarchy-native.sh
```

A terminal is useful for the build output, but the installer does not use
`sudo` or install system packages. Omarchy already includes the C++ compiler,
`pkg-config`, curl, and Python needed by the build.

The installer does the following:

1. Builds only the Parakeet GGUF engine. Whisper and all ONNX engines stay out
   of the binary.
2. Uses Rust `target-cpu=native`, release LTO, one codegen unit, stripping,
   ggml native CPU dispatch, and tinyBLAS.
3. Uses the machine's Rust and CMake when they work. If either is missing, it
   asks mise for pinned Rust 1.91.1 or CMake 4.4.2 inside the temporary build
   directory.
4. Gives Cargo an isolated `CARGO_HOME` and target directory. This keeps crate
   downloads, object files, and temporary mise tools out of the user's normal
   caches.
5. Deletes that whole build directory after success or failure.
6. Downloads the pinned Q4 model and checks its SHA-256 before installation.
7. Saves the original config, service, and service state before changing them.
8. Installs the native binary, an undo command, and a user service under
   user-owned directories.

The installed files are:

```text
~/.local/share/voxtype-native/bin/voxtype
~/.local/share/voxtype-native/uninstall
~/.local/share/voxtype/models/parakeet-unified-en-0.6b-Q4_K_M.gguf
~/.config/systemd/user/voxtype.service
```

The state directory also holds the original config and service until removal.
The packaged `/usr/bin/voxtype` remains untouched. Omarchy's bar and Hyprland
bindings control the native daemon through Voxtype's normal state files and
signals.

You can delete the source clone after installation. The installed undo command
does not depend on it.

## Configuration

The installer preserves non-Parakeet settings and writes:

```toml
engine = "parakeet"

[parakeet]
model = "parakeet-unified-en-0.6b-Q4_K_M.gguf"
model_type = "tdt"
on_demand_loading = false
streaming = true
streaming_left_context_secs = 5.6
streaming_chunk_secs = 0.56
streaming_right_context_secs = 0.56
```

The chunk and right context add 1.12 seconds of lookahead. The model decodes
chunks in memory while recording and uses later audio to correct earlier words.
Voxtype sends only the corrected final transcript through its normal output
fallback when recording stops. It does not type changing partial hypotheses at
the cursor. The daemon keeps the model loaded so recording can start without a
model-load delay.

## Remove

Run the copy installed on the machine:

```bash
~/.local/share/voxtype-native/uninstall
```

It restores the exact pre-install config, service file, enabled state, and
running state. It removes the native binary, installer state, partial
downloads, and the model when this installer downloaded it. A model that was
already present before installation is left alone.

To retain an installer-owned model for a later reinstall:

```bash
~/.local/share/voxtype-native/uninstall --keep-model
```

The build never writes to `/usr/share/omarchy`, the global Cargo cache, or the
global mise tool directory. Removal does not uninstall Rust, CMake, or any
other tool that existed before the install.
