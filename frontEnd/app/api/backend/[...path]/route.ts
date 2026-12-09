import { NextRequest, NextResponse } from "next/server";
import {
  isIdempotent,
  markFailure,
  markSuccess,
  orderedUpstreams,
  parseBackendUrls,
  wasNotSent,
} from "@/lib/backend-upstreams";

/** Avoid stale dashboard/report data when query string (month, year, etc.) changes. */
export const dynamic = "force-dynamic";

/** Backend routes live under this prefix (matches Express app). */
const API_V1_PREFIX = "/api/v1";

const HOP_BY_HOP = new Set([
  "connection",
  "keep-alive",
  "proxy-authenticate",
  "proxy-authorization",
  "te",
  "trailers",
  "transfer-encoding",
  "upgrade",
  "host",
]);

function buildTarget(base: string, pathSegments: string[], search: string): string {
  const rest = pathSegments.length > 0 ? pathSegments.join("/") : "";
  const path = rest ? `${API_V1_PREFIX}/${rest}` : API_V1_PREFIX;
  return `${base}${path}${search}`;
}

function forwardRequestHeaders(req: NextRequest): Headers {
  const out = new Headers();
  req.headers.forEach((value, key) => {
    const k = key.toLowerCase();
    if (!HOP_BY_HOP.has(k)) out.set(key, value);
  });
  out.delete("content-length");
  return out;
}

function forwardResponseHeaders(upstream: Response): Headers {
  const out = new Headers();
  const pass = ["content-type", "content-disposition", "cache-control", "location"];
  for (const name of pass) {
    const v = upstream.headers.get(name);
    if (v) out.set(name, v);
  }
  const getSetCookie = (upstream.headers as Headers & { getSetCookie?: () => string[] }).getSetCookie?.();
  if (getSetCookie?.length) {
    for (const c of getSetCookie) {
      out.append("set-cookie", c);
    }
  }
  return out;
}

/** Upstream answered but cannot serve: safe to try the next address for idempotent requests. */
const RETRY_STATUSES = new Set([502, 503, 504]);

async function proxy(req: NextRequest, pathSegments: string[]): Promise<NextResponse> {
  const url = new URL(req.url);
  const bases = parseBackendUrls();
  if (bases.length === 0) {
    return NextResponse.json(
      {
        success: false,
        message: "API proxy misconfigured: set BACKEND_INTERNAL_URL (or BACKEND_INTERNAL_URLS) on the Next.js server.",
      },
      { status: 503 }
    );
  }

  const method = req.method;
  const headers = forwardRequestHeaders(req);
  const multi = bases.length > 1;

  const init: RequestInit = {
    method,
    headers,
    cache: "no-store",
    // Pass through 302/303 (OIDC login/callback) — do not follow upstream redirects.
    redirect: "manual",
  };

  if (method !== "GET" && method !== "HEAD") {
    if (multi) {
      // A stream can only be sent once; buffer it so the same body can go to the next address.
      init.body = await req.arrayBuffer();
    } else if (req.body) {
      init.body = req.body;
      (init as RequestInit & { duplex?: string }).duplex = "half";
    }
  }

  const candidates = orderedUpstreams(bases);
  let upstream: Response | null = null;
  for (let i = 0; i < candidates.length; i++) {
    const last = i === candidates.length - 1;
    try {
      const res = await fetch(buildTarget(candidates[i]!, pathSegments, url.search), init);
      if (RETRY_STATUSES.has(res.status)) markFailure(candidates[i]!);
      else markSuccess(candidates[i]!);
      if (!last && isIdempotent(method) && RETRY_STATUSES.has(res.status)) {
        await res.body?.cancel();
        continue;
      }
      upstream = res;
      break;
    } catch (err) {
      markFailure(candidates[i]!);
      // Never reached a backend: any method may move on. Otherwise (reset mid-request) only idempotent ones.
      const retryable = wasNotSent(err) || isIdempotent(method);
      if (last || !retryable) break;
    }
  }

  if (!upstream) {
    return NextResponse.json(
      { success: false, message: "Could not reach backend (BACKEND_INTERNAL_URL)." },
      { status: 502 }
    );
  }

  return new NextResponse(upstream.body, {
    status: upstream.status,
    statusText: upstream.statusText,
    headers: forwardResponseHeaders(upstream),
  });
}

type Ctx = { params: { path: string[] } };

export async function GET(req: NextRequest, ctx: Ctx) {
  return proxy(req, ctx.params.path ?? []);
}

export async function POST(req: NextRequest, ctx: Ctx) {
  return proxy(req, ctx.params.path ?? []);
}

export async function PUT(req: NextRequest, ctx: Ctx) {
  return proxy(req, ctx.params.path ?? []);
}

export async function PATCH(req: NextRequest, ctx: Ctx) {
  return proxy(req, ctx.params.path ?? []);
}

export async function DELETE(req: NextRequest, ctx: Ctx) {
  return proxy(req, ctx.params.path ?? []);
}
