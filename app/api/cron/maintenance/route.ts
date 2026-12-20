import { createHash, timingSafeEqual } from "node:crypto";
import { NextResponse } from "next/server";
import { db, isDbConfigured } from "@/lib/db";
import { failureKind, redact } from "@/lib/log";

/**
 * GET /api/cron/maintenance — called by Vercel Cron (schedule in vercel.json).
 *
 * Vercel sends `Authorization: Bearer <CRON_SECRET>`. Without CRON_SECRET the
 * route does not exist (404), so it can never be called anonymously. Every job
 * here is idempotent, so a retried or doubled invocation is harmless.
 *
 * Jobs:
 *   - chat_sweep(): closes support chats past their reply window. The chat
 *     widget and the admin panel already call it while they are open; the
 *     cron makes sure nothing stays "open" for days when nobody looks.
 */
export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const NO_STORE = { "Cache-Control": "no-store" } as const;

function cronSecret(): string | null {
  const secret = process.env.CRON_SECRET?.trim();
  return secret && secret.length >= 16 ? secret : null;
}

/** Constant-time comparison of the whole header (hashing equalises lengths). */
function authorised(header: string | null, secret: string): boolean {
  if (!header) return false;
  const digest = (value: string) => createHash("sha256").update(value).digest();
  return timingSafeEqual(digest(header), digest(`Bearer ${secret}`));
}

export async function GET(req: Request) {
  const secret = cronSecret();
  if (!secret) return new NextResponse("Not found", { status: 404, headers: NO_STORE });

  if (!authorised(req.headers.get("authorization"), secret)) {
    return NextResponse.json({ ok: false, message: "unauthorised" }, { status: 401, headers: NO_STORE });
  }

  if (!isDbConfigured()) {
    return NextResponse.json({ ok: false, message: "database not configured" }, { status: 503, headers: NO_STORE });
  }

  const started = Date.now();
  const jobs: Record<string, { ok: boolean; result?: unknown; error?: string }> = {};

  try {
    const { data, error } = await db().rpc("chat_sweep");
    if (error) throw error;
    jobs.chat_sweep = { ok: true, result: data };
  } catch (error) {
    /* Details go to the server log only; the response names the kind. */
    console.error("[cron] chat_sweep failed:", redact(error));
    jobs.chat_sweep = { ok: false, error: failureKind(error) };
  }

  const allOk = Object.values(jobs).every((job) => job.ok);
  return NextResponse.json(
    { ok: allOk, ms: Date.now() - started, jobs },
    { status: allOk ? 200 : 500, headers: NO_STORE }
  );
}
