import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const AUTHORIZE = "https://api.supabase.com/v1/oauth/authorize";
const TOKEN = "https://api.supabase.com/v1/oauth/token";
const ORGS = "https://api.supabase.com/v1/organizations";

// Where the customer website is served from. It cannot be supabase.co: proven in
// a real browser on 7 Oct, a function reply arrives as text/plain whatever the
// function sets, so a web page shows as its own source code.
const SITE_BASE = "https://guardops.getflowops.app";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL");
const SUPABASE_SERVICE_ROLE_KEY = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
if (!SUPABASE_URL) throw new Error("[connect-supabase] SUPABASE_URL env var is not set");
if (!SUPABASE_SERVICE_ROLE_KEY) throw new Error("[connect-supabase] SUPABASE_SERVICE_ROLE_KEY env var is not set");

const db = createClient(SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY);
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
async function secret(name: string): Promise<string | null> {
  const { data, error } = await db.rpc("secret_read", { p_name: name });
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
  const clientId = await secret("SUPABASE_OAUTH_CLIENT_ID");
  const clientSecret = await secret("SUPABASE_OAUTH_CLIENT_SECRET");

  if (!clientId || !clientSecret) {
    return say("⚠", "Not ready yet", [
      "GuardOps has not been set up with Supabase yet, so there is nothing to sign in to.",
      "Nothing on your side was touched.",
    ]);
  }

  if (leg === "start" || leg === "login" || leg === "connect-supabase") {
    const state = randomText();
    const verifier = randomText(48);
    const { error } = await db.rpc("connect_start", { p_state: state, p_verifier: verifier });
    if (error) {
      return say("⚠", "That didn't start", [
        "GuardOps could not begin the sign-in just now.",
        "Nothing was connected. Please open the link again.",
      ]);
    }
    const go = new URL(AUTHORIZE);
    go.searchParams.set("response_type", "code");
    go.searchParams.set("client_id", clientId);
    go.searchParams.set("redirect_uri", REDIRECT_URI);
    go.searchParams.set("state", state);
    go.searchParams.set("code_challenge", await challengeFor(verifier));
    go.searchParams.set("code_challenge_method", "S256");
    // Bind the flow to the browser that started it. The callback verifies this
    // cookie matches the state parameter before exchanging tokens.
    return new Response(null, {
      status: 302,
      headers: new Headers({
        Location: go.toString(),
        "Set-Cookie": `gops_flow_state=${state}; Path=/functions/v1/connect-supabase/callback; HttpOnly; Secure; SameSite=Lax; Max-Age=600`,
        "Cache-Control": "no-store",
      }),
    });
  }

  if (leg === "callback") {
    const code = url.searchParams.get("code");
    const state = url.searchParams.get("state");
    if (!code || !state) {
      return say("•", "Sign-in wasn't finished", [
        "You came back without approving, so nothing was connected.",
        "You can start again whenever you like.",
      ]);
    }

    // Verify the state parameter matches the browser-bound cookie to prevent
    // cross-site request forgery.
    const cookieState = cookieVal(req, "gops_flow_state");
    if (!cookieState || cookieState !== state) {
      return say("⚠", "Sign-in link was not valid", [
        "The sign-in could not be verified. Please start again.",
      ]);
    }

    const { data: verifier, error: takeErr } = await db.rpc("connect_take", { p_state: state });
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
      grant_type: "authorization_code",
      code,
      redirect_uri: REDIRECT_URI,
      code_verifier: verifier as string,
    });

    let tokenRes: Response;
    try {
      const ctrl = new AbortController();
      const tId = setTimeout(() => ctrl.abort(), 10_000);
      tokenRes = await fetch(TOKEN, {
        method: "POST",
        headers: {
          "content-type": "application/x-www-form-urlencoded",
          authorization: "Basic " + btoa(`${clientId}:${clientSecret}`),
        },
        body,
        signal: ctrl.signal,
      });
      clearTimeout(tId);
    } catch (err) {
      console.error("[connect-supabase] token fetch failed", err);
      const { error: refErr } = await db.rpc("connect_finish", {
        p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
      });
      if (refErr) console.error("[connect-supabase] connect_finish REFUSED failed", refErr.message);
      return say("⚠", "Sign-in could not be completed", [
        "GuardOps could not reach Supabase to finish the sign-in. Please try again.",
      ]);
    }

    if (!tokenRes.ok) {
      const { error: refErr } = await db.rpc("connect_finish", {
        p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
      });
      if (refErr) console.error("[connect-supabase] connect_finish REFUSED failed", refErr.message);
      return say("⚠", "Supabase didn't approve it", [
        "Supabase turned the request down, so nothing was connected.",
        "Nothing on your database was changed.",
      ]);
    }

    let token: Record<string, unknown>;
    try {
      token = await tokenRes.json();
    } catch (err) {
      console.error("[connect-supabase] token JSON parse failed", err);
      const { error: refErr } = await db.rpc("connect_finish", {
        p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
      });
      if (refErr) console.error("[connect-supabase] connect_finish REFUSED failed", refErr.message);
      return say("⚠", "Sign-in could not be completed", [
        "GuardOps received an unexpected response from Supabase. Please try again.",
      ]);
    }

    if (typeof token.access_token !== "string") {
      console.error("[connect-supabase] token.access_token missing or not a string");
      const { error: refErr } = await db.rpc("connect_finish", {
        p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
      });
      if (refErr) console.error("[connect-supabase] connect_finish REFUSED failed", refErr.message);
      return say("⚠", "Sign-in could not be completed", [
        "GuardOps received an incomplete response from Supabase. Please try again.",
      ]);
    }

    const runsOut = typeof token.expires_in === "number"
      ? new Date(Date.now() + (token.expires_in as number) * 1000).toISOString()
      : null;

    // WHO this is. Supabase will NOT say: GET /v1/profile answers 401 "does not
    // support oauth access yet" (probed live 7 Oct, board 1560). What it will say
    // is which organisations the approval reaches, and an organisation id is
    // stable — so an organisation we have seen before is a person we have seen
    // before, and their approvals join the row they already have.
    // Fetch orgs BEFORE sealing the token: if we cannot identify the person,
    // we refuse rather than seal a token we will never associate with anyone.
    // Retry once so a transient 5xx does not silently create a duplicate customer
    // row (the root cause fixed in board 2838).
    let orgs: Array<{ id: string; name: string | null }> = [];
    for (let attempt = 0; attempt < 2 && orgs.length === 0; attempt++) {
      try {
        const ctrl = new AbortController();
        const tId = setTimeout(() => ctrl.abort(), 10_000);
        const got = await fetch(ORGS, {
          headers: { Authorization: `Bearer ${token.access_token}` },
          signal: ctrl.signal,
        });
        clearTimeout(tId);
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
      }
    }

    // We cannot identify this person without at least one org ID.  Using a
    // generated token name as external_id (the old behaviour) creates a new
    // customer row on every sign-in because the name contains Date.now().
    // If both fetch attempts fail, refuse before touching the vault.
    if (orgs.length === 0) {
      const { error: refErr } = await db.rpc("connect_finish", {
        p_state: state, p_outcome: "REFUSED", p_secret_name: null, p_expires_at: null,
      });
      if (refErr) console.error("[connect-supabase] connect_finish REFUSED failed", refErr.message);
      return say("⚠", "Couldn't identify your account", [
        "GuardOps approved the connection but Supabase did not say which organisation you belong to.",
        "Nothing was lost. Please try signing in again in a moment.",
      ]);
    }

    // Identity confirmed: seal the token.
    const secretName = `SUPABASE_OAUTH_TOKEN_${Date.now()}`;
    const { error: sealErr } = await db.rpc("secret_seal", {
      p_name: secretName,
      p_value: JSON.stringify({ access_token: token.access_token, refresh_token: token.refresh_token }),
      p_note: "approved by sign-in",
    });
    if (sealErr) {
      return say("⚠", "Almost, but not quite", [
        "GuardOps could not safely store your approval, so it stopped.",
        "Nothing was connected and nothing was changed.",
      ]);
    }

    const { error: finErr } = await db.rpc("connect_finish", {
      p_state: state, p_outcome: "APPROVED", p_secret_name: secretName, p_expires_at: runsOut,
    });
    if (finErr) {
      console.error("[connect-supabase] connect_finish APPROVED failed", finErr.message);
    }

    // Per-org identity: one customer row per Supabase organisation, not per user.
    // All members of the same org reach the same house — GuardOps watches a
    // database (an org resource), so the org is the natural unit. If per-user
    // isolation is needed in the future, switch to a user-id based stableId.
    // The 'signin-' prefix keeps the S4 guard in signin_who from firing
    // on customers minted before this fix (their old external_id also starts
    // with 'signin-', so the guard correctly skips both formats).
    const stableId = `signin-org:${orgs[0].id}`;

    const { error: whoErr } = await db.rpc("signin_who", {
      p_secret_name: secretName,
      p_external_id: stableId,
      p_email: null,
      p_orgs: orgs,
    });
    if (whoErr) {
      console.error("[connect-supabase] signin_who failed", whoErr.message);
      return say("✓", "You're connected", [
        "GuardOps can now see the shape of your database.",
        "It cannot read what is inside it.",
        `We could not open your page just now. Go to ${SITE_BASE} and sign in again.`,
      ]);
    }

    const handoff = randomText(32);
    const { error: handErr } = await db.rpc("site_handoff_make", {
      p_code_hash: await hashOf(handoff),
      p_secret_name: secretName,
    });
    if (handErr) {
      console.error("[connect-supabase] site_handoff_make failed", handErr.message);
      return say("✓", "You're connected", [
        "GuardOps can now see the shape of your database.",
        "It cannot read what is inside it.",
        `We could not open your page just now. Go to ${SITE_BASE} and sign in again.`,
      ]);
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
