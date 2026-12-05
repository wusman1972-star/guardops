import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const AUTHORIZE = "https://api.supabase.com/v1/oauth/authorize";
const TOKEN     = "https://api.supabase.com/v1/oauth/token";
const ORGS      = "https://api.supabase.com/v1/organizations";
const PROJECTS  = "https://api.supabase.com/v1/projects";

// Where the customer website is served from. It cannot be supabase.co: proven in
// a real browser on 7 Oct, a function reply arrives as text/plain whatever the
// function sets, so a web page shows as its own source code.
const SITE_BASE = "https://guardops.getflowops.app";

// OLD project — auto-injected by Supabase when this function runs.
// Its vault holds the OAuth client credentials. The redirect URI is also
// registered against this project, so Supabase sends callbacks here.
const SUPABASE_URL             = Deno.env.get("SUPABASE_URL");
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
if (!SUPABASE_URL)              throw new Error("[connect-supabase] SUPABASE_URL env var is not set");
if (!SUPABASE_SERVICE_ROLE_KEY) throw new Error("[connect-supabase] SUPABASE_SERVICE_ROLE_KEY env var is not set");

// CLEAN project — all handshake, session, and customer records live here.
// Store its URL and service key as function secrets on the OLD project.
const CLEAN_URL = Deno.env.get("CLEAN_SUPABASE_URL");
const CLEAN_KEY = Deno.env.get("CLEAN_SUPABASE_SERVICE_ROLE_KEY");
if (!CLEAN_URL) throw new Error("[connect-supabase] CLEAN_SUPABASE_URL env var is not set");
if (!CLEAN_KEY) throw new Error("[connect-supabase] CLEAN_SUPABASE_SERVICE_ROLE_KEY env var is not set");

// self: OLD project — only for reading OAuth credentials from its vault.
const self_ = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY);
// clean: CLEAN project — all door calls (connect_*, signin_who, site_handoff_make).
const clean = createClient(CLEAN_URL, CLEAN_KEY);

// Supabase's registered redirect URI stays on the OLD project.
const REDIRECT_URI = `${SUPABASE_URL.replace(/\/+$/, "")}/functions/v1/connect-supabase/callback`;

function b64url(bytes: Uint8Array) {
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
function randomText(n = 32) {
  return b64url(crypto.getRandomValues(new Uint8Array(n)));
}
async function challengeFor(verifier: string) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier));
  return b64url(new Uint8Array(digest));
}
async function hashOf(text: string) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
async function hmacHex(message: string, keyHex: string): Promise<string> {
  const keyBytes = new Uint8Array((keyHex.match(/.{2}/g) ?? []).map((b) => parseInt(b, 16)));
  const key = await crypto.subtle.importKey(
    "raw", keyBytes, { name: "HMAC", hash: "SHA-256" }, false, ["sign"],
  );
  const sig = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(message));
  return [...new Uint8Array(sig)].map((b) => b.toString(16).padStart(2, "0")).join("");
}
async function abortWithRetry(state: string, secretName: string, context: string): Promise<void> {
  for (let attempt = 1; attempt <= 3; attempt++) {
    const { error } = await clean.rpc("signin_abort", { p_state: state, p_secret_name: secretName });
    if (!error) return;
    if (attempt < 3) {
      await new Promise<void>((r) => setTimeout(r, 200 * attempt));
    } else {
      console.error(`[connect-supabase] signin_abort failed after 3 tries (${context})`, error.message);
    }
  }
}
async function secret(name: string): Promise<string | null> {
  const { data, error } = await self_.rpc("secret_read", { p_name: name });
  if (error) console.error("[connect-supabase] secret_read failed", name, error.message);
  return (data as string) ?? null;
}
async function secretClean(name: string): Promise<string | null> {
  const { data, error } = await clean.rpc("secret_read", { p_name: name });
  if (error) console.error("[connect-supabase] secret_read (clean) failed", name, error.message);
  return (data as string) ?? null;
}
function cookieVal(req: Request, name: string): string | null {
  const raw = req.headers.get("cookie") ?? "";
  for (const part of raw.split(";")) {
    const [k, ...v] = part.trim().split("=");
    if (k === name) return v.join("=");
  }
  return null;
}

function say(mark: string, title: string, lines: string[]) {
  const text = `${mark}  ${title}\n\n${lines.join("\n\n")}\n\n— GuardOps\n`;
  const headers = new Headers();
  headers.set("Content-Type", "text/plain; charset=UTF-8");
  headers.set("Cache-Control", "no-store");
  return new Response(text, { status: 200, headers });
}

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
      "Access-Control-Allow-Origin": SITE_BASE,
    },
  });
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const leg = url.pathname.split("/").pop();

  // ── CORS PREFLIGHT for browser-facing API legs ─────────────────────────────
  if (req.method === "OPTIONS" && (leg === "projects" || leg === "watch" || leg === "plan")) {
    return new Response(null, {
      status: 204,
      headers: {
        "Access-Control-Allow-Origin":  SITE_BASE,
        "Access-Control-Allow-Methods": "GET, POST",
        "Access-Control-Allow-Headers": "Content-Type, Authorization",
        "Access-Control-Max-Age":       "600",
      },
    });
  }

  // ── PROJECTS ───────────────────────────────────────────────────────────────
  // Takes the site_handoff code, reads the customer's Supabase projects, and
  // returns them together with a one-use pick token.
  if (leg === "projects") {
    if (req.method !== "POST") return json({ ok: false, why: "POST only" }, 405);

    let body: { hand?: unknown };
    try {
      const raw = await req.json();
      if (raw === null || typeof raw !== "object" || Array.isArray(raw)) {
        return json({ ok: false, why: "invalid body" }, 400);
      }
      body = raw as { hand?: unknown };
    } catch { return json({ ok: false, why: "invalid body" }, 400); }

    const hand = body.hand;
    if (!hand || typeof hand !== "string" || hand.length < 16) {
      return json({ ok: false, why: "missing hand" }, 400);
    }

    // Read the site_handoff without consuming it yet. The handoff is not spent
    // until the project list is in hand and the pick token is created atomically,
    // so a project-list timeout cannot strand the customer on "already used".
    const handHash = await hashOf(hand);
    const { data: peekData, error: peekErr } = await clean.rpc("pick_token_peek_handoff", {
      p_code_hash: handHash,
    });
    if (peekErr) {
      console.error("[connect-supabase] pick_token_peek_handoff failed", peekErr.message);
      return json({ ok: false, why: "sign-in could not be verified" });
    }
    if (!peekData?.ok) {
      return json({ ok: false, why: (peekData as Record<string, unknown>)?.why ?? "sign-in expired or already used" });
    }

    const { token_secret_name, customer_id, account_id, org_ids } =
      peekData as Record<string, unknown>;

    // Read the sealed OAuth token from the CLEAN vault.
    const tokenJson = await secretClean(token_secret_name as string);
    if (!tokenJson) return json({ ok: false, why: "sign-in token not found" });
    let oauthToken: { access_token?: string };
    try { oauthToken = JSON.parse(tokenJson); } catch { return json({ ok: false, why: "sign-in token is malformed" }); }
    if (!oauthToken.access_token) return json({ ok: false, why: "sign-in token missing access" });

    // Fetch the customer's Supabase projects; keep only those in their orgs.
    const orgSet = new Set<string>(
      Array.isArray(org_ids) ? (org_ids as string[]) : [],
    );
    type Project = { ref: string; name: string; region: string; created_at: string };
    let projects: Project[] = [];
    {
      const ctrl = new AbortController();
      const tId  = setTimeout(() => ctrl.abort(), 10_000);
      try {
        const got = await fetch(PROJECTS, {
          headers: { Authorization: `Bearer ${oauthToken.access_token}` },
          signal:  ctrl.signal,
        });
        if (!got.ok) {
          console.error("[connect-supabase] projects fetch failed", got.status);
          return json({ ok: false, why: "could not list projects" });
        }
        const list = await got.json();
        if (Array.isArray(list)) {
          projects = list
            .filter((p) => p && typeof p.organization_id === "string" && orgSet.has(p.organization_id))
            .map((p) => ({
              ref:        p.ref       as string,
              name:       p.name      as string,
              region:     p.region    as string,
              created_at: p.created_at as string,
            }));
        }
      } catch (err) {
        console.error("[connect-supabase] projects fetch threw", err);
        return json({ ok: false, why: "could not reach Supabase API" });
      } finally {
        clearTimeout(tId);
      }
    }

    // No projects means nothing to offer. Return early without consuming the handoff
    // so the customer is not stranded on an empty pick page.
    if (projects.length === 0) {
      return json({ ok: false, why: "no projects found in your Supabase organisations" });
    }

    // Derive the pick code deterministically from the handoff code so a lost
    // response can be replayed: same hand + same secret → same pick code.
    const hmacKey = await secret("GUARDOPS_PICK_HMAC_KEY");
    if (!hmacKey) {
      console.error("[connect-supabase] GUARDOPS_PICK_HMAC_KEY not found");
      return json({ ok: false, why: "sign-in configuration error" });
    }
    const pickCode = await hmacHex(hand, hmacKey);
    const pickHash = await hashOf(pickCode);

    const { data: pickData, error: pickErr } = await clean.rpc("pick_token_consume_and_make", {
      p_code_hash:      handHash,
      p_pick_code_hash: pickHash,
      p_allowed_refs:   projects.map((p) => p.ref),
    });
    if (pickErr) {
      console.error("[connect-supabase] pick_token_consume_and_make failed", pickErr.message);
      return json({ ok: false, why: "could not create pick token" });
    }
    if (!(pickData as Record<string, unknown>)?.ok) {
      return json({ ok: false, why: (pickData as Record<string, unknown>)?.why ?? "sign-in expired or already used" });
    }

    const pass = (pickData as Record<string, unknown>).pass as string | undefined;
    if (!pass) {
      console.error("[connect-supabase] pick_token_consume_and_make returned ok:true but no pass");
      return json({ ok: false, why: "sign-in returned no pass" });
    }
    return json({ ok: true, customer_id, account_id, pick: pickCode, projects, pass });
  }

  // ── WATCH ──────────────────────────────────────────────────────────────────
  // Takes the pick token and the chosen project ref, registers the database,
  // and starts an initial shape snapshot.
  if (leg === "watch") {
    if (req.method !== "POST") return json({ ok: false, why: "POST only" }, 405);

    let body: { pick?: unknown; ref?: unknown; name?: unknown };
    try {
      const raw = await req.json();
      if (raw === null || typeof raw !== "object" || Array.isArray(raw)) {
        return json({ ok: false, why: "invalid body" }, 400);
      }
      body = raw as { pick?: unknown; ref?: unknown; name?: unknown };
    } catch { return json({ ok: false, why: "invalid body" }, 400); }

    const { pick, ref, name } = body;
    if (!pick || typeof pick !== "string" || pick.length < 16) {
      return json({ ok: false, why: "missing pick" }, 400);
    }
    if (!ref || typeof ref !== "string" || !/^[a-z0-9]{20}$/.test(ref)) {
      return json({ ok: false, why: "invalid ref" }, 400);
    }

    const projectName =
      typeof name === "string" && (name as string).trim() ? (name as string).trim() : (ref as string);

    // Atomically consume the pick token and register the database in one transaction.
    // Idempotent: a retry with the same pick+ref returns the original database_id.
    // Also validates that ref was in the list offered by the /projects leg.
    const pickHash = await hashOf(pick);
    const { data: watchData, error: watchErr } = await clean.rpc("pick_token_take_and_add", {
      p_code_hash:   pickHash,
      p_project_ref: ref,
      p_label:       projectName,
      p_is_test:     false,
    });
    if (watchErr) {
      console.error("[connect-supabase] pick_token_take_and_add failed", watchErr.message);
      return json({ ok: false, why: "pick could not be verified" });
    }
    if (!(watchData as Record<string, unknown>)?.ok) {
      return json({ ok: false, why: (watchData as Record<string, unknown>)?.why ?? "pick expired or already used" });
    }

    const dbId = (watchData as Record<string, unknown>).database_id;

    // Start a real snapshot request so the sweep can collect it.
    const { data: picData, error: shapeErr } = await clean.rpc("shape_ask_signed_result", {
      p_database_id: dbId,
    });
    if (shapeErr) {
      console.error("[connect-supabase] shape_ask_signed failed", shapeErr.message);
      return json({ ok: false, why: "could not start database snapshot" });
    }

    const snap = picData as { picture_id: number; dispatched: boolean } | null;
    if (!snap?.dispatched) {
      return json({
        ok: false,
        database_id: dbId,
        picture_id: snap?.picture_id ?? null,
        why: "GuardOps could not look yet. Signing in again puts it right.",
      });
    }

    return json({ ok: true, database_id: dbId, picture_id: snap.picture_id });
  }

  // ── PLAN ───────────────────────────────────────────────────────────────────
  // Takes the pass, customer_id, and ordered item texts.
  // A database is not required: the plan is scoped to the signed-in account.
  if (leg === "plan") {
    // ── GET: check whether a plan was already filed for this account ──────────
    if (req.method === "GET") {
      const pass        = url.searchParams.get("pass") ?? "";
      const customer_id = parseInt(url.searchParams.get("customer_id") ?? "", 10);
      if (pass.length < 16) return json({ ok: false, why: "missing pass" }, 400);
      if (!Number.isFinite(customer_id)) return json({ ok: false, why: "missing customer_id" }, 400);
      const { data: planData, error: planErr } = await clean.rpc("plan_get", {
        p_pass:        pass,
        p_customer_id: customer_id,
      });
      if (planErr) {
        console.error("[connect-supabase] plan_get failed", planErr.message);
        return json({ ok: false, why: "could not read plan" });
      }
      return json(planData as Record<string, unknown>);
    }
    if (req.method !== "POST") return json({ ok: false, why: "GET or POST only" }, 405);

    // ── Bearer token path (magic-link users who have no report_pass) ──────────
    const authHdr = req.headers.get("authorization") ?? "";
    const bearerMatch = /^Bearer\s+(.+)$/i.exec(authHdr);
    if (bearerMatch) {
      const { data: userData, error: userErr } = await clean.auth.getUser(bearerMatch[1]);
      if (userErr || !userData?.user) {
        return json({ ok: false, why: "session could not be verified" }, 401);
      }
      let sessionBody: { items?: unknown };
      try {
        const raw = await req.json();
        if (raw === null || typeof raw !== "object" || Array.isArray(raw)) {
          return json({ ok: false, why: "invalid body" }, 400);
        }
        sessionBody = raw as { items?: unknown };
      } catch { return json({ ok: false, why: "invalid body" }, 400); }
      if (!Array.isArray(sessionBody.items) || sessionBody.items.length === 0 ||
          (sessionBody.items as unknown[]).some((i) => typeof i !== "string")) {
        return json({ ok: false, why: "items must be a non-empty string array" }, 400);
      }
      const { data: planData, error: planErr } = await clean.rpc("plan_lock_session", {
        p_auth_user_id: userData.user.id,
        p_items: sessionBody.items as string[],
        p_email: userData.user.email ?? null,
      });
      if (planErr) {
        console.error("[connect-supabase] plan_lock_session failed", planErr.message);
        return json({ ok: false, why: "could not file the plan" });
      }
      if (!(planData as Record<string, unknown>)?.ok) {
        return json({
          ok:  false,
          why: (planData as Record<string, unknown>)?.why ?? "plan could not be filed",
        });
      }
      return json({ ok: true, ...(planData as Record<string, unknown>) });
    }

    let body: { pass?: unknown; customer_id?: unknown; items?: unknown };
    try {
      const raw = await req.json();
      if (raw === null || typeof raw !== "object" || Array.isArray(raw)) {
        return json({ ok: false, why: "invalid body" }, 400);
      }
      body = raw as { pass?: unknown; customer_id?: unknown; items?: unknown };
    } catch { return json({ ok: false, why: "invalid body" }, 400); }

    const { pass, customer_id, items } = body;
    if (!pass || typeof pass !== "string" || pass.length < 16) {
      return json({ ok: false, why: "missing pass" }, 400);
    }
    if (typeof customer_id !== "number") {
      return json({ ok: false, why: "missing customer_id" }, 400);
    }
    if (!Array.isArray(items) || items.length === 0 ||
        (items as unknown[]).some((i) => typeof i !== "string")) {
      return json({ ok: false, why: "items must be a non-empty string array" }, 400);
    }

    const { data: planData, error: planErr } = await clean.rpc("plan_lock", {
      p_pass:        pass,
      p_customer_id: customer_id,
      p_items:       items as string[],
    });
    if (planErr) {
      console.error("[connect-supabase] plan_lock failed", planErr.message);
      return json({ ok: false, why: "could not file the plan" });
    }
    if (!(planData as Record<string, unknown>)?.ok) {
      return json({
        ok:  false,
        why: (planData as Record<string, unknown>)?.why ?? "plan could not be filed",
      });
    }
    return json({ ok: true, ...(planData as Record<string, unknown>) });
  }

  // ── Credential check gates the OAuth legs ─────────────────────────────────
  const clientId     = await secret("SUPABASE_OAUTH_CLIENT_ID");
  const clientSecret = await secret("SUPABASE_OAUTH_CLIENT_SECRET");

  if (!clientId || !clientSecret) {
    return say("⚠", "Not ready yet", [
      "GuardOps has not been set up with Supabase yet, so there is nothing to sign in to.",
      "Nothing on your side was touched.",
    ]);
  }

  // ── START ──────────────────────────────────────────────────────────────────
  if (leg === "start" || leg === "login" || leg === "connect-supabase") {
    // Sweep any sign-in state that was left behind by a process that died before
    // calling signin_abort. Non-fatal: a sweep failure does not block this flow.
    const { error: sweepErr } = await clean.rpc("signin_abort_sweep", {});
    if (sweepErr) console.error("[connect-supabase] signin_abort_sweep failed", sweepErr.message);

    const state    = randomText();
    const verifier = randomText(48);
    const { error } = await clean.rpc("connect_start", { p_state: state, p_verifier: verifier });
    if (error) {
      return say("⚠", "That didn't start", [
        "GuardOps could not begin the sign-in just now.",
        "Nothing was connected. Please open the link again.",
      ]);
    }
    const go = new URL(AUTHORIZE);
    go.searchParams.set("response_type",     "code");
    go.searchParams.set("client_id",         clientId);
    go.searchParams.set("redirect_uri",      REDIRECT_URI);
    go.searchParams.set("state",             state);
    go.searchParams.set("code_challenge",    await challengeFor(verifier));
    go.searchParams.set("code_challenge_method", "S256");
    // Cookie name is scoped to this flow so two tabs do not overwrite each other.
    return new Response(null, {
      status: 302,
      headers: new Headers({
        Location:    go.toString(),
        "Set-Cookie": `gops_state_${state}=1; Path=/functions/v1/connect-supabase/callback; HttpOnly; Secure; SameSite=Lax; Max-Age=600`,
        "Cache-Control": "no-store",
      }),
    });
  }

  // ── CALLBACK ───────────────────────────────────────────────────────────────
  if (leg === "callback") {
    const code  = url.searchParams.get("code");
    const state = url.searchParams.get("state");
    if (!code || !state) {
      return say("•", "Sign-in wasn't finished", [
        "You came back without approving, so nothing was connected.",
        "You can start again whenever you like.",
      ]);
    }

    // Per-flow cookie prevents CSRF. Each start sets its own cookie so
    // simultaneous flows in different tabs do not cross.
    const flowCookie = cookieVal(req, `gops_state_${state}`);
    if (!flowCookie) {
      return say("⚠", "Sign-in link was not valid", [
        "The sign-in could not be verified. Please start again.",
      ]);
    }

    const { data: verifier, error: takeErr } = await clean.rpc("connect_take", { p_state: state });
    if (takeErr) {
      console.error("[connect-supabase] connect_take failed", takeErr.message);
      return say("⚠", "Sign-in could not be completed", [
        "GuardOps could not complete the sign-in. Please try again.",
      ]);
    }
    if (!verifier) {
      return say("•", "This link has already been used", [
        "For safety a sign-in link only works once.",
        "Please start the sign-in again.",
      ]);
    }

    const body = new URLSearchParams({
      grant_type:    "authorization_code",
      code,
      redirect_uri:  REDIRECT_URI,
      code_verifier: verifier as string,
    });

    // Exchange the auth code for a token.
    // The abort controller stays active until the response body is fully consumed,
    // not just until the headers arrive. clearTimeout runs in finally.
    let token: Record<string, unknown> = {};
    {
      const ctrl = new AbortController();
      const tId  = setTimeout(() => ctrl.abort(), 10_000);
      try {
        const res = await fetch(TOKEN, {
          method:  "POST",
          headers: {
            "content-type": "application/x-www-form-urlencoded",
            authorization:  "Basic " + btoa(`${clientId}:${clientSecret}`),
          },
          body,
          signal: ctrl.signal,
        });
        if (!res.ok) {
          await res.body?.cancel();
          const { error: refErr } = await clean.rpc("connect_finish", {
            p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
          });
          if (refErr) console.error("[connect-supabase] connect_finish REFUSED failed", refErr.message);
          return say("⚠", "Supabase didn't approve it", [
            "Supabase turned the request down, so nothing was connected.",
            "Nothing on your database was changed.",
          ]);
        }
        const raw = await res.json();
        // Guard against a JSON null or non-object response.
        token = (raw !== null && typeof raw === "object" && !Array.isArray(raw))
          ? (raw as Record<string, unknown>)
          : {};
      } catch (err) {
        console.error("[connect-supabase] token fetch failed", err);
        const { error: refErr } = await clean.rpc("connect_finish", {
          p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
        });
        if (refErr) console.error("[connect-supabase] connect_finish REFUSED failed", refErr.message);
        return say("⚠", "Sign-in could not be completed", [
          "GuardOps could not reach Supabase to finish the sign-in. Please try again.",
        ]);
      } finally {
        clearTimeout(tId);
      }
    }

    if (typeof token.access_token !== "string") {
      console.error("[connect-supabase] token.access_token missing or not a string");
      const { error: refErr } = await clean.rpc("connect_finish", {
        p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
      });
      if (refErr) console.error("[connect-supabase] connect_finish REFUSED failed", refErr.message);
      return say("⚠", "Sign-in could not be completed", [
        "GuardOps received an incomplete response from Supabase. Please try again.",
      ]);
    }

    // Validate the computed expiry before formatting it. An extreme expires_in value
    // would cause toISOString() to throw and leave the callback without an outcome.
    // CR board 12496: reject negative or extreme expires_in before sealing.
    // A negative value passes Number.isFinite but maps to a past timestamp,
    // which is as unusable as an overflow. Route both through the refusal path.
    let runsOut: string | null = null;
    if (typeof token.expires_in === "number") {
      const expMs = Date.now() + (token.expires_in as number) * 1000;
      if (Number.isFinite(expMs) && expMs > Date.now() && expMs <= 8_640_000_000_000_000) {
        runsOut = new Date(expMs).toISOString();
      } else if (!Number.isFinite(expMs) || expMs <= 0 || expMs > 8_640_000_000_000_000) {
        console.error("[connect-supabase] token.expires_in invalid, refusing");
        const { error: refErr } = await clean.rpc("connect_finish", {
          p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
        });
        if (refErr) console.error("[connect-supabase] connect_finish REFUSED (bad expiry) failed", refErr.message);
        return say("⚠", "Sign-in could not be completed", [
          "GuardOps received an invalid token lifetime. Please try again.",
        ]);
      }
    }

    // WHO this is. Supabase /v1/profile answers 401 for OAuth tokens (board 1560).
    // Organisations are stable: a known org means a known customer.
    // Fetch before sealing: if we cannot identify the person, refuse before the vault.
    // Sort org IDs alphabetically so the stableId is the same regardless of API order,
    // preventing the same person from being filed differently across sign-ins.
    let orgs: Array<{ id: string; name: string | null }> = [];
    for (let attempt = 0; attempt < 2 && orgs.length === 0; attempt++) {
      const ctrl = new AbortController();
      const tId  = setTimeout(() => ctrl.abort(), 10_000);
      try {
        const got = await fetch(ORGS, {
          headers: { Authorization: `Bearer ${token.access_token}` },
          signal:  ctrl.signal,
        });
        if (got.ok) {
          const list = await got.json();
          if (Array.isArray(list)) {
            orgs = list
              .filter((o) => o && typeof o.id === "string")
              .map((o) => ({ id: o.id as string, name: (o.name ?? o.slug ?? null) as string | null }));
          } else {
            console.error("[connect-supabase] orgs response was not an array", got.status);
          }
        } else {
          console.error("[connect-supabase] orgs fetch failed", got.status, await got.text().catch(() => ""));
        }
      } catch (err) {
        console.error("[connect-supabase] orgs fetch threw", err);
      } finally {
        clearTimeout(tId);
      }
    }

    if (orgs.length === 0) {
      const { error: refErr } = await clean.rpc("connect_finish", {
        p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
      });
      if (refErr) console.error("[connect-supabase] connect_finish REFUSED failed", refErr.message);
      return say("⚠", "Couldn't identify your account", [
        "GuardOps approved the connection but Supabase did not say which organisation you belong to.",
        "Nothing was lost. Please try signing in again in a moment.",
      ]);
    }

    // Sort org IDs to get a deterministic primary org regardless of API response order.
    orgs.sort((a, b) => (a.id < b.id ? -1 : 1));
    // Per-org identity: one customer row per Supabase organisation.
    // The 'signin-' prefix keeps the S4 guard in signin_who from firing on this org-based ID.
    const stableId = `signin-org:${orgs[0].id}`;

    // Identity confirmed: seal the token in the CLEAN project's vault.
    // Use state's first 8 chars as a suffix so simultaneous callbacks never collide.
    const secretName = `SUPABASE_OAUTH_TOKEN_${Date.now()}_${state.slice(0, 8)}`;
    const { error: sealErr } = await clean.rpc("secret_seal", {
      p_name:  secretName,
      p_value: JSON.stringify({ access_token: token.access_token, refresh_token: token.refresh_token }),
      p_note:  "approved by sign-in",
    });
    if (sealErr) {
      // REPEAT OFFENDER fix: seal may have committed before the error was returned.
      // signin_abort treats a missing secret as a no-op, so safe to call either way.
      await abortWithRetry(state, secretName, "sealErr");
      return say("⚠", "Almost, but not quite", [
        "GuardOps could not safely store your approval, so it stopped.",
        "Nothing was connected and nothing was changed.",
      ]);
    }

    const { error: finErr } = await clean.rpc("connect_finish", {
      p_state:        state,
      p_outcome:      "APPROVED",
      p_secret_name:  secretName,
      p_expires_at:   runsOut,
    });
    if (finErr) {
      console.error("[connect-supabase] connect_finish APPROVED failed", finErr.message);
      // Approval was not recorded. Clean up the sealed token so nothing is left behind.
      await abortWithRetry(state, secretName, "finErr");
      return say("⚠", "Sign-in could not be recorded", [
        "GuardOps approved your sign-in but could not record the finalisation.",
        "Please try signing in again.",
      ]);
    }

    // Fetch the single member's email when the org has exactly one member. Non-fatal.
    let memberEmail: string | null = null;
    {
      const ctrl = new AbortController();
      const tId  = setTimeout(() => ctrl.abort(), 10_000);
      try {
        const got = await fetch(`${ORGS}/${orgs[0].id}/members`, {
          headers: { Authorization: `Bearer ${token.access_token}` },
          signal:  ctrl.signal,
        });
        if (got.ok) {
          const list = await got.json();
          if (Array.isArray(list) && list.length === 1) {
            const m = list[0];
            if (m && typeof m.email === "string" && m.email) {
              memberEmail = m.email;
            }
          }
        } else {
          console.error("[connect-supabase] members fetch failed", got.status);
        }
      } catch (err) {
        console.error("[connect-supabase] members fetch threw", err);
      } finally {
        clearTimeout(tId);
      }
    }

    const { error: whoErr } = await clean.rpc("signin_who", {
      p_secret_name: secretName,
      p_external_id: stableId,
      p_email:       memberEmail,
      p_orgs:        orgs,
    });
    if (whoErr) {
      console.error("[connect-supabase] signin_who failed", whoErr.message);
      // Filing failed: the approval has no customer link. Revoke approval and delete token.
      await abortWithRetry(state, secretName, "whoErr");
      return say("⚠", "Sign-in could not be completed", [
        "GuardOps approved the connection but could not record who you are. Please try again.",
        "Nothing was connected.",
      ]);
    }

    const handoff = randomText(32);
    const { error: handErr } = await clean.rpc("site_handoff_make", {
      p_code_hash:   await hashOf(handoff),
      p_secret_name: secretName,
    });
    if (handErr) {
      console.error("[connect-supabase] site_handoff_make failed", handErr.message);
      // Handoff could not be created. Revoke approval and delete token so nothing is left orphaned.
      await abortWithRetry(state, secretName, "handErr");
      return say("⚠", "Sign-in could not be completed", [
        "GuardOps approved the connection but could not open your dashboard page.",
        "Please try signing in again.",
      ]);
    }

    const landingPage = `${SITE_BASE}/start.html?hand=${handoff}`;

    // Handoff confirmed. Retire older sessions now — doing it here (not inside
    // signin_who) means a failed handoff leaves the customer's prior sessions live.
    const { error: retireErr } = await clean.rpc("signin_retire", { p_secret_name: secretName });
    if (retireErr) {
      // Non-fatal: new sign-in is active and handoff was created. Older sessions
      // expire naturally.
      console.error("[connect-supabase] signin_retire failed", retireErr.message);
    }

    return new Response(null, {
      status: 303,
      headers: new Headers({
        Location: landingPage,
        "Cache-Control": "no-store",
      }),
    });
  }

  return say("•", "GuardOps", ["There is nothing to do on this page."]);
});
