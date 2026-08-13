# Build from the repository root so the runner startup script can be
# copied in alongside the controller:
#
#   docker build -f controller/Dockerfile -t IMAGE .
#
FROM python:3.13-slim

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

WORKDIR /app

COPY controller/requirements.txt .

RUN pip install --no-cache-dir -r requirements.txt

COPY controller/main.py .
COPY runner/startup.sh ./startup.sh

USER 65532

CMD exec gunicorn \
    --bind :$PORT \
    --workers 1 \
    --threads 8 \
    --timeout 60 \
    main:app
