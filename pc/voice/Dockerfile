FROM python:3.12-slim-bookworm
RUN apt-get update && apt-get install -y --no-install-recommends \
    libgomp1 libsndfile1 sox && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir torch==2.8.0 torchaudio==2.8.0 \
    --index-url https://download.pytorch.org/whl/cu128
RUN pip install --no-cache-dir qwen-tts==0.1.1
WORKDIR /work
COPY preview.py /opt/voice/preview.py
ENTRYPOINT ["python", "/opt/voice/preview.py"]
