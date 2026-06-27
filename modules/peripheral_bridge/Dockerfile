FROM python:3.11-slim@sha256:cdbd05fb6f457ca275ff51ce00d93d865ca0b6a25f5ffb08262d94f6835771e5
WORKDIR /app
RUN pip install --no-cache-dir pyserial flask
COPY bridge.py /app/bridge.py
# PERIPH_DEVICE / PERIPH_BAUD / PERIPH_PORT / PERIPH_NAME provided at runtime.
CMD ["python", "/app/bridge.py"]
