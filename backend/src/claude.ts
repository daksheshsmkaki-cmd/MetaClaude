import Anthropic from "@anthropic-ai/sdk";
import type { Config } from "./config.js";
import { AppError, mapAnthropicError } from "./errors.js";
import {
  type AnswerMode,
  type ConfidenceLevel,
  type LegibilityIssue,
  type ModelAnswer,
  type ModelVerdict,
  RESPONSE_SCHEMA,
  type Status,
  SYSTEM_PROMPT,
  USER_INSTRUCTION,
  VERIFY_SCHEMA,
  type VerifyVerdict,
  persistentRetakeGuidance,
  toSpeakable,
  verifyInstruction,
} from "./prompt.js";

export type ImageMediaType = "image/jpeg" | "image/png";

export interface AnalysisResult {
  status: Status;
  /** Text shown in the app (the spoken text, plus explanation in the richer modes). */
  answer: string;
  /** Exactly what is read aloud. */
  spokenText: string;
  answerKey: string | null;
  retakeReason: string | null;
  confidenceLevel: ConfidenceLevel | null;
  issues: LegibilityIssue[];
  /** "skipped" | "agreed" | "disagreed" — the second-pass check. */
  verification: "skipped" | "agreed" | "disagreed";
  /** Why the server overrode the model's own status, if it did. */
  gateNote: string | null;
  mode: AnswerMode;
  model: string;
  mock: boolean;
  stopReason: string | null;
  usage?: { inputTokens: number; outputTokens: number };
  latencyMs: number;
  diagnostics?: { upstreamError: { code: string; message: string } };
}

/** The slice of the SDK this module uses, so tests can inject a fake. */
export interface MessagesClient {
  beta: { messages: { create: Anthropic["beta"]["messages"]["create"] } };
}

export function createClient(config: Config): MessagesClient {
  return new Anthropic({
    apiKey: config.anthropicApiKey,
    timeout: config.requestTimeoutMs,
    // The SDK retries 408/409/429/5xx and connection errors with backoff.
    maxRetries: config.maxRetries,
  });
}

/** Sniffs magic bytes; the Content-Type header alone is not trusted. */
export function detectImageType(data: Buffer): ImageMediaType | null {
  if (data.length >= 3 && data[0] === 0xff && data[1] === 0xd8 && data[2] === 0xff) return "image/jpeg";
  if (
    data.length >= 8 &&
    data.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))
  ) {
    return "image/png";
  }
  return null;
}

export function mockResult(mode: AnswerMode, model: string, upstream?: AppError): AnalysisResult {
  const answer =
    "This is a mock response from the MetaClaude backend, not from Claude. " +
    (upstream ? "The real Claude call failed; see diagnostics in the app." : "Mock mode is enabled.");
  return {
    status: "answer",
    answer,
    spokenText: answer,
    answerKey: null,
    retakeReason: null,
    confidenceLevel: null,
    issues: [],
    verification: "skipped",
    gateNote: null,
    mode,
    model: `mock (${model})`,
    mock: true,
    stopReason: null,
    latencyMs: 0,
    ...(upstream ? { diagnostics: { upstreamError: { code: upstream.code, message: upstream.message } } } : {}),
  };
}

const RETAKE_FALLBACK = "I can't read the question clearly. Please take another picture.";
const UNCERTAIN_FALLBACK = "The question is readable, but I can't determine a reliable answer from what's visible.";

/** Validates the structured output; anything malformed is treated as unusable, never as an answer. */
export function parseVerdict(text: string): ModelVerdict | null {
  let raw: unknown;
  try {
    raw = JSON.parse(text);
  } catch {
    return null;
  }
  const v = raw as Partial<ModelVerdict>;
  const l = v?.legibility;
  const answerOk = (a: Partial<ModelAnswer>) =>
    typeof a === "object" &&
    a !== null &&
    typeof a.question_label === "string" &&
    typeof a.answer_key === "string" &&
    typeof a.choice_text === "string" &&
    typeof a.matches_visible_choice === "boolean" &&
    (a.confidence_level === "high" || a.confidence_level === "medium" || a.confidence_level === "low") &&
    typeof a.brief_explanation === "string";
  const ok =
    typeof v === "object" &&
    v !== null &&
    (v.status === "answer" || v.status === "retake" || v.status === "uncertain") &&
    Array.isArray(v.answers) &&
    v.answers.every(answerOk) &&
    typeof v.retake_reason === "string" &&
    typeof v.uncertainty_reason === "string" &&
    typeof l === "object" &&
    l !== null &&
    typeof l.question_readable === "boolean" &&
    typeof l.choices_readable === "boolean" &&
    Array.isArray(l.issues);
  return ok ? (v as ModelVerdict) : null;
}

export interface Decision {
  status: Status;
  spokenText: string;
  displayText: string;
  /** The answers that will be spoken. */
  answers: ModelAnswer[];
  retakeReason: string | null;
  gateNote: string | null;
}

/** An answer is speakable only if it names a visible option and isn't a guess. */
export function isSpeakable(a: ModelAnswer): boolean {
  return a.answer_key.trim() !== "" && a.matches_visible_choice && a.confidence_level !== "low";
}

/**
 * Turns the model's verdict into what is spoken. Practical bar: answer whatever was read with
 * reasonable confidence; ask for a retake only when nothing usable could be read.
 * Spoken text is assembled from fixed fields here, so no reasoning ever reaches the speaker.
 */
export function decide(v: ModelVerdict, mode: AnswerMode, consecutiveRetakes: number): Decision {
  const speakable = v.answers.filter(isSpeakable);
  let status: Status = v.status;
  let gateNote: string | null = null;

  if (status === "answer" && speakable.length === 0) {
    const guessedOnly = v.answers.some((a) => a.answer_key.trim() !== "");
    status = guessedOnly ? "uncertain" : "retake";
    gateNote = guessedOnly ? "Only low-confidence or non-matching answers." : "Answer status with no answers.";
  }
  if (gateNote === null && status === "answer" && speakable.length < v.answers.length) {
    gateNote = `Skipped ${v.answers.length - speakable.length} low-confidence answer(s).`;
  }

  if (status === "retake") {
    let reason = toSpeakable(v.retake_reason) || RETAKE_FALLBACK;
    if (!/again|another|retake|re-take|capture|picture|try/i.test(reason)) reason += " Please take another picture.";
    // Retakes counted by the app *before* this one; this would be the third in a row or later.
    const spoken = consecutiveRetakes >= 2 ? `${reason} ${persistentRetakeGuidance(v.legibility.issues)}` : reason;
    return { status, spokenText: spoken, displayText: spoken, answers: [], retakeReason: reason, gateNote };
  }
  if (status === "uncertain") {
    const reason = toSpeakable(v.uncertainty_reason) || UNCERTAIN_FALLBACK;
    return { status, spokenText: reason, displayText: reason, answers: [], retakeReason: null, gateNote };
  }

  const spokenText = speakAnswers(speakable, mode);
  return { status, spokenText, displayText: spokenText, answers: speakable, retakeReason: null, gateNote };
}

/** "The answer is C, mitochondrion." or "Question 14: C, two. Question 15: E, …" */
export function speakAnswers(answers: ModelAnswer[], mode: AnswerMode): string {
  const one = (a: ModelAnswer) => {
    const key = toSpeakable(a.answer_key).replace(/[.)]+$/, "");
    const text = toSpeakable(a.choice_text).replace(/[.]+$/, "");
    return text && text.toLowerCase() !== key.toLowerCase() ? `${key}, ${text}` : key;
  };
  const why = (a: ModelAnswer) => {
    const b = toSpeakable(a.brief_explanation).replace(/[.]+$/, "");
    if (!b || mode === "answer_only") return "";
    return /^because\b/i.test(b) ? `, ${b[0]!.toLowerCase()}${b.slice(1)}` : `. ${b}`;
  };
  if (answers.length === 1) return `The answer is ${one(answers[0]!)}${why(answers[0]!)}.`;
  return answers
    .map((a, i) => `${a.question_label ? `Question ${toSpeakable(a.question_label)}` : `Question ${i + 1}`}: ${one(a)}${why(a)}.`)
    .join(" ");
}

function textOf(response: Anthropic.Beta.BetaMessage): string {
  return response.content
    .filter((block): block is Anthropic.Beta.BetaTextBlock => block.type === "text")
    .map((block) => block.text)
    .join("")
    .trim();
}

function imageBlock(image: Buffer, mediaType: ImageMediaType): Anthropic.Beta.BetaImageBlockParam {
  return { type: "image", source: { type: "base64", media_type: mediaType, data: image.toString("base64") } };
}

async function call(
  client: MessagesClient,
  config: Config,
  content: Anthropic.Beta.BetaContentBlockParam[],
  schema: Record<string, unknown>,
  signal?: AbortSignal,
): Promise<Anthropic.Beta.BetaMessage> {
  try {
    return await client.beta.messages.create(
      {
        model: config.model,
        // Headroom for adaptive thinking, which counts toward max_tokens; the visible JSON is small.
        max_tokens: 16000,
        system: SYSTEM_PROMPT,
        // Adaptive thinking stays internal (never returned or spoken); effort trades depth for latency.
        output_config: { effort: config.effort, format: { type: "json_schema", schema } },
        // On a safety-classifier decline, retry server-side on Anthropic's recommended model.
        betas: ["server-side-fallback-2026-07-01"],
        fallbacks: "default",
        messages: [{ role: "user", content }],
      },
      { signal },
    );
  } catch (err) {
    throw mapAnthropicError(err);
  }
}

export async function analyzeImage(
  client: MessagesClient,
  config: Config,
  image: Buffer,
  mediaType: ImageMediaType,
  mode: AnswerMode,
  consecutiveRetakes = 0,
  signal?: AbortSignal,
): Promise<AnalysisResult> {
  const started = Date.now();
  const response = await call(client, config, [imageBlock(image, mediaType), { type: "text", text: USER_INSTRUCTION }], RESPONSE_SCHEMA, signal);

  if (response.stop_reason === "refusal") {
    throw new AppError("refused", 422, "Claude declined to answer this image.", false, "Try a different image.");
  }
  const text = textOf(response);
  if (!text) {
    throw new AppError("empty_response", 502, "Claude returned an empty response.", true, "Capture the image again.");
  }
  const verdict = parseVerdict(text);
  if (!verdict) {
    // Never speak an answer we could not validate.
    throw new AppError("invalid_model_output", 502, "Claude's response didn't match the expected format.", true, "Capture the image again.");
  }

  let decision = decide(verdict, mode, consecutiveRetakes);
  let verification: AnalysisResult["verification"] = "skipped";
  let usage = { inputTokens: response.usage.input_tokens, outputTokens: response.usage.output_tokens };

  // Targeted second pass, only for answers that aren't already high-confidence (at most 3).
  const toVerify = decision.answers.filter((a) => config.verifyPass === "always" || (config.verifyPass === "auto" && a.confidence_level !== "high")).slice(0, 3);
  if (decision.status === "answer" && toVerify.length > 0) {
    const checks = await Promise.all(
      toVerify.map((a) => call(client, config, [imageBlock(image, mediaType), { type: "text", text: verifyInstruction(a) }], VERIFY_SCHEMA, signal)),
    );
    const rejected = new Set<ModelAnswer>();
    checks.forEach((check, i) => {
      usage = { inputTokens: usage.inputTokens + check.usage.input_tokens, outputTokens: usage.outputTokens + check.usage.output_tokens };
      let v: VerifyVerdict | null = null;
      try {
        v = JSON.parse(textOf(check)) as VerifyVerdict;
      } catch {
        v = null;
      }
      const norm = (k: string) => k.trim().toLowerCase().replace(/[^a-z0-9]/g, "");
      const agrees = v !== null && v.supported === true && norm(v.answer_key) === norm(toVerify[i]!.answer_key);
      if (!agrees) rejected.add(toVerify[i]!);
    });
    verification = rejected.size === 0 ? "agreed" : "disagreed";
    const kept = decision.answers.filter((a) => !rejected.has(a));
    if (kept.length === 0) {
      // Disagreement on a hard-to-read photo is a reading problem, not an ambiguous question.
      const readingProblem = verdict.legibility.issues.some((i) => i !== "no_question");
      decision = readingProblem
        ? {
            status: "retake",
            spokenText: "I'm not sure I read that correctly. Move a little closer, hold still, and try again.",
            displayText: "I'm not sure I read that correctly. Move a little closer, hold still, and try again.",
            answers: [],
            retakeReason: "Second check disagreed on a hard-to-read image.",
            gateNote: "Verification pass disagreed.",
          }
        : {
            status: "uncertain",
            spokenText: "I'm not confident enough in an answer to this one. The question may be ambiguous.",
            displayText: "I'm not confident enough in an answer to this one. The question may be ambiguous.",
            answers: [],
            retakeReason: null,
            gateNote: "Verification pass disagreed.",
          };
    } else if (rejected.size > 0) {
      const text = speakAnswers(kept, mode);
      decision = { ...decision, spokenText: text, displayText: text, answers: kept, gateNote: `Verification dropped ${rejected.size} answer(s).` };
    }
  }

  const confidenceOrder: ConfidenceLevel[] = ["low", "medium", "high"];
  const lowest = decision.answers.map((a) => a.confidence_level).sort((a, b) => confidenceOrder.indexOf(a) - confidenceOrder.indexOf(b))[0];

  return {
    status: decision.status,
    answer: decision.displayText,
    spokenText: decision.spokenText,
    answerKey: decision.status === "answer" ? decision.answers.map((a) => (a.question_label ? `${a.question_label}:${a.answer_key}` : a.answer_key)).join(", ") : null,
    retakeReason: decision.retakeReason,
    confidenceLevel: lowest ?? null,
    issues: verdict.legibility.issues,
    verification,
    gateNote: decision.gateNote,
    mode,
    model: response.model,
    mock: false,
    stopReason: response.stop_reason,
    usage,
    latencyMs: Date.now() - started,
  };
}
