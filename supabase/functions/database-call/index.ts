import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

// database-call - the only place a customer's sign-in key is ever used.
//
// WHY THIS EXISTS. The floor used to send the customer's key in a pg_net
// Authorization header. Every login role on this database can read
// net.http_request_queue and net._http_response - supabase_admin grants that to
// PUBLIC and postgres cannot revoke it - so the key that opens a customer's
// database was readable by roles that are meant to see almost nothing.
// Now the floor sends only a single-use ticket. This function redeems the ticket
// (which atomically marks it TAKEN), reads the sealed key, and makes the call,
// so no secret ever enters the database's mail queue. See migrations/0159.
//
// TWO KINDS OF CALL, and the difference is the whole product promise:
//   look  -> /database/query/read-only, which runs as supabase_read_only_user.
//            Used for the x-ray. It cannot write anything, ever.
//   place -> /database/query, which can write. Used ONLY to fit and remove
//            GuardOps' own alarms.
// A caller must say which. There is no default.

const db = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
);

async function secret(name: string): Promise<string | null> {
  const { data } = await db.rpc("gops_secret_read", { p_name: name });
  return (data as string) ?? null;
}

function say(status: number, body: Record<string, unknown>) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return say(405, { ok: false, why: "post only" });

  let ticket = "";
  try {
    const body = await req.json();
    ticket = String(body?.ticket ?? "");
  } catch {
    return say(400, { ok: false, why: "body must be json" });
  }

  if (!/^[0-9a-f]{64}$/.test(ticket)) {
    return say(400, { ok: false, why: "that is not a ticket" });
  }

  const { data: row } = await db.rpc("gops_ticket_take", { p_token: ticket });
  if (!row) return say(404, { ok: false, why: "that ticket is spent or unknown" });

  const secretName = String(row?.secret_name ?? "");
  const projectRef = String(row?.project_ref ?? "");
  const kind = String(row?.kind ?? "");
  const ask = String(row?.ask ?? "");

  if (!/^SUPABASE_OAUTH_TOKEN_[0-9]+(_[A-Za-z0-9_-]{1,32})?$/.test(secretName)) {
    return say(400, { ok: false, why: "that is not a sign-in secret name" });
  }
  // Twenty lowercase letters or digits and nothing else, so the ref cannot
  // steer the request to a different path with the customer's key attached.
  if (!/^[a-z0-9]{20}$/.test(projectRef)) {
    return say(400, { ok: false, why: "that is not a project ref" });
  }
  if (kind !== "look" && kind !== "place") {
    return say(400, { ok: false, why: "kind must be look or place" });
  }
  if (!ask.trim()) {
    return say(400, { ok: false, why: "nothing to run" });
  }

  const token = await secret(secretName);
  if (!token) return say(404, { ok: false, why: "no sign-in sealed under that name" });

  let accessToken = "";
  try {
    accessToken = String(JSON.parse(token)?.access_token ?? "");
  } catch {
    return say(500, { ok: false, why: "the sealed sign-in is not readable" });
  }
  if (!accessToken) return say(500, { ok: false, why: "the sealed sign-in has no key" });

  const path = kind === "look"
    ? `https://api.supabase.com/v1/projects/${projectRef}/database/query/read-only`
    : `https://api.supabase.com/v1/projects/${projectRef}/database/query`;

  let res: Response;
  try {
    res = await fetch(path, {
      method: "POST",
      headers: {
        authorization: `Bearer ${accessToken}`,
        "content-type": "application/json",
      },
      body: JSON.stringify({ query: ask }),
    });
  } catch (e) {
    return say(200, { ok: false, why: `could not reach supabase: ${String(e).slice(0, 200)}` });
  }

  const text = await res.text();

  if (!res.ok) {
    return say(200, {
      ok: false,
      status: res.status,
      why: text.slice(0, 400),
      // 401 means the key is dead; the floor turns that into a renewal.
      key_is_dead: res.status === 401,
    });
  }

  // The rows go back as text. They are the database's SHAPE, never its rows:
  // what is returned is whatever the floor asked for, and the floor only ever
  // asks the catalog.
  return say(200, { ok: true, rows: text });
});
