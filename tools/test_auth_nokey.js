const https = require('https');
const fs = require('fs');
const lines = fs.readFileSync('C:\\Users\\T480\\Desktop\\first_signin.txt','utf8').split('\n');
let email='',password='';
for(const l of lines){
  if(l.startsWith('Email:'))email=l.replace('Email:','').trim();
  if(l.startsWith('Password:'))password=l.replace('Password:','').trim();
}

function tryWith(label, extraHeaders) {
  return new Promise(resolve => {
    const payload = JSON.stringify({email, password});
    const options = {
      hostname: 'mfysxqhediepzohzhufp.supabase.co',
      path: '/auth/v1/token?grant_type=password',
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(payload), ...extraHeaders }
    };
    const req = https.request(options, res => {
      let d=''; res.on('data',c=>d+=c);
      res.on('end',()=>{ console.log(label,'→',res.statusCode, JSON.stringify(JSON.parse(d))); resolve(); });
    });
    req.on('error',e=>{ console.error(label,e.message); resolve(); });
    req.write(payload); req.end();
  });
}

(async()=>{
  await tryWith('no apikey',   {});
  await tryWith('legacy key',  {'apikey':'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Im1meXN4cWhlZGllcHpvaHpodWZwIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTUzMzg0NjQsImV4cCI6MjExMDkxNDQ2NH0.ff8fyNOz1PVzxasUPx05fg1bHVKttNX6wwdEa6zwLLw'});
  await tryWith('service-role via Authorization', {'Authorization':'Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6Im1meXN4cWhlZGllcHpvaHpodWZwIiwicm9sZSI6InNlcnZpY2Vfcm9sZSIsImlhdCI6MTc5NTMzODQ2NCwiZXhwIjoyMTEwOTE0NDY0fQ.placeholder'});
})();
