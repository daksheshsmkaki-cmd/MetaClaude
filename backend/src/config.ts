// Environment-driven configuration. Secrets are read here and nowhere else;
// they are never logged or returned to clients.

export interface Config {
  anthropicApiKey: string | undefined;
  model: string;
  effort: "low" | "medium" | "high";
  verifyPass: "off" | "auto" | "always";
  port: number;
  host: string;
  appAuthToken: string | undefined;
  maxImageBytes: number;
  requestTimeoutMs: number;
  maxRetries: number;
  rateLimitPerMinute: number;
  allowMockFallback: boolean;
  forceMock: boolean;
  trustProxy: string | number;
  tlsCertPath: string | undefined;
  tlsKeyPath: string | undefined;
}

const PLACEHOLDER_KEY = "REPLACE_WITH_MY_TEST_KEY";

function int(env: NodeJS.ProcessEnv, name: string, fallback: number): number {
  const raw = env[name];
  if (raw === undefined || raw === "") return fallback;
  const n = Number.parseInt(raw, 10);
  if (!Number.isFinite(n) || n <= 0) throw new Error(`${name} must be a positive integer`);
  return n;
}

function bool(env: NodeJS.ProcessEnv, name: string, fallback: boolean): boolean {
  const raw = env[name]?.toLowerCase();
  if (raw === undefined || raw === "") return fallback;
  return raw === "1" || raw === "true" || raw === "yes";
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): Config {
  const key = env.ANTHROPIC_API_KEY?.trim();
  const effort = (env.ANTHROPIC_EFFORT ?? "medium").toLowerCase();
  if (effort !== "low" && effort !== "medium" && effort !== "high") {
    throw new Error("ANTHROPIC_EFFORT must be low, medium, or high");
  }
  const verifyPass = (env.VERIFY_PASS ?? "auto").toLowerCase();
  if (verifyPass !== "off" && verifyPass !== "auto" && verifyPass !== "always") {
    throw new Error("VERIFY_PASS must be off, auto, or always");
  }
  return {
    anthropicApiKey: key && key !== PLACEHOLDER_KEY ? key : undefined,
    model: env.ANTHROPIC_MODEL?.trim() || "claude-opus-5-5",
    effort,
    verifyPass,
    port: int(env, "PORT", 3001),
    // "::" listens on IPv6 and IPv4, so ".local" names that resolve to IPv6 work from the phone.
    host: env.HOST?.trim() || "::",
    appAuthToken: env.APP_AUTH_TOKEN?.trim() || undefined,
    maxImageBytes: int(env, "MAX_IMAGE_BYTES", 5 * 1024 * 1024),
    requestTimeoutMs: int(env, "CLAUDE_TIMEOUT_MS", 45_000),
    maxRetries: int(env, "CLAUDE_MAX_RETRIES", 2),
    rateLimitPerMinute: int(env, "RATE_LIMIT_PER_MINUTE", 20),
    allowMockFallback: bool(env, "ALLOW_MOCK_FALLBACK", true),
    forceMock: bool(env, "MOCK_CLAUDE", false),
    trustProxy: env.TRUST_PROXY?.trim() ? (/^\d+$/.test(env.TRUST_PROXY.trim()) ? Number(env.TRUST_PROXY.trim()) : env.TRUST_PROXY.trim()) : "loopback",
    tlsCertPath: env.TLS_CERT_PATH?.trim() || undefined,
    tlsKeyPath: env.TLS_KEY_PATH?.trim() || undefined,
  };
}
