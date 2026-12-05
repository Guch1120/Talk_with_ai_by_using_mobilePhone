"""Capture continuous PC audio and send detected utterances to the iPhone."""

import argparse
import asyncio
import audioop
import json
import os
import sys
from collections import deque
from contextlib import suppress
from pathlib import Path

from audio_probe import FRAME, MAX_BYTES, PORT, SAMPLE_RATE


FRAME_MS = 20
FRAME_BYTES = SAMPLE_RATE * FRAME_MS // 1000 * 2
START_FRAMES = 4
STOP_FRAMES = 20


class VoiceActivity:
    def __init__(self, threshold):
        self.threshold = threshold
        self.recent = deque(maxlen=10)
        self.speech = None
        self.voiced_frames = 0
        self.quiet_frames = 0

    def accept(self, frame):
        voiced = audioop.rms(frame, 2) >= self.threshold
        if self.speech is None:
            self.recent.append(frame)
            self.voiced_frames = self.voiced_frames + 1 if voiced else 0
            if self.voiced_frames < START_FRAMES:
                return "waiting", None
            self.speech = bytearray(b"".join(self.recent))
            self.quiet_frames = 0
            return "started", None

        self.speech.extend(frame)
        self.quiet_frames = 0 if voiced else self.quiet_frames + 1
        if len(self.speech) < MAX_BYTES and self.quiet_frames < STOP_FRAMES:
            return "recording", None
        payload = bytes(self.speech[:MAX_BYTES])
        self.speech = None
        self.voiced_frames = 0
        self.recent.clear()
        return "finished", payload


async def request_reply(port, pcm, include_text=False):
    reader, writer = await asyncio.wait_for(asyncio.open_connection("127.0.0.1", port), 5)
    try:
        flags = 0xC0000000 if include_text else 0x80000000
        writer.write(FRAME.pack(flags | len(pcm)) + pcm)
        await writer.drain()
        (size,) = FRAME.unpack(await asyncio.wait_for(reader.readexactly(FRAME.size), 65))
        if not 1 <= size <= 4_032_773:
            raise ValueError("応答のサイズが範囲外です")
        data = await asyncio.wait_for(reader.readexactly(size), 5)
        if data[0] == 1:
            raise ValueError(data[1:].decode("utf-8", errors="replace"))
        if data[0] != 0:
            raise ValueError("iPhoneからの応答形式が不明です")
        event = None
        wave = data[1:]
        if include_text:
            if len(wave) < FRAME.size:
                raise ValueError("会話テキストを含む応答が短すぎます")
            (metadata_size,) = FRAME.unpack(wave[:FRAME.size])
            if not 0 < metadata_size <= min(32768, len(wave) - FRAME.size):
                raise ValueError("会話テキストのサイズが範囲外です")
            end = FRAME.size + metadata_size
            event = json.loads(wave[FRAME.size:end])
            wave = wave[end:]
        if wave:
            if wave[:4] != b"RIFF" or wave[8:12] != b"WAVE":
                raise ValueError("iPhoneからWAVが返りませんでした")
        elif not include_text:
            raise ValueError("iPhoneからWAVが返りませんでした")
        return wave, event
    finally:
        writer.close()
        with suppress(OSError):
            await writer.wait_closed()


async def play_reply(output_device, wav):
    process = await asyncio.create_subprocess_exec(
        "aplay", "-q", "-D", output_device, "-t", "wav", stdin=asyncio.subprocess.PIPE
    )
    try:
        await process.communicate(wav)
        if process.returncode:
            raise OSError("PCで応答を再生できませんでした")
    finally:
        if process.returncode is None:
            with suppress(ProcessLookupError):
                process.terminate()
            await process.wait()


def emit_event(args, event):
    if event is None:
        return
    serialized = json.dumps(event, ensure_ascii=False)
    if args.events:
        print(serialized, flush=True)
    if args.json_file:
        target = Path(args.json_file)
        target.parent.mkdir(parents=True, exist_ok=True)
        tmp = target.with_suffix(target.suffix + ".tmp")
        tmp.write_text(serialized + "\n", encoding="utf-8")
        os.replace(tmp, target)
    if args.jsonl_file:
        target = Path(args.jsonl_file)
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("a", encoding="utf-8") as fp:
            fp.write(serialized + "\n")


async def turn(args, pcm):
    try:
        print("iPhoneで応答を生成中", file=sys.stderr, flush=True)
        include_text = bool(args.events or args.json_file or args.jsonl_file)
        wav, event = await request_reply(args.port, pcm, include_text)
        emit_event(args, event)
        if wav:
            print("応答を再生中", file=sys.stderr, flush=True)
            await play_reply(args.output_device, wav)
        else:
            print("応答テキストを受信しました（PC側TTSモード）", file=sys.stderr, flush=True)
    except (OSError, ValueError, asyncio.IncompleteReadError, asyncio.TimeoutError) as error:
        print(f"会話エラー: {error}", file=sys.stderr, flush=True)


async def stream_turn(args, frames):
    writer = None
    try:
        reader, writer = await asyncio.wait_for(asyncio.open_connection("127.0.0.1", args.port), 5)
        writer.write(FRAME.pack(0x20000000))
        while True:
            frame = await frames.get()
            writer.write(FRAME.pack(len(frame)) + frame)
            await writer.drain()
            if not frame:
                break

        while True:
            (size,) = FRAME.unpack(await asyncio.wait_for(reader.readexactly(FRAME.size), 65))
            if not 1 <= size <= 4_000_001:
                raise ValueError("ストリーム応答のサイズが範囲外です")
            data = await asyncio.wait_for(reader.readexactly(size), 10)
            kind, payload = data[0], data[1:]
            if kind == 0 and payload[:4] == b"RIFF" and payload[8:12] == b"WAVE":
                await play_reply(args.output_device, payload)
            elif kind == 1:
                emit_event(args, json.loads(payload))
                return
            elif kind == 2:
                raise ValueError(payload.decode("utf-8", errors="replace"))
            else:
                raise ValueError("iPhoneからのストリーム応答形式が不明です")
    except (OSError, ValueError, asyncio.IncompleteReadError, asyncio.TimeoutError) as error:
        print(f"ストリーミングエラー: {error}", file=sys.stderr, flush=True)
    finally:
        if writer is not None:
            writer.close()
            with suppress(OSError):
                await writer.wait_closed()


async def listen(args):
    microphone = await asyncio.create_subprocess_exec(
        "arecord", "-q", "-D", args.input_device, "-t", "raw", "-f", "S16_LE",
        "-c", "1", "-r", str(SAMPLE_RATE), "--period-time=20000", "--buffer-time=80000",
        stdout=asyncio.subprocess.PIPE,
    )
    detector = VoiceActivity(args.threshold)
    pending = None
    frames = None
    try:
        print("発話待ち", file=sys.stderr, flush=True)
        while True:
            frame = await microphone.stdout.readexactly(FRAME_BYTES)
            if pending and pending.done():
                await pending
                pending = None
            if pending and not args.interrupt:
                continue
            event, pcm = detector.accept(frame)
            if event == "started":
                if pending:
                    pending.cancel()
                    with suppress(asyncio.CancelledError):
                        await pending
                    pending = None
                    print("割り込みを検出しました", file=sys.stderr, flush=True)
                if args.stream:
                    frames = asyncio.Queue()
                    for initial in detector.recent:
                        frames.put_nowait(initial)
                    pending = asyncio.create_task(stream_turn(args, frames))
            elif args.stream and frames is not None and event in ("recording", "finished"):
                frames.put_nowait(frame)
                if event == "finished":
                    frames.put_nowait(b"")
                    frames = None
            elif event == "finished":
                pending = asyncio.create_task(turn(args, pcm))
    finally:
        if pending:
            pending.cancel()
        if microphone.returncode is None:
            with suppress(ProcessLookupError):
                microphone.terminate()
        if pending:
            with suppress(asyncio.CancelledError):
                await pending
        await microphone.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=PORT)
    parser.add_argument("--input-device", default="default")
    parser.add_argument("--output-device", default="default")
    parser.add_argument("--threshold", type=int, default=550)
    parser.add_argument("--interrupt", action="store_true",
                        help="Keep detecting speech during generation and playback")
    parser.add_argument("--stream", action="store_true",
                        help="Send microphone frames during capture and play reply phrases as they arrive")
    parser.add_argument("--events", action="store_true", default=True,
                        help="Send completed transcript and reply as JSON lines to stdout (enabled by default)")
    parser.add_argument("--no-events", action="store_false", dest="events",
                        help="Disable JSON lines output to stdout")
    parser.add_argument("--json-file", default=None,
                        help="Overwrite this path with the latest turn JSON on every reply (e.g. latest_reply.json)")
    parser.add_argument("--jsonl-file", default=None,
                        help="Append every turn JSON line to this file (e.g. dialogue.jsonl)")
    args = parser.parse_args()
    args.interrupt = args.interrupt or args.stream
    if not 1 <= args.threshold <= 32767:
        parser.error("--threshold must be between 1 and 32767")
    print(f"USB接続先: 127.0.0.1:{args.port}（iproxy {args.port} {args.port} 経由）", file=sys.stderr, flush=True)
    if args.events:
        print("JSON出力: 標準出力(stdout)へ毎ターン自動出力（--no-events で無効化）", file=sys.stderr, flush=True)
    if args.json_file:
        print(f"最新JSONファイル出力先: {args.json_file}", file=sys.stderr, flush=True)
    if args.jsonl_file:
        print(f"JSONL履歴追記先: {args.jsonl_file}", file=sys.stderr, flush=True)
    try:
        asyncio.run(listen(args))
    except KeyboardInterrupt:
        pass
    except asyncio.IncompleteReadError:
        parser.exit(1, "PCのマイクから音声を読み込めませんでした\n")


if __name__ == "__main__":
    main()
