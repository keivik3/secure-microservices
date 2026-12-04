FROM docker.io/library/python:3.12-slim@sha256:4840d514c583a4d3d8cad3940e68dee6f0f6f3635c12fcd0a3d74c21a5b93a54

WORKDIR /app

COPY services/central_server/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY gen/ ./gen/
COPY services/central_server/ ./services/central_server/

WORKDIR /app/services/central_server
ENV GEN_PATH=/app/gen

EXPOSE 50051 8010
CMD ["python", "main.py"]
