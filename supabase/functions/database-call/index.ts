import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

// database-call - the only place a customer's sign-in key is ever used.
//
// WHY THIS EXISTS. The floor used to send the customer's key in a pg_net
// Authorization header. Every login role on this database can read
// net.http_request_queue and net._http_response - supabase_admin grants that to
// PUBLIC and postgres cannot revoke it - so the key that opens a customer's
// database was readable by roles that are meant to see almost nothing.
// Now the floor sends only the NAME of the sealed key. This function fetches
// the key itself and makes the call, so the key never enters the database's
// mail queue at all. See migrations/0138.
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

function sameKey(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return say(405, { ok: false, why: "post only" });

  const expected = await secret("GUARDOPS_REFRESH_KEY");
  const given = req.headers.get("x-guardops-refresh-key") ?? "";
  if (!expected || !sameKey(expected, given)) return say(401, { ok: false, why: "no" });

  let secretName = "", projectRef = "", kind = "", sql = "";
  try {
    const body = await req.json();
    secretName = String(body?.secret_name ?? "");
    projectRef = String(body?.project_ref ?? "");
    kind = String(body?.kind ?? "");
    sql = String(body?.sql ?? "");
  } catch {
    return say(400, { ok: false, why: "body must be json" });
  }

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
  if (!sql.trim()) {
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
      body: JSON.stringify({ query: sql }),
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
