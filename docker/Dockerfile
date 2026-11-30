FROM python:3.11-slim

LABEL org.opencontainers.image.title="CamSync" \
      org.opencontainers.image.description="Auto-align external WAV recordings to camera clips with EBU R128 loudness normalization and NG phrase detection" \
      org.opencontainers.image.source="https://github.com/OCBlender/CamSync" \
      org.opencontainers.image.licenses="MIT"

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    VIDEO_DIR=/data/camera \
    AUDIO_DIR=/data/audio \
    OUT_DIR=/data/output \
    CACHE_DIR=/cache \
    PUID=1000 \
    PGID=1000

RUN apt-get update && apt-get install -y --no-install-recommends \
        ffmpeg \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

RUN pip install --no-cache-dir \
        numpy \
        faster-whisper

WORKDIR /app
COPY docker/camsync/align.py docker/camsync/watch.py /app/
COPY docker/entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh /app/align.py /app/watch.py

HEALTHCHECK --interval=60s --timeout=10s --start-period=30s --retries=3 \
    CMD python3 -c "import os, sys, time; p=os.environ.get('HEALTH_FILE', '/tmp/camsync.healthy'); sys.exit(0 if os.path.exists(p) and (time.time() - os.path.getmtime(p)) < 300 else 1)"

ENTRYPOINT ["/entrypoint.sh"]
CMD ["python3", "/app/watch.py"]
