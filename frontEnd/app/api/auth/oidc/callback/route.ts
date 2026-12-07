import { type NextRequest, NextResponse } from "next/server";
import { orderedUpstreams, parseBackendUrls, wasNotSent } from "@/lib/backend-upstreams";

export const dynamic = "force-dynamic";

/**
 * Passthrough: forward the SSO provider's OIDC callback to the backend.
 *
 * The SSO provider is configured with redirect URI:
 *   https://<host>/api/auth/oidc/callback
 * which lands here. We forward it to the backend as if it came through the
 * standard /api/backend proxy path, preserving all query parameters
 * (code, state, code_verifier) and cookies so the backend can complete
 * the PKCE token exchange and set auth cookies.
 */
export async function GET(req: NextRequest): Promise<NextResponse> {
  const bases = parseBackendUrls();
  if (bases.length === 0) {
    return NextResponse.json(
      { success: false, message: "BACKEND_INTERNAL_URL (or BACKEND_INTERNAL_URLS) is not set." },
      { status: 503 }
    );
  }

  const url = new URL(req.url);
  const forwardHeaders = new Headers();
  req.headers.forEach((value, key) => {
    const k = key.toLowerCase();
    if (k === "host" || k === "connection" || k === "transfer-encoding") return;
    forwardHeaders.set(key, value);
  });

  // HA: try each backend address; the callback is a GET, so moving to the next one after a connect failure is safe.
  let upstream: Response | null = null;
  for (const base of orderedUpstreams(bases)) {
    try {
      upstream = await fetch(`${base}/api/v1/auth/oidc/callback${url.search}`, {
        method: "GET",
        headers: forwardHeaders,
        redirect: "manual",
        cache: "no-store",
      });
      break;
    } catch (err) {
      if (!wasNotSent(err) && bases.length === 1) break;
    }
  }
  if (!upstream) {
    return NextResponse.json({ success: false, message: "Could not reach backend." }, { status: 502 });
  }

  const outHeaders = new Headers();
  const passThrough = ["content-type", "location", "cache-control", "set-cookie"];
  for (const name of passThrough) {
    const v = upstream.headers.get(name);
    if (v) outHeaders.set(name, v);
  }
  const setCookies = (
    upstream.headers as Headers & { getSetCookie?: () => string[] }
  ).getSetCookie?.();
  if (setCookies?.length) {
    for (const c of setCookies) outHeaders.append("set-cookie", c);
  }

  return new NextResponse(upstream.body, {
    status: upstream.status,
    statusText: upstream.statusText,
    headers: outHeaders,
  });
}
