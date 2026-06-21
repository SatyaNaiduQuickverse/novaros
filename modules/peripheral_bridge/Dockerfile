FROM python:3.11-slim
WORKDIR /app
RUN pip install --no-cache-dir pyserial flask
COPY bridge.py /app/bridge.py
# PERIPH_DEVICE / PERIPH_BAUD / PERIPH_PORT / PERIPH_NAME provided at runtime.
CMD ["python", "/app/bridge.py"]
