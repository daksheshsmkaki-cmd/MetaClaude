// End-to-end check against a running backend: posts the fixture image and prints the answer.
// Usage: npm run smoke [-- <baseUrl> <imagePath>]
import { readFileSync } from "node:fs";

const base = process.argv[2] ?? `http://127.0.0.1:${process.env.PORT ?? 3001}`;
const imagePath = process.argv[3] ?? "fixtures/biology-question.jpg";
const token = process.env.APP_AUTH_TOKEN;
if (!token) throw new Error("APP_AUTH_TOKEN missing (run via npm run smoke so .env is loaded)");

const health = await (await fetch(`${base}/health`)).json();
console.log("health:", health);

const started = Date.now();
const res = await fetch(`${base}/v1/analyze`, {
  method: "POST",
  headers: { authorization: `Bearer ${token}`, "content-type": "image/jpeg", "x-answer-mode": "short" },
  body: new Uint8Array(readFileSync(imagePath)),
});
const json = await res.json();
console.log(`status ${res.status} in ${Date.now() - started} ms`);
console.log(JSON.stringify(json, null, 2));
process.exit(res.ok ? 0 : 1);
