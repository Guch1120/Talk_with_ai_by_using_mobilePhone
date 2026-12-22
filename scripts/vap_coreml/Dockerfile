FROM python:3.11-slim

RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    git \
    && rm -rf /var/lib/apt/lists/*

RUN pip install --no-cache-dir \
    torch==2.5.1 --index-url https://download.pytorch.org/whl/cpu \
    && pip install --no-cache-dir \
    coremltools==8.2 \
    einops \
    huggingface_hub \
    numpy==1.26.4

WORKDIR /work
COPY convert_vap_coreml.py /work/convert_vap_coreml.py
ENTRYPOINT ["python3", "/work/convert_vap_coreml.py"]
