# syntax=docker/dockerfile:1.7

FROM python:3.12-slim AS runtime

RUN groupadd --system autoscaler && useradd --system --gid autoscaler autoscaler

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir --upgrade pip && pip install --no-cache-dir -r requirements.txt

COPY --chown=autoscaler:autoscaler autoscaler.py .

ENV PYTHONUNBUFFERED=1
ENV AUTOSCALER_METRICS_PORT=9100

EXPOSE 9100
USER autoscaler

HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:9100/health', timeout=2)" || exit 1

CMD ["python", "/app/autoscaler.py"]