import Anthropic from "@anthropic-ai/sdk";

/** Stable error codes shared with the iOS app (see ClaudeAnswer.swift). */
export type ErrorCode =
  | "unauthorized"
  | "invalid_image"
  | "image_too_large"
  | "rate_limited_local"
  | "anthropic_auth"
  | "anthropic_permission"
  | "anthropic_credit"
  | "anthropic_rate_limit"
  | "anthropic_overloaded"
  | "anthropic_timeout"
  | "anthropic_unreachable"
  | "anthropic_bad_request"
  | "anthropic_server"
  | "empty_response"
  | "invalid_model_output"
  | "refused"
  | "not_configured"
  | "internal";

export class AppError extends Error {
  constructor(
    readonly code: ErrorCode,
    readonly httpStatus: number,
    message: string,
    readonly retryable: boolean,
    readonly recovery?: string,
  ) {
    super(message);
  }

  toJSON() {
    return {
      error: {
        code: this.code,
        message: this.message,
        retryable: this.retryable,
        ...(this.recovery ? { recovery: this.recovery } : {}),
      },
    };
  }
}

/** Removes anything that looks like an Anthropic key from text we pass through. */
export function redact(text: string): string {
  return text.replace(/sk-ant-[A-Za-z0-9_\-]+/g, "sk-ant-[redacted]");
}

function upstreamMessage(err: InstanceType<typeof Anthropic.APIError>): string {
  // `err.error` is the parsed body: { type: "error", error: { type, message } }.
  const body = err.error as { error?: { message?: string } } | undefined;
  return redact(body?.error?.message ?? err.message);
}

/** Maps SDK exceptions to app errors, most specific first. */
export function mapAnthropicError(err: unknown): AppError {
  if (err instanceof AppError) return err;

  if (err instanceof Anthropic.APIConnectionTimeoutError) {
    return new AppError("anthropic_timeout", 504, "Claude took too long to respond.", true, "Try the capture again.");
  }
  if (err instanceof Anthropic.APIConnectionError) {
    return new AppError("anthropic_unreachable", 502, "The backend could not reach the Claude API.", true, "Check the Mac's internet connection.");
  }
  if (err instanceof Anthropic.AuthenticationError) {
    return new AppError(
      "anthropic_auth",
      502,
      `Anthropic rejected the API key: ${upstreamMessage(err)}`,
      false,
      "Put a valid key in backend/.env (ANTHROPIC_API_KEY) and restart the backend.",
    );
  }
  if (err instanceof Anthropic.PermissionDeniedError) {
    return new AppError("anthropic_permission", 502, `Anthropic denied the request: ${upstreamMessage(err)}`, false, "Check that the key's workspace can use this model.");
  }
  if (err instanceof Anthropic.RateLimitError) {
    return new AppError("anthropic_rate_limit", 429, "Claude API rate limit reached.", true, "Wait a few seconds and capture again.");
  }
  if (err instanceof Anthropic.APIError) {
    const message = upstreamMessage(err);
    const type = (err as { type?: string }).type;
    if (err.status === 402 || type === "billing_error" || /credit balance/i.test(message)) {
      return new AppError("anthropic_credit", 502, `Anthropic account problem: ${message}`, false, "Add API credit in the Claude Console (Plans & Billing).");
    }
    if (err.status === 529 || type === "overloaded_error") {
      return new AppError("anthropic_overloaded", 503, "Claude is temporarily overloaded.", true, "Try again in a moment.");
    }
    if (err.status !== undefined && err.status >= 500) {
      return new AppError("anthropic_server", 502, `Claude API error (${err.status}).`, true, "Try again in a moment.");
    }
    return new AppError("anthropic_bad_request", 502, `Claude rejected the request: ${message}`, false);
  }
  return new AppError("internal", 500, "Unexpected backend error.", true);
}
