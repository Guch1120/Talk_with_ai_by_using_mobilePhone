FROM ubuntu:22.04
RUN apt-get update && apt-get install -y --no-install-recommends \
    alsa-utils curl libimobiledevice-utils libusbmuxd-tools python3 \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY audio_probe.py continuous_conversation.py run_probe.sh ./
CMD ["bash", "run_probe.sh"]
