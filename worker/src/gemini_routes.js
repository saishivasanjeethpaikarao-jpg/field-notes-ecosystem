import {GEMINI_CONSENT_VERSION,geminiTranscribe,geminiPreparedStream} from './gemini_asr.js';
export async function geminiCoordinator(storage,path,b) {
 const now=Date.now();
 if(path==='/gemini-consent') {
  if(b.version!==GEMINI_CONSENT_VERSION)return {status:'consent-required'};
  await storage.put({'gemini-consent-v1':{version:b.version,at:now}});
  return {status:'accepted',version:b.version};
 }
 if(path==='/gemini-quota') {
  const day=new Intl.DateTimeFormat('en-CA',{timeZone:'America/Los_Angeles',year:'numeric',month:'2-digit',day:'2-digit'}).format(now);
  const old=await storage.get('gemini-quota-v1')||{};
  const used=old.day===day?old.used:0;
  if(used>=20)return {status:'quota',error:'Shared free allowance is paused until the next Pacific day. Remaining audio is kept.'};
  if(now-(old.last||0)<61000)return {status:'wait',retryAfterSeconds:Math.ceil((61000-(now-old.last))/1000)};
  await storage.put({'gemini-quota-v1':{day,used:used+1,last:now}});
  return {status:'reserved',remaining:19-used};
 }
 if(path==='/gemini-consent-check'){const c=await storage.get('gemini-consent-v1');return {status:c?.version===GEMINI_CONSENT_VERSION?'accepted':'consent-required'};}
 if(path==='/gemini-forget-consent') {await storage.delete('gemini-consent-v1');return {status:'revoked'};}
 if(!['/gemini-begin','/gemini-result','/gemini-complete','/gemini-reset','/gemini-sent'].includes(path))return null;
 const consent=await storage.get('gemini-consent-v1');
 if(consent?.version!==GEMINI_CONSENT_VERSION)return {status:'consent-required'};
 const key=`idem:g:${b.job}`;const rec=await storage.get(key);
 if(rec&&rec.expires>now) {
  if(rec.source!==b.source)return {status:'conflict'};
  if(path==='/gemini-result'||path==='/gemini-begin')return rec.payload;
 } else if(path!=='/gemini-begin')return {status:'missing'};
 if(path==='/gemini-begin') {
  await storage.put({[key]:{source:b.source,expires:now+86400000,payload:{status:'preparing'}}});
  return {status:'new'};
 }
 if(path==='/gemini-reset') {
  if(rec?.payload?.status==='preparing')await storage.delete(key);
  return {status:'ready'};
 }
 if(path==='/gemini-sent') {
  if(rec?.payload?.status!=='preparing')return {status:'conflict'};
  await storage.put({[key]:{...rec,payload:{status:'unknown',error:'A sent segment has no confirmed result. It will not be sent again automatically.'}}});return {status:'sent'};
 }
 if(path==='/gemini-complete') {
  if(rec?.payload?.status!=='unknown')return {status:'conflict'};
  await storage.put({[key]:{...rec,payload:b.payload}});return {status:'saved'};
 }
 return {status:'unknown'};
}
export async function geminiRoute(request,env,h) {
 if(env.GEMINI_ENABLED!=='true'||!env.GEMINI_API_KEY)return Response.json({status:'disabled',error:'Gemini is not enabled. No audio processed.'},{status:503});
 if(!env.JOB_COORDINATOR||!await h.isAuthorized(request,env))return Response.json({status:'failed',error:'Connect family cloud access first.'},{status:401});
 const hash=await h.sha256Hex(request.headers.get('Authorization'));
 const user=env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName(hash));
 const account=env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName('account'));
 const call=async(stub,path,b)=>(await stub.fetch(`https://coordinator.internal${path}`,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(b)})).json();
 const url=new URL(request.url);
 if(url.pathname==='/v1/gemini/consent'&&request.method==='POST') {
  const version=request.headers.get('X-Gemini-Consent');
  return Response.json(await call(user,'/gemini-consent',{version}));
 }
 const job=request.headers.get('X-Note-Id')||'';
 const source=request.headers.get('X-Audio-Sha256')||'';
 if(!/^[A-Za-z0-9_-]{1,80}$/.test(job)||!/^[a-f0-9]{64}$/.test(source))return Response.json({status:'invalid',error:'Invalid speech job identity.'},{status:400});
 const language=request.headers.get('X-Audio-Language')||'auto';
 if(!['auto','te','hi','en'].includes(language))return Response.json({status:'invalid'},{status:400});
 const b={job,source:source+':'+language};
 if(url.pathname==='/v1/gemini/status'&&request.method==='POST')return Response.json(await call(user,'/gemini-result',b));
 if(url.pathname!=='/v1/gemini/transcribe'||request.method!=='POST')return Response.json({status:'failed'},{status:404});
 if(request.headers.get('X-Gemini-Consent')!==GEMINI_CONSENT_VERSION)return Response.json({status:'consent-required'},{status:403});
 const prior=await call(user,'/gemini-result',b);
 if(prior.status!=='missing')return Response.json(prior,{status:prior.status==='consent-required'?403:200});
 if(env.RATE_LIMITER&&!((await env.RATE_LIMITER.limit({key:request.headers.get('Authorization')})).success))return Response.json({status:'wait',retryAfterSeconds:60},{status:429});
 const {bytes,tooLarge}=await h.readBoundedBody(request,9600044);
 const seconds=tooLarge?null:geminiWaveSeconds(bytes);
 if(tooLarge||!seconds||seconds>300.001)return Response.json({status:'invalid',error:'Send a valid WAV segment of at most five minutes. Full original audio is kept.'},{status:400});
 // Encoding and the large digest run in the existing SQLite Durable Object,
 // whose documented default CPU allowance is30seconds per request on Free.
 // No audio is put in storage. The ordinary Worker streams its response.
 const encoder=env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName('gemini-transfer'));
 const encoded=await encoder.fetch('https://coordinator.internal/gemini-encode',{method:'POST',body:bytes});
 if(!encoded.ok)return Response.json({status:'failed',error:'Could not prepare this segment. Nothing sent to Google.'},{status:503});
 const byteHash=encoded.headers.get('X-Chunk-SHA256');
 if(!/^[a-f0-9]{64}$/.test(byteHash||''))throw Error('Invalid internal encoding');
 // Bind the immutable request to both the byte digest and requested language.
 if(byteHash!==source)return Response.json({status:'invalid',error:'Audio content does not match its job.'},{status:400});
 b.source=source+':'+language;
 const begin=await call(user,'/gemini-begin',b);
 if(begin.status!=='new')return Response.json(begin);
 const quota=await call(account,'/gemini-quota',{});
 if(quota.status!=='reserved') {await call(user,'/gemini-reset',b);return Response.json(quota,{status:429});}
 const sent=await call(user,'/gemini-sent',b);
 if(sent.status!=='sent')return Response.json(sent);
 let payload;
 try {
  const out=await geminiTranscribe({bytes,mimeType:'audio/wav',language,key:env.GEMINI_API_KEY,fetchImpl:env.GEMINI_FETCH||fetch,preparedBody:geminiPreparedStream([encoded],'audio/wav',language)});
  payload={status:'done',...out};
 } catch(e) {
  payload={status:'failed-final',error:e.status===429?'Google free quota is unavailable. This segment was attempted once; no fallback or paid request was used.':'This segment did not return a confirmed transcript. It will not be sent again automatically.'};
 }
 try {await call(user,'/gemini-complete',{...b,payload});}catch(_){ /* outcome remains unknown; no re-inference */ }
 return Response.json(payload);
}

// Strict byte-derived format/duration guard. Never trust a supplied WAV byteRate.
export function geminiWaveSeconds(bytes) {
 if(bytes.length<44)return null;
 const d=new DataView(bytes.buffer,bytes.byteOffset,bytes.length);
 if(d.getUint32(0,false)!==0x52494646||d.getUint32(8,false)!==0x57415645||d.getUint32(4,true)+8!==bytes.length)return null;
 let off=12,valid=false,frames=null;
 while(off+8<=bytes.length){
  const id=d.getUint32(off,false),n=d.getUint32(off+4,true),body=off+8;
  if(body+n>bytes.length)return null;
  if(id===0x666d7420){if(n<16)return null;valid=d.getUint16(body,true)===1&&d.getUint16(body+2,true)===1&&d.getUint32(body+4,true)===16000&&d.getUint32(body+8,true)===32000&&d.getUint16(body+12,true)===2&&d.getUint16(body+14,true)===16;}
  if(id===0x64617461){if(frames!==null||n%2||!n)return null;frames=n/2;}
  off=body+n+(n%2);
 }
 return valid&&off===bytes.length&&frames!==null?frames/16000:null;
}
