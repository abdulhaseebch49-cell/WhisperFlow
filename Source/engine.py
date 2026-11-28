import argparse
import json
import os
import sys
import wave
from pathlib import Path


def read_samples(recording_path):
    import numpy as np

    with wave.open(str(recording_path), "rb") as recording:
        if (recording.getnchannels(), recording.getsampwidth(), recording.getframerate()) != (1, 2, 16000):
            raise ValueError("Expected a mono 16 kHz PCM recording.")
        pcm = recording.readframes(recording.getnframes())
    return np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768.0


def short_features(features):
    """Remove only excess right padding added by faster-whisper for short clips."""
    import numpy as np

    if features.ndim != 2 or features.shape[1] != 3000:
        return features
    active = np.flatnonzero(np.any(features != 0, axis=0))
    if not active.size:
        return features
    # Keep at least 1.28 seconds of context past the final measured frame.
    length = max(400, ((int(active[-1]) + 1 + 128 + 31) // 32) * 32)
    if length >= features.shape[1]:
        return features
    return np.ascontiguousarray(features[:, :length])


class Decoder:
    def __init__(self, model_name, root, offline):
        self.name = model_name
        self.root = root
        self.offline = offline
        self.model = None
        self.device = "cpu"

    def load(self, prefer_gpu=True):
        from faster_whisper import WhisperModel
        class DictationModel(WhisperModel):
            compact = False

            def encode(self, features):
                if self.compact:
                    reduced = short_features(features)
                    if reduced is not features:
                        try:
                            return super().encode(reduced)
                        except (RuntimeError, ValueError):
                            self.compact = False
                return super().encode(features)

        options = dict(download_root=str(self.root / "models"), local_files_only=self.offline,
                       cpu_threads=min(os.cpu_count() or 4, 4))
        if self.offline and prefer_gpu and not os.environ.get("WHISPERFLOW_CPU_ONLY"):
            try:
                self.model = DictationModel(self.name, device="mps", compute_type="float32", **options)
                self.device = "mps"
                return
            except (RuntimeError, ValueError):
                pass
        self.model = DictationModel(self.name, device="cpu", compute_type="int8", **options)
        self.device = "cpu"

    def decode(self, audio, language):
        samples = read_samples(audio)
        if not samples.size or not samples.any():
            return {"text": "", "language": None}
        if self.model is None:
            self.load()
        import numpy as np
        peak = float(np.max(np.abs(samples)))
        if 0.001 <= peak < 0.2:
            samples *= min(8.0, 0.25 / peak)
        short = samples.size <= 16_000 * 18 and language != "auto"
        options = dict(without_timestamps=short, language=None if language == "auto" else language, task="transcribe",
                       beam_size=5 if language == "ur" and not short else 3, temperature=(0.0, 0.2),
                       vad_filter=True, vad_parameters={"speech_pad_ms": 400, "threshold": 0.4},
                       condition_on_previous_text=False)
        def recognize(compact):
            self.model.compact = compact
            segments, info = self.model.transcribe(samples, **options)
            return {"text": "".join(s.text for s in segments).strip(), "language": info.language}
        try:
            return recognize(short)
        except (ValueError, RuntimeError):
            if short:
                try:
                    return recognize(False)
                except (ValueError, RuntimeError):
                    if self.device == "cpu":
                        raise
            if self.device != "mps":
                raise
            self.model = None
            self.load(prefer_gpu=False)
            return recognize(False)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["prepare", "serve", "transcribe"])
    parser.add_argument("model", choices=["base", "small", "turbo"])
    parser.add_argument("root", type=Path)
    parser.add_argument("language", nargs="?", default="auto")
    parser.add_argument("audio", type=Path, nargs="?")
    args = parser.parse_args()
    offline = args.action != "prepare"
    if offline:
        os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    decoder = Decoder(args.model, args.root, offline)
    marker = args.root / ("ready-" + args.model)
    try:
        decoder.load()
    except (ImportError, OSError, RuntimeError, ValueError):
        if offline:
            marker.unlink(missing_ok=True)
            raise RuntimeError("The voice model could not load. Download the model to repair it.") from None
        raise
    if not offline:
        marker.touch()
        return
    import onnxruntime
    onnxruntime.disable_telemetry_events()
    if args.action == "transcribe":
        print(json.dumps(decoder.decode(args.audio, args.language), ensure_ascii=False))
        return
    for line in sys.stdin:
        try:
            request = json.loads(line)
            result = decoder.decode(request["audio"], request["language"])
        except Exception as error:
            result = {"error": "Transcription failed: " + str(error)}
        print(json.dumps(result, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
