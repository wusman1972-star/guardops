const https = require('https');
const fs = require('fs');
const lines = fs.readFileSync('C:\\Users\\T480\\Desktop\\first_signin.txt','utf8').split('\n');
let email='',password='';
for(const l of lines){
  if(l.startsWith('Email:'))email=l.replace('Email:','').trim();
  if(l.startsWith('Password:'))password=l.replace('Password:','').trim();
}

const LEGACY_KEY = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Im1meXN4cWhlZGllcHpvaHpodWZwIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTUzMzg0NjQsImV4cCI6MjExMDkxNDQ2NH0.ff8fyNOz1PVzxasUPx05fg1bHVKttNX6wwdEa6zwLLw';

function tryKey(label, apikey) {
  return new Promise((resolve, reject) => {
    const payload=JSON.stringify({email,password});
    const options={
      hostname:'mfysxqhediepzohzhufp.supabase.co',
      path:'/auth/v1/token?grant_type=password',
      method:'POST',
      headers:{
        'Content-Type':'application/json',
        'Content-Length':Buffer.byteLength(payload),
        'apikey':apikey
      }
    };
    const req=https.request(options,res=>{
      let d='';
      res.on('data',c=>d+=c);
      res.on('end',()=>{
        console.log(label+' status:',res.statusCode);
        const parsed = JSON.parse(d);
        console.log(label+' has token:', !!(parsed && parsed.access_token));
        if (!parsed.access_token) console.log(label+' body:', JSON.stringify(parsed));
        resolve({status: res.statusCode, body: parsed});
      });
    });
    req.on('error', e => { console.error(label, e); reject(e); });
    req.write(payload);
    req.end();
  });
}

(async () => {
  await tryKey('publishable', 'sb_publishable_s2ZbcCRHYxDdtjTCmPDQ-A_VWY17oEf');
  await tryKey('legacy-anon', LEGACY_KEY);
})();
