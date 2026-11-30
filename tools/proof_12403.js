// Proof script for board 12403 — never prints the password into the output file
const fs = require('fs');
const https = require('https');

const CREDS_FILE = 'C:\\Users\\T480\\Desktop\\first_signin.txt';
const HTML_FILE = 'docs/index.html';
const OUT_FILE = 'tools/proof_12403.txt';

const APIKEY = 'sb_publishable_s2ZbcCRHYxDdtjTCmPDQ-A_VWY17oEf';
const BASE_HOST = 'mfysxqhediepzohzhufp.supabase.co';

function readCreds() {
  const lines = fs.readFileSync(CREDS_FILE, 'utf8').split('\n');
  let email = '', password = '';
  for (const line of lines) {
    if (line.startsWith('Email:')) email = line.replace('Email:', '').trim();
    if (line.startsWith('Password:')) password = line.replace('Password:', '').trim();
  }
  return { email, password };
}

function post(path, headers, body) {
  return new Promise((resolve, reject) => {
    const payload = JSON.stringify(body);
    const options = {
      hostname: BASE_HOST,
      path,
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Content-Length': Buffer.byteLength(payload),
        ...headers
      }
    };
    const req = https.request(options, res => {
      let data = '';
      res.on('data', chunk => { data += chunk; });
      res.on('end', () => {
        try { resolve({ status: res.statusCode, body: JSON.parse(data) }); }
        catch (e) { resolve({ status: res.statusCode, body: data }); }
      });
    });
    req.on('error', reject);
    req.write(payload);
    req.end();
  });
}

async function run() {
  const lines = [];
  const { email, password } = readCreds();

  // Step 1: sign in
  const authRes = await post('/auth/v1/token?grant_type=password',
    { 'apikey': APIKEY },
    { email, password }
  );
  const hasToken = !!(authRes.body && authRes.body.access_token);
  lines.push(`Step 1 — sign in`);
  lines.push(`  HTTP status: ${authRes.status}`);
  lines.push(`  access_token present: ${hasToken}`);
  lines.push(`  PASS: ${authRes.status === 200 && hasToken}`);

  if (!hasToken) {
    lines.push('Cannot continue — no token from step 1.');
    fs.writeFileSync(OUT_FILE, lines.join('\n') + '\n');
    console.log('FAIL — see ' + OUT_FILE);
    process.exit(1);
  }

  const tok = authRes.body.access_token;

  // Step 2: RPC with Bearer token
  const rpcRes = await post('/rest/v1/rpc/page_for_customer',
    { 'apikey': APIKEY, 'Authorization': 'Bearer ' + tok },
    { p_customer: 197, p_job_id: 229 }
  );
  const lineNos = Array.isArray(rpcRes.body) ? rpcRes.body.map(r => r.line_no).sort((a,b)=>a-b) : [];
  lines.push('');
  lines.push('Step 2 — RPC with Bearer token');
  lines.push(`  HTTP status: ${rpcRes.status}`);
  lines.push(`  line_no values: ${lineNos.join(',')}`);
  lines.push(`  PASS: ${rpcRes.status === 200 && lineNos.join(',') === '1,2,3,4,5,6,7'}`);

  // Step 3: RPC with no Authorization
  const rpcNoAuth = await post('/rest/v1/rpc/page_for_customer',
    { 'apikey': APIKEY },
    { p_customer: 197, p_job_id: 229 }
  );
  lines.push('');
  lines.push('Step 3 — RPC with no Authorization header');
  lines.push(`  HTTP status: ${rpcNoAuth.status}`);
  lines.push(`  PASS (must NOT be 200): ${rpcNoAuth.status !== 200}`);

  // Step 4: grep HTML for password and token usage
  const html = fs.readFileSync(HTML_FILE, 'utf8');
  const pwOccurrences = (html.match(new RegExp(password.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'g')) || []).length;
  const tokenWrites = (html.match(/localStorage\.setItem/g) || []).length;
  const consoleLogOccurrences = (html.match(/console\.log/g) || []).length;
  lines.push('');
  lines.push('Step 4 — grep docs/index.html');
  lines.push(`  password occurrences in file: ${pwOccurrences} (must be 0)`);
  lines.push(`  localStorage.setItem occurrences: ${tokenWrites} (token written only to localStorage)`);
  lines.push(`  console.log occurrences: ${consoleLogOccurrences} (must be 0)`);
  lines.push(`  PASS: ${pwOccurrences === 0 && tokenWrites >= 1 && consoleLogOccurrences === 0}`);

  const overall = authRes.status === 200 && hasToken &&
    rpcRes.status === 200 && lineNos.join(',') === '1,2,3,4,5,6,7' &&
    rpcNoAuth.status !== 200 &&
    pwOccurrences === 0 && tokenWrites >= 1 && consoleLogOccurrences === 0;
  lines.push('');
  lines.push('Overall: ' + (overall ? 'ALL PASS' : 'FAIL'));

  fs.writeFileSync(OUT_FILE, lines.join('\n') + '\n');
  console.log('Proof written to ' + OUT_FILE);
  if (!overall) process.exitCode = 1;
}

run().catch(e => { console.error(e); process.exit(1); });
