# Multi-stage build, same pattern as the course's Lab 6.
# ---------- Stage 1: build ----------
FROM python:3.12 AS builder
WORKDIR /build
COPY requirements.txt .
RUN pip install --no-cache-dir --prefix=/install -r requirements.txt

# ---------- Stage 2: runtime (no compilers) ----------
FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1
RUN apt-get update && apt-get -y upgrade && rm -rf /var/lib/apt/lists/*
COPY --from=builder /install /usr/local
WORKDIR /app
RUN useradd --create-home --uid 10001 appuser
COPY app.py logo.svg ./
USER appuser
LABEL org.opencontainers.image.title="p5-citizen-portal"
EXPOSE 8080
# For local Docker. ECS ignores this one and uses the healthCheck in the task definition.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://localhost:8080/health', timeout=4)"]
CMD ["gunicorn", "--workers", "2", "--bind", "0.0.0.0:8080", "--worker-tmp-dir", "/dev/shm", "app:app"]
