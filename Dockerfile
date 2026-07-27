FROM debian:bookworm-slim
WORKDIR /app

RUN apt-get update && apt-get install -y \
    ca-certificates \
    antiword \
    poppler-utils \
    && rm -rf /var/lib/apt/lists/*

COPY config/              ./config/
COPY ignore/              ./ignore/
COPY .sql                 ./.sql
COPY static/              ./static/
COPY exe/                 ./exe/

# Sélection du binaire selon l'architecture cible (injectée par buildx)
ARG TARGETARCH
COPY TracyServer-${TARGETARCH}          ./TracyServer
COPY TracyServer-${TARGETARCH}.sha256   ./TracyServer.sha256

RUN chmod +x ./TracyServer

RUN mkdir -p /data/database
VOLUME ["/data/database"]

ARG PORT
EXPOSE ${PORT}
ENTRYPOINT ["/app/TracyServer"]