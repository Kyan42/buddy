"""
Clicky's local voice server: Pocket TTS on Apple Silicon (MLX), loopback only.

Clicky launches this script at startup and keeps it running. It loads the model
once, warms it up, then prints a single JSON "ready" line on stdout:

    {"ready": true, "port": 52811, "sampleRate": 24000, "model": "...", "msToReady": 1234}

API (only on 127.0.0.1, and every request must carry the secret token Clicky
passes in the CLICKY_VOICE_SERVER_TOKEN environment variable):

    POST /speak   body: {"text": "one sentence"}
                  header: X-Clicky-Token: <token>
                  response: raw little-endian 16-bit mono PCM at `sampleRate`,
                  streamed as it's generated, connection closed at the end.

    POST /transcribe  body: raw little-endian 16-bit mono PCM at 16 kHz
                      (what the microphone heard during push-to-talk)
                      header: X-Clicky-Token: <token>
                      response: {"text": "...", "msToTranscribe": 123}
                      503 while the speech-to-text model is still loading.
                  Speech-to-text is Parakeet TDT 0.6B v2 (NVIDIA, English),
                  loaded in the background after the ready line so the voice
                  is never held up by it.

    GET /health   -> {"ok": true, "transcriberReady": true|false}

Requests are served one at a time (there's a single model). Clicky sends
sentences in order, so that's what it wants anyway.

Run by hand for testing:
    CLICKY_VOICE_SERVER_TOKEN=test .venv/bin/python -I pocket_tts_server.py

Optional ElevenLabs voice: if an API key is in the macOS Keychain, /speak uses
ElevenLabs and falls back to Pocket TTS whenever ElevenLabs can't answer. The
text being spoken is then sent to ElevenLabs. Add or replace the key with (it
asks for the key without showing it):
    security add-generic-password -U -a "$USER" -s buddy-elevenlabs-api-key -w
Go back to the local voice only:
    security delete-generic-password -s buddy-elevenlabs-api-key
"""
import contextlib
import itertools
import json
import os
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")

import numpy as np
import requests
from scipy import signal
import mlx.core as mx
from huggingface_hub import snapshot_download
from mlx_audio.tts.utils import load_model

MODEL_REPO = os.environ.get("CLICKY_VOICE_MODEL", "mlx-community/pocket-tts")
TRANSCRIBER_MODEL_REPO = os.environ.get("CLICKY_TRANSCRIBER_MODEL", "mlx-community/parakeet-tdt-0.6b-v2")
TRANSCRIBER_SAMPLE_RATE = 16000
# Very long recordings are transcribed in overlapping pieces so memory stays flat.
TRANSCRIBER_CHUNK_SECONDS_FOR_LONG_AUDIO = 60.0
SECRET_TOKEN = os.environ.get("CLICKY_VOICE_SERVER_TOKEN", "")
# Smaller interval = the first audio arrives sooner. 0.25s of audio per chunk
# is ~6k samples, small enough to start fast and big enough to stay efficient.
STREAMING_INTERVAL_SECONDS = 0.25

ELEVENLABS_API_BASE_URL = "https://api.elevenlabs.io"
ELEVENLABS_VOICE_ID = "CwhRBWXzGAHq8TQ4Fs17"  # Roger
ELEVENLABS_MODEL_ID = "eleven_flash_v2_5"  # ElevenLabs' low-latency model
ELEVENLABS_KEYCHAIN_SERVICE = "buddy-elevenlabs-api-key"
# (connect, read). Clicky gives up on a silent request after 10 seconds, so the
# backup voice has to start well before that.
ELEVENLABS_TIMEOUT_SECONDS = (2, 4)
# After a failure, stay on the backup voice for a while instead of making every
# sentence wait for another failure.
ELEVENLABS_RETRY_AFTER_SECONDS = 60.0

# Caramel-2 (https://github.com/naklecha/caramel-2, Apache 2.0, by Cloudy): a
# human-sounding voice that runs on this Mac. Used when its model is downloaded
# (setup.sh --caramel). Its code is in caramel/, unchanged.
CARAMEL_REPO = "naklecha/caramel-2"
CARAMEL_REVISION = "c9d3330b16626cbbf49339387c67386326aed792"
CARAMEL_FILES = ["config.json", "tokenizer.json", "model.safetensors", "vocoder.safetensors", "voices.safetensors"]
CARAMEL_SEEDS = (697, 42, 7)
# It sometimes says one- to four-word lines wrong. Those are listened to by the
# transcriber before anyone hears them, and made again if the words don't match.
CARAMEL_WORDS_TO_CHECK = 4
# One word chooses the voice: caramel-male, caramel-female, elevenlabs or pocket.
# Read for every sentence, so a change works right away.
VOICE_CHOICE_FILE = os.path.expanduser("~/.claude/buddy-memory/voice.txt")

startup_began = time.perf_counter()

# Load from the local Hugging Face cache without touching the network: an online
# "is there a newer version?" check made startup take ~35s instead of ~0.6s.
# Only download if the model isn't cached yet (first run).
try:
    local_model_path = snapshot_download(MODEL_REPO, local_files_only=True)
except Exception:
    local_model_path = snapshot_download(MODEL_REPO)
voice_model = load_model(local_model_path)
sample_rate = int(getattr(voice_model, "sample_rate", 24000))
# One model at a time: MLX shares the GPU. In hands-free conversation the user can
# talk while Buddy does, so transcribing goes first: speech is made in short
# pieces, and between two pieces it lets a waiting transcription through.
# (Holding on for whole sentences made "stop" take seconds to be heard.)
class ModelTurns:
    def __init__(self):
        self._condition = threading.Condition()
        self._is_busy = False
        self._transcriptions_waiting = 0

    @contextlib.contextmanager
    def transcribing(self):
        with self._condition:
            self._transcriptions_waiting += 1
            self._condition.wait_for(lambda: not self._is_busy)
            self._transcriptions_waiting -= 1
            self._is_busy = True
        try:
            yield
        finally:
            self._finish()

    @contextlib.contextmanager
    def speaking(self):
        with self._condition:
            self._condition.wait_for(lambda: not self._is_busy and self._transcriptions_waiting == 0)
            self._is_busy = True
        try:
            yield
        finally:
            self._finish()

    def _finish(self):
        with self._condition:
            self._is_busy = False
            self._condition.notify_all()


model_turns = ModelTurns()

# The speech-to-text model loads on a background thread after the server is
# ready. Until then /transcribe answers 503 and Clicky uses Apple Speech.
transcriber_model = None


def load_transcriber_in_background():
    global transcriber_model
    try:
        from mlx_audio.stt import load as load_speech_to_text_model
        try:
            snapshot_download(TRANSCRIBER_MODEL_REPO, local_files_only=True)
        except Exception:
            # Not downloaded yet (setup.sh downloads it). Don't fetch ~600 MB
            # silently from inside Clicky; it just keeps using Apple Speech.
            print(f"transcriber model {TRANSCRIBER_MODEL_REPO} is not downloaded; run setup.sh", file=sys.stderr, flush=True)
            return
        # Loaded by name, not by cache path: mlx-audio works out the model type
        # from the name ("parakeet"), and the cache folder is just a hash.
        # Clicky runs us with HF_HUB_OFFLINE=1, so this reads the local cache.
        loaded_model = load_speech_to_text_model(TRANSCRIBER_MODEL_REPO)
        # Warm-up compiles the MLX kernels so the first real push-to-talk is fast.
        with model_turns.transcribing():
            loaded_model.generate(mx.zeros((TRANSCRIBER_SAMPLE_RATE,), dtype=mx.float32))
        transcriber_model = loaded_model
    except Exception as loading_error:
        print(f"transcriber failed to load: {loading_error!r}", file=sys.stderr, flush=True)


def float_audio_to_pcm16_bytes(audio_chunk) -> bytes:
    samples = np.array(audio_chunk.astype(mx.float32), dtype=np.float32).reshape(-1)
    samples = np.clip(samples, -1.0, 1.0)
    return (samples * 32767.0).astype("<i2").tobytes()


def read_elevenlabs_api_key() -> str:
    """The key from the login Keychain, or "" if there isn't one."""
    try:
        lookup = subprocess.run(
            ["/usr/bin/security", "find-generic-password", "-s", ELEVENLABS_KEYCHAIN_SERVICE, "-w"],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=2,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return lookup.stdout.strip() if lookup.returncode == 0 else ""


elevenlabs_session = requests.Session()  # keeps the connection open between sentences
elevenlabs_paused_until = 0.0
elevenlabs_last_error = ""


def note_elevenlabs_failure(reason: str):
    global elevenlabs_paused_until, elevenlabs_last_error
    elevenlabs_paused_until = time.monotonic() + ELEVENLABS_RETRY_AFTER_SECONDS
    elevenlabs_last_error = reason
    print(f"elevenlabs unavailable, using the local voice: {reason}", file=sys.stderr, flush=True)


def describe_elevenlabs_error(response) -> str:
    try:
        detail = response.json().get("detail", {})
        code = detail.get("code") or detail.get("status") or ""
    except (ValueError, AttributeError, requests.RequestException):
        code = ""
    return f"HTTP {response.status_code} {code}".strip()


def start_elevenlabs_speech(text: str):
    """Returns (response, first PCM chunk, remaining chunks), or None to use the
    backup voice. Waits for the first audio, so a failure never costs a sentence."""
    global elevenlabs_last_error
    if time.monotonic() < elevenlabs_paused_until:
        return None
    api_key = read_elevenlabs_api_key()
    if not api_key:
        return None
    response = None
    try:
        response = elevenlabs_session.post(
            f"{ELEVENLABS_API_BASE_URL}/v1/text-to-speech/{ELEVENLABS_VOICE_ID}/stream",
            params={"output_format": f"pcm_{sample_rate}"},
            headers={"xi-api-key": api_key},
            json={"text": text, "model_id": ELEVENLABS_MODEL_ID},
            stream=True, timeout=ELEVENLABS_TIMEOUT_SECONDS, allow_redirects=False,
        )
        if response.status_code != 200:
            note_elevenlabs_failure(describe_elevenlabs_error(response))
            response.close()
            return None
        audio_chunks = response.iter_content(chunk_size=4096)
        first_chunk = next(audio_chunks, b"")
        if not first_chunk:
            note_elevenlabs_failure("empty audio")
            response.close()
            return None
    except (requests.RequestException, ValueError) as request_error:
        # Only the type: a malformed key could otherwise show up in the message.
        note_elevenlabs_failure(type(request_error).__name__)
        if response is not None:
            response.close()
        return None
    elevenlabs_last_error = ""
    return response, first_chunk, audio_chunks


caramel_engine = None
CARAMEL_LOWPASS = signal.firwin(63, 11000, fs=48000)


def load_caramel_in_background():
    global caramel_engine
    try:
        weights_path = snapshot_download(CARAMEL_REPO, revision=CARAMEL_REVISION, allow_patterns=CARAMEL_FILES, local_files_only=True)
    except Exception:
        return  # not downloaded: the other voices are used
    try:
        sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "caramel"))
        from pathlib import Path
        from caramel import CaramelEngine
        with model_turns.speaking():
            engine = CaramelEngine(Path(weights_path))
        for _ in caramel_audio(engine, "Warming up now.", "caramel-2-male", CARAMEL_SEEDS[0]):
            pass
        caramel_engine = engine
    except Exception as loading_error:
        print(f"caramel failed to load: {loading_error!r}", file=sys.stderr, flush=True)


def chosen_voice() -> str:
    try:
        with open(VOICE_CHOICE_FILE) as voice_file:
            return voice_file.read().strip().lower()
    except OSError:
        return "caramel-male"


def caramel_audio(engine, text: str, voice: str, seed: int):
    """Caramel's own stream() with a choice of seed, in pieces of 24 kHz audio.
    Every step takes its own turn on the GPU, so a transcription can go between."""
    patches = iter(engine._patches(text, voice, seed, 7, "normal", "cosine125_180"))
    vocoder_state, filter_state, waiting = {}, np.zeros(len(CARAMEL_LOWPASS) - 1), []
    while True:
        with model_turns.speaking():
            patch = next(patches, None)
            if patch is not None:
                waiting.append(patch)
            audio = None
            if waiting and (patch is None or len(waiting) == 2):
                audio = np.asarray(engine.vocoder.decode(mx.concatenate(waiting, axis=1), vocoder_state), dtype=np.float32).reshape(-1)
                waiting = []
        if audio is not None:
            # 48 kHz to 24 kHz: every piece has an even number of samples.
            filtered, filter_state = signal.lfilter(CARAMEL_LOWPASS, 1.0, audio, zi=filter_state)
            yield filtered[::2]
        if patch is None:
            return


def words_of(text: str) -> str:
    return "".join(c for c in text.lower().replace("okay", "ok") if c.isalnum())


def transcribe_samples(samples_24khz) -> str:
    padded = np.concatenate([np.zeros(6000), samples_24khz, np.zeros(6000)])
    with model_turns.transcribing():
        result = transcriber_model.generate(mx.array(signal.resample_poly(padded, 2, 3).astype(np.float32)))
    return str(getattr(result, "text", ""))


def caramel_speech(text: str, voice: str):
    """The sentence as pieces of audio, started before it is returned."""
    engine = caramel_engine
    # A capital letter makes short lines noticeably more reliable.
    text = text[:1].upper() + text[1:]
    if len(text.split()) > CARAMEL_WORDS_TO_CHECK or transcriber_model is None:
        pieces = caramel_audio(engine, text, voice, CARAMEL_SEEDS[0])
        return itertools.chain([next(pieces)], pieces)
    takes = []
    for seed in CARAMEL_SEEDS:
        takes.append(np.concatenate(list(caramel_audio(engine, text, voice, seed))))
        if words_of(transcribe_samples(takes[-1])) == words_of(text):
            return iter([takes[-1]])
    return iter([takes[0]])


# Warm-up compiles the MLX kernels so the first real sentence is fast.
for _ in voice_model.generate(text="Warming up.", stream=True, streaming_interval=STREAMING_INTERVAL_SECONDS):
    pass


class VoiceRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"  # body ends when the connection closes

    def log_message(self, format, *args):
        pass  # keep stdout clean; Clicky only reads the ready line

    def _is_authorized(self) -> bool:
        return bool(SECRET_TOKEN) and self.headers.get("X-Clicky-Token") == SECRET_TOKEN

    def do_GET(self):
        if self.path != "/health" or not self._is_authorized():
            self.send_error(404)
            return
        body = json.dumps({
            "ok": True,
            "transcriberReady": transcriber_model is not None,
            "caramelReady": caramel_engine is not None,
            "voice": chosen_voice(),
            "elevenLabsLastError": elevenlabs_last_error,
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if not self._is_authorized() or self.path not in ("/speak", "/transcribe"):
            self.send_error(404)
            return
        if self.path == "/transcribe":
            self._handle_transcribe()
            return
        try:
            request_body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            text_to_speak = str(json.loads(request_body or b"{}").get("text", "")).strip()
        except (ValueError, TypeError):
            self.send_error(400)
            return
        if not text_to_speak:
            self.send_error(400)
            return

        voice = chosen_voice()
        if caramel_engine is not None and voice in ("caramel-male", "caramel-female"):
            try:
                pieces = caramel_speech(text_to_speak, voice.replace("caramel-", "caramel-2-"))
            except Exception as caramel_error:
                print(f"caramel failed, using another voice: {caramel_error!r}", file=sys.stderr, flush=True)
            else:
                self._send_speech_headers("caramel-2")
                try:
                    for samples in pieces:
                        self.wfile.write((np.clip(samples, -1.0, 1.0) * 32767.0).astype("<i2").tobytes())
                        self.wfile.flush()
                except (BrokenPipeError, ConnectionResetError):
                    pass  # Clicky hung up (the user talked over it).
                return

        elevenlabs_speech = None if voice == "pocket" else start_elevenlabs_speech(text_to_speak)
        if elevenlabs_speech is not None:
            self._stream_elevenlabs_speech(*elevenlabs_speech)
            return

        self._send_speech_headers("pocket-tts")
        chunks = iter(voice_model.generate(text=text_to_speak, stream=True, streaming_interval=STREAMING_INTERVAL_SECONDS))
        try:
            while True:
                with model_turns.speaking():
                    generated_chunk = next(chunks, None)
                    audio_bytes = None if generated_chunk is None else float_audio_to_pcm16_bytes(generated_chunk.audio)
                if audio_bytes is None:
                    break
                self.wfile.write(audio_bytes)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            # Clicky hung up (the user talked over it). Stop generating.
            pass

    def _send_speech_headers(self, voice_backend: str):
        self.send_response(200)
        self.send_header("Content-Type", "audio/L16")
        self.send_header("X-Sample-Rate", str(sample_rate))
        self.send_header("X-Voice-Backend", voice_backend)
        self.end_headers()

    def _stream_elevenlabs_speech(self, response, first_chunk, remaining_chunks):
        try:
            self._send_speech_headers("elevenlabs")
            self.wfile.write(first_chunk)
            self.wfile.flush()
            for audio_chunk in remaining_chunks:
                self.wfile.write(audio_chunk)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass  # Clicky hung up (the user talked over it).
        except requests.RequestException as stream_error:
            # Part of the sentence was already spoken, so don't start it again.
            note_elevenlabs_failure(type(stream_error).__name__)
        finally:
            response.close()

    def _handle_transcribe(self):
        if transcriber_model is None:
            self.send_error(503)
            return
        try:
            pcm16_audio_bytes = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        except ValueError:
            self.send_error(400)
            return
        # An odd trailing byte can't be a sample; drop it rather than fail.
        pcm16_audio_bytes = pcm16_audio_bytes[: len(pcm16_audio_bytes) - (len(pcm16_audio_bytes) % 2)]
        transcription_began = time.perf_counter()
        transcript_text = ""
        if pcm16_audio_bytes:
            audio_samples = np.frombuffer(pcm16_audio_bytes, dtype="<i2").astype(np.float32) / 32768.0
            audio_seconds = len(audio_samples) / TRANSCRIBER_SAMPLE_RATE
            with model_turns.transcribing():
                try:
                    transcription_result = transcriber_model.generate(
                        mx.array(audio_samples),
                        chunk_duration=TRANSCRIBER_CHUNK_SECONDS_FOR_LONG_AUDIO if audio_seconds > TRANSCRIBER_CHUNK_SECONDS_FOR_LONG_AUDIO else None,
                    )
                    transcript_text = str(getattr(transcription_result, "text", "")).strip()
                except Exception as transcription_error:
                    print(f"transcribe failed: {transcription_error!r}", file=sys.stderr, flush=True)
                    self.send_error(500)
                    return
        body = json.dumps({
            "text": transcript_text,
            "msToTranscribe": int((time.perf_counter() - transcription_began) * 1000),
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


server = ThreadingHTTPServer(("127.0.0.1", 0), VoiceRequestHandler)
ready_line = {
    "ready": True,
    "port": server.server_address[1],
    "sampleRate": sample_rate,
    "model": MODEL_REPO,
    "msToReady": int((time.perf_counter() - startup_began) * 1000),
}
print(json.dumps(ready_line), flush=True)

# Exit when Clicky goes away: our stdin is Clicky's pipe, which closes when it quits.
def exit_when_parent_closes_stdin():
    sys.stdin.read()
    os._exit(0)

threading.Thread(target=exit_when_parent_closes_stdin, daemon=True).start()
threading.Thread(target=load_transcriber_in_background, daemon=True).start()
threading.Thread(target=load_caramel_in_background, daemon=True).start()
server.serve_forever()
