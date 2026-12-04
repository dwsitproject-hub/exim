# Exim Operation System - Backend
# Production-oriented; suitable for local development when used with docker-compose.
# When a build step is added (e.g. TypeScript), add a multi-stage build that produces dist/.

# Debian slim (glibc): pip can install PyMuPDF wheels. Alpine/musl has no wheel and compiles MuPDF from source (needs gcc + long build).
FROM node:20-bookworm-slim
WORKDIR /app

# Python3 + PyMuPDF for PDF-to-image rendering (OCR pipeline)
RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 \
    python3-pip \
    && pip3 install --no-cache-dir pymupdf --break-system-packages \
    && apt-get purge -y python3-pip \
    && apt-get autoremove -y \
    && rm -rf /var/lib/apt/lists/*

COPY package*.json ./
RUN npm ci
COPY . .
RUN npm run build

ENV NODE_ENV=production
ENV PORT=3003
EXPOSE 3003

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
# Strip CR in case the file was checked out with Windows line endings
RUN sed -i 's/\r$//' /usr/local/bin/docker-entrypoint.sh && chmod +x /usr/local/bin/docker-entrypoint.sh

# Liveness only (no DB): a DB outage must drain the node via /health/ready, not restart-loop it
HEALTHCHECK --interval=15s --timeout=3s --start-period=40s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.PORT||3003)+'/api/v1/health/live').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

# Migrations (unless RUN_MIGRATIONS_ON_START=false), optional seed, then node as the main process
CMD ["/usr/local/bin/docker-entrypoint.sh"]
