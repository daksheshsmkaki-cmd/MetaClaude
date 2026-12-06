# Production image for Railway/Render. Secrets come from the host's environment, never from files.
FROM node:24-slim
WORKDIR /app
ENV NODE_ENV=production
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY tsconfig.json ./
COPY src ./src
USER node
# The host sets PORT; server listens on "::" (dual-stack).
CMD ["node_modules/.bin/tsx", "src/server.ts"]
