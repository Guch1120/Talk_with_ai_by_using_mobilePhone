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


def round_trip(pcm, port):
    if not pcm or len(pcm) > MAX_BYTES or len(pcm) % 2:
        raise ValueError("Expected 1 to 80000 signed 16-bit mono samples")
    with socket.create_connection(("127.0.0.1", port), timeout=10) as connection:
        connection.sendall(FRAME.pack(len(pcm)) + pcm)
        (response_size,) = FRAME.unpack(receive_exact(connection, FRAME.size))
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
        response = round_trip(pcm, args.port)
        elapsed_ms = (time.monotonic() - started) * 1000
        print(f"Verified {len(response)} bytes in {elapsed_ms:.1f} ms", flush=True)
        if not args.no_play:
            subprocess.run([
                "aplay", "-q", "-D", args.output_device, *audio_format,
            ], input=response, check=True)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"{error}\n")


if __name__ == "__main__":
    main()
