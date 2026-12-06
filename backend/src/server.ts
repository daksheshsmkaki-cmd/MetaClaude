import { timingSafeEqual, createHash, randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import http from "node:http";
import https from "node:https";
import { pathToFileURL } from "node:url";
import express, { type NextFunction, type Request, type Response } from "express";
import { rateLimit } from "express-rate-limit";
import { type AnalysisResult, type MessagesClient, analyzeImage, createClient, detectImageType, mockResult } from "./claude.js";
import { type Config, loadConfig } from "./config.js";
import { AppError } from "./errors.js";
import { parseMode } from "./prompt.js";

/** Structured one-line logs. Never include image bytes, keys, or tokens. */
function log(event: string, fields: Record<string, unknown> = {}) {
  console.log(JSON.stringify({ t: new Date().toISOString(), event, ...fields }));
}

function tokensMatch(provided: string, expected: string): boolean {
  // Hash both sides so timingSafeEqual sees equal-length buffers.
  const a = createHash("sha256").update(provided).digest();
  const b = createHash("sha256").update(expected).digest();
  return timingSafeEqual(a, b);
}

export function createApp(config: Config, client: MessagesClient) {
  if (!config.appAuthToken) throw new Error("APP_AUTH_TOKEN must be set; the analyze endpoint is never unauthenticated.");
  const appToken = config.appAuthToken;

  const app = express();
  app.disable("x-powered-by");
  // Behind a hosting proxy (Railway/Render) set TRUST_PROXY=1 so rate limits see the client IP.
  app.set("trust proxy", config.trustProxy);

  // Captures the iPhone retried (same X-Capture-Id) share one Claude call.
  const inFlight = new Map<string, Promise<AnalysisResult>>();

  app.get("/health", (_req, res) => {
    res.json({
      ok: true,
      service: "metaclaude-backend",
      model: config.model,
      claudeConfigured: Boolean(config.anthropicApiKey),
      mockMode: config.forceMock,
    });
  });

  const requireAuth = (req: Request, _res: Response, next: NextFunction) => {
    const header = req.get("authorization") ?? "";
    const token = header.startsWith("Bearer ") ? header.slice(7).trim() : "";
    if (!token || !tokensMatch(token, appToken)) {
      next(new AppError("unauthorized", 401, "Missing or invalid app token.", false, "Copy APP_AUTH_TOKEN from backend/.env into MetaClaude Settings."));
      return;
    }
    next();
  };

  const limiter = rateLimit({
    windowMs: 60_000,
    limit: config.rateLimitPerMinute,
    standardHeaders: "draft-8",
    legacyHeaders: false,
    handler: (_req, _res, next) =>
      next(new AppError("rate_limited_local", 429, "Too many captures in a short time.", true, "Wait a minute and try again.")),
  });

  const rawImage = express.raw({
    type: ["image/jpeg", "image/png", "application/octet-stream"],
    limit: config.maxImageBytes,
  });

  // Lets the app distinguish "offline" from "wrong token" without spending a Claude call.
  app.get("/v1/auth-check", limiter, requireAuth, (_req, res) => {
    res.json({ ok: true, claudeConfigured: Boolean(config.anthropicApiKey) });
  });

  // Rate-limit before auth so token guessing is throttled too.
  app.post("/v1/analyze", limiter, requireAuth, rawImage, async (req, res, next) => {
    const requestId = randomUUID();
    const started = Date.now();
    try {
      const body = req.body;
      if (!Buffer.isBuffer(body) || body.length === 0) {
        throw new AppError("invalid_image", 400, "Request body must be a JPEG or PNG image.", false, "Capture the image again.");
      }
      const mediaType = detectImageType(body);
      if (!mediaType) {
        throw new AppError("invalid_image", 415, "The uploaded file is not a valid JPEG or PNG.", false, "Capture the image again.");
      }
      const mode = parseMode(req.get("x-answer-mode") ?? req.query.mode);
      const captureId = req.get("x-capture-id")?.slice(0, 64);
      const consecutiveRetakes = Math.min(Math.max(Number.parseInt(req.get("x-consecutive-retakes") ?? "0", 10) || 0, 0), 99);

      // Abort the upstream call if the phone cancels (e.g. a newer capture replaced this one).
      const abort = new AbortController();
      res.on("close", () => {
        if (!res.writableEnded) abort.abort();
      });

      const run = async (): Promise<AnalysisResult> => {
        if (config.forceMock) return mockResult(mode, config.model);
        if (!config.anthropicApiKey) {
          const err = new AppError("not_configured", 503, "ANTHROPIC_API_KEY is not set on the backend.", false, "Add your key to backend/.env and restart.");
          if (config.allowMockFallback) return mockResult(mode, config.model, err);
          throw err;
        }
        try {
          return await analyzeImage(client, config, body, mediaType, mode, consecutiveRetakes, abort.signal);
        } catch (err) {
          // A bad key or empty balance falls back to a clearly-labelled mock so the rest of the
          // pipeline (speech, routing) can still be tested; the real error rides along in diagnostics.
          if (
            config.allowMockFallback &&
            err instanceof AppError &&
            (err.code === "anthropic_auth" || err.code === "anthropic_credit" || err.code === "anthropic_permission")
          ) {
            log("mock_fallback", { requestId, upstreamCode: err.code });
            return mockResult(mode, config.model, err);
          }
          throw err;
        }
      };

      let promise = captureId ? inFlight.get(captureId) : undefined;
      if (!promise) {
        promise = run();
        if (captureId) {
          inFlight.set(captureId, promise);
          promise.finally(() => setTimeout(() => inFlight.delete(captureId), 60_000).unref()).catch(() => {});
        }
      }
      const result = await promise;
      log("analyze_ok", {
        requestId,
        bytes: body.length,
        mode,
        mock: result.mock,
        status: result.status,
        confidence: result.confidenceLevel,
        issues: result.issues,
        verification: result.verification,
        gateNote: result.gateNote,
        model: result.model,
        claudeMs: result.latencyMs,
        totalMs: Date.now() - started,
        usage: result.usage,
      });
      res.json({ requestId, ...result });
    } catch (err) {
      next(err);
    }
  });

  app.use((_req, _res, next) => next(new AppError("internal", 404, "Not found.", false)));

  // Error handler: structured JSON, no stack traces or secrets.
  app.use((err: unknown, _req: Request, res: Response, _next: NextFunction) => {
    let appErr: AppError;
    if (err instanceof AppError) {
      appErr = err;
    } else if ((err as { type?: string }).type === "entity.too.large") {
      appErr = new AppError("image_too_large", 413, `Image exceeds ${config.maxImageBytes} bytes.`, false, "The app should compress images before upload.");
    } else {
      appErr = new AppError("internal", 500, "Unexpected backend error.", true);
    }
    if (appErr.httpStatus >= 500 || appErr.code.startsWith("anthropic_")) {
      log("analyze_error", { code: appErr.code, status: appErr.httpStatus, message: appErr.message });
    }
    if (res.headersSent) return;
    res.status(appErr.httpStatus).json(appErr.toJSON());
  });

  return app;
}

function main() {
  const config = loadConfig();
  const app = createApp(config, createClient(config));
  const tls = config.tlsCertPath && config.tlsKeyPath;
  const server = tls
    ? https.createServer({ cert: readFileSync(config.tlsCertPath!), key: readFileSync(config.tlsKeyPath!) }, app)
    : http.createServer(app);
  server.requestTimeout = config.requestTimeoutMs * (config.maxRetries + 1) + 10_000;
  server.listen(config.port, config.host, () => {
    log("listening", {
      url: `${tls ? "https" : "http"}://${config.host}:${config.port}`,
      model: config.model,
      effort: config.effort,
      verifyPass: config.verifyPass,
      claudeConfigured: Boolean(config.anthropicApiKey),
      mockMode: config.forceMock,
      mockFallback: config.allowMockFallback,
    });
  });
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) main();
