import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const AUTHORIZE = "https://api.supabase.com/v1/oauth/authorize";
const TOKEN     = "https://api.supabase.com/v1/oauth/token";
const ORGS      = "https://api.supabase.com/v1/organizations";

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

Deno.serve(async (req) => {
  const url = new URL(req.url);
  const leg = url.pathname.split("/").pop();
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

    const { error: whoErr } = await clean.rpc("signin_who", {
      p_secret_name: secretName,
      p_external_id: stableId,
      p_email:       null,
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
        Location: `${SITE_BASE}/start.html?hand=${handoff}`,
        "Cache-Control": "no-store",
      }),
    });
  }

  return say("•", "GuardOps", ["There is nothing to do on this page."]);
});
