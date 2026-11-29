"""Record PC audio, verify its iPhone round trip, then play it on the PC."""

import argparse
import socket
import struct
import subprocess
import time


PORT = 8765
SAMPLE_RATE = 16_000
MAX_BYTES = SAMPLE_RATE * 2 * 5
FRAME = struct.Struct("!I")


def receive_exact(connection, count):
    received = bytearray()
    while len(received) < count:
        chunk = connection.recv(count - len(received))
        if not chunk:
            raise ConnectionError("Connection closed before the full response arrived")
        received.extend(chunk)
    return bytes(received)


def round_trip(pcm, port, conversation=False):
    if not pcm or len(pcm) > MAX_BYTES or len(pcm) % 2:
        raise ValueError("Expected 1 to 80000 signed 16-bit mono samples")
    request = len(pcm) | (0x80000000 if conversation else 0)
    with socket.create_connection(("127.0.0.1", port), timeout=10) as connection:
        if conversation:
            connection.settimeout(65)
        connection.sendall(FRAME.pack(request) + pcm)
        (response_size,) = FRAME.unpack(receive_exact(connection, FRAME.size))
        if conversation:
            if not 1 <= response_size <= 4_000_001:
                raise ValueError("Unexpected conversation response length")
            status = receive_exact(connection, 1)[0]
            response = receive_exact(connection, response_size - 1)
            if status == 1:
                raise ValueError(response.decode("utf-8", errors="replace"))
            if status != 0 or response[:4] != b"RIFF" or response[8:12] != b"WAVE":
                raise ValueError("The iPhone did not return a WAV response")
            return response
        if response_size != len(pcm):
            raise ValueError("Unexpected response length")
        response = receive_exact(connection, response_size)
    if response != pcm:
        raise ValueError("Response PCM differs from the recording")
    return response


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=PORT)
    parser.add_argument("--seconds", type=int, choices=range(1, 6), default=3)
    parser.add_argument("--input-device", default="default")
    parser.add_argument("--output-device", default="default")
    parser.add_argument("--pcm", help="Read raw 16 kHz mono S16_LE instead of recording")
    parser.add_argument("--no-play", action="store_true")
    parser.add_argument("--conversation", action="store_true",
                        help="Run on-device ASR, GGUF text generation and TTS")
    args = parser.parse_args()
    audio_format = ["-t", "raw", "-f", "S16_LE", "-c", "1", "-r", str(SAMPLE_RATE)]
    try:
        if args.pcm:
            with open(args.pcm, "rb") as audio_file:
                pcm = audio_file.read(MAX_BYTES + 1)
        else:
            pcm = subprocess.check_output([
                "arecord", "-q", "-D", args.input_device,
                *audio_format, "-d", str(args.seconds),
            ])
        started = time.monotonic()
        response = round_trip(pcm, args.port, args.conversation)
        elapsed_ms = (time.monotonic() - started) * 1000
        action = "Received WAV" if args.conversation else "Verified PCM"
        print(f"{action}: {len(response)} bytes in {elapsed_ms:.1f} ms", flush=True)
        if not args.no_play:
            playback_format = ["-t", "wav"] if args.conversation else audio_format
            subprocess.run([
                "aplay", "-q", "-D", args.output_device, *playback_format,
            ], input=response, check=True)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
