/** ALB / container health check: 200 when the Next.js server is up. No dependencies, no auth. */
export const dynamic = "force-dynamic";

export function GET(): Response {
  return new Response("ok", { status: 200, headers: { "Cache-Control": "no-store" } });
}

export function HEAD(): Response {
  return new Response(null, { status: 200, headers: { "Cache-Control": "no-store" } });
}
