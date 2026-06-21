FROM python:3.11-slim
WORKDIR /app
RUN pip install --no-cache-dir pyserial flask
COPY driver.py /app/driver.py
CMD ["python", "/app/driver.py"]
