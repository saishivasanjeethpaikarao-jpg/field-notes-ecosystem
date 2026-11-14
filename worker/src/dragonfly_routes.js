import {DRAGONFLY_CONSENT,dragonflyUpload,dragonflySubmit,dragonflyPoll} from './dragonfly_asr.js';
import {geminiWaveSeconds} from './gemini_routes.js';
export async function dragonflyCoordinator(storage,path,b){
 const now=Date.now(),ck='dragonfly-consent-v1';
 if(path==='/dragonfly-consent'){if(b.version!==DRAGONFLY_CONSENT)return {status:'consent-required'};await storage.put({[ck]:b.version});return {status:'accepted'};}
 if(path==='/dragonfly-revoke'){await storage.delete(ck);return {status:'revoked'};}
 if(!['/dragonfly-get','/dragonfly-begin','/dragonfly-sent','/dragonfly-event','/dragonfly-complete','/dragonfly-budget'].includes(path))return null;
 if(path==='/dragonfly-budget'){
  // A deliberately manual budget, not an invented HF daily reset or estimate.
  // Production activation must set a reviewed absolute epoch and reserve count.
  if(typeof b.epoch!=='string'||!b.epoch||!Number.isInteger(b.max)||b.max<1||b.max>3)return {status:'quota-unverified'};
  const k='dragonfly-budget-v1',old=await storage.get(k)||{};const used=old.epoch===b.epoch?old.used:0;
  if(used>=b.max)return {status:'quota',error:'Dragonfly free preview allowance is paused. No paid fallback.'};
  if(now-(old.at||0)<100000)return {status:'wait',retryAfterSeconds:100};
  await storage.put({[k]:{epoch:b.epoch,used:used+1,at:now}});return {status:'reserved'};
 }
 if(await storage.get(ck)!==DRAGONFLY_CONSENT)return {status:'consent-required'};
 if(!/^[A-Za-z0-9_-]{1,80}$/.test(b.job||''))return {status:'invalid'};
 const key='idem:d:'+b.job,seenKey='dragonfly-seen:'+b.job;
 let rec=await storage.get(key);
 if(rec?.expires<=now){await storage.delete(key);rec=null;}
 const seen=await storage.get(seenKey);
 if(!rec&&seen)return {status:seen.source===b.source?'unknown':'conflict',error:'Previous result expired or is unknown. No automatic resubmission.'};
 // Sent/unknown jobs never become fresh automatically, even after display TTL.
 if(rec&&rec.source!==b.source)return {status:'conflict'};
 if(path==='/dragonfly-get')return rec||{status:'missing'};
 if(path==='/dragonfly-begin'){if(rec&&rec.status!=='paused-before-upload')return rec;const v={source:b.source,status:'preparing',seconds:b.seconds,expires:now+86400000};await storage.put({[key]:v,[seenKey]:{source:b.source}});return {status:'new'};}
 if(!rec)return {status:'missing'};
 if(path==='/dragonfly-sent'){if(rec.status!=='preparing')return rec;const v={...rec,status:'unknown',error:'The request may have been sent. It will not be submitted again automatically.'};await storage.put({[key]:v});return {status:'sent'};}
 if(path==='/dragonfly-event'){if(rec.status!=='unknown')return rec;const v={...rec,status:'pending',event:b.event,error:'Waiting for Dragonfly',retryAfterSeconds:45};await storage.put({[key]:v});return v;}
 if(path==='/dragonfly-complete'){if(!['pending','unknown','preparing'].includes(rec.status))return rec;const v={source:rec.source,expires:rec.expires,...b.payload};await storage.put({[key]:v});return v;}
 return {status:'invalid'};
}
export async function dragonflyRoute(request,env,h){
 const requestedPath=new URL(request.url).pathname;
 if(requestedPath==='/v1/dragonfly/revoke' && request.method==='POST'){
  if(!env.JOB_COORDINATOR||!await h.isAuthorized(request,env))return Response.json({status:'failed'},{status:401});
  const user=env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName(await h.sha256Hex(request.headers.get('Authorization'))));
  return user.fetch('https://coordinator.internal/dragonfly-revoke',{method:'POST',headers:{'Content-Type':'application/json'},body:'{}'});
 }
 // Two independent operator gates. This checkpoint sets neither; no deployment.
 if(env.DRAGONFLY_ENABLED!=='true'||env.DRAGONFLY_UPLOAD_VERIFIED!=='true'||!env.HF_DRAGONFLY_TOKEN)return Response.json({status:'disabled',error:'Dragonfly is a separate private test, not enabled for recordings.'},{status:503});
 if(!env.JOB_COORDINATOR||!await h.isAuthorized(request,env))return Response.json({status:'failed',error:'Connect cloud access first.'},{status:401});
 const call=async(stub,path,b)=>(await stub.fetch('https://coordinator.internal'+path,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(b)})).json();
 const user=env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName(await h.sha256Hex(request.headers.get('Authorization'))));
 const path=new URL(request.url).pathname;
 if(request.method!=='POST')return Response.json({status:'invalid'},{status:405});
 if(path==='/v1/dragonfly/consent')return Response.json(await call(user,'/dragonfly-consent',{version:request.headers.get('X-Dragonfly-Consent')}));
 if(request.headers.get('X-Dragonfly-Consent')!==DRAGONFLY_CONSENT)return Response.json({status:'consent-required'},{status:403});
 const job=request.headers.get('X-Note-Id')||'',digest=request.headers.get('X-Audio-Sha256')||'',language=request.headers.get('X-Audio-Language')||'auto';
 if(!/^[A-Za-z0-9_-]{1,80}$/.test(job)||!/^[a-f0-9]{64}$/.test(digest)||!['auto','en','te','hi'].includes(language))return Response.json({status:'invalid'},{status:400});
 const b={job,source:digest+':'+language};
 let old=await call(user,'/dragonfly-get',b);
 const finish=async payload=>{await call(user,'/dragonfly-complete',{...b,payload});return Response.json(payload);};
 const poll=async rec=>{try{const out=await dragonflyPoll({event:rec.event,seconds:rec.seconds,key:env.HF_DRAGONFLY_TOKEN,fetchImpl:env.DRAGONFLY_FETCH||fetch});if(out.status==='done')return finish(out);return Response.json(out);}catch{return Response.json({status:'pending',retryAfterSeconds:60,error:'Original result is unavailable. No new inference submitted.'});}};
 if(path==='/v1/dragonfly/status'){if(old.status==='pending')return poll(old);return Response.json(old);}
 if(path!=='/v1/dragonfly/transcribe')return Response.json({status:'invalid'},{status:404});
 if(!['missing','paused-before-upload'].includes(old.status))return old.status==='pending'?poll(old):Response.json(old);
 const {bytes,tooLarge}=await h.readBoundedBody(request,2880044);const seconds=tooLarge?null:geminiWaveSeconds(bytes);
 if(!seconds||seconds>90.001)return Response.json({status:'invalid',error:'Dragonfly preview accepts a complete WAV up to 90 seconds. No truncation or automatic splitting.'},{status:400});
 if([...new Uint8Array(await crypto.subtle.digest('SHA-256',bytes))].map(x=>x.toString(16).padStart(2,'0')).join('')!==digest)return Response.json({status:'invalid',error:'Audio identity mismatch'},{status:400});
 const start=await call(user,'/dragonfly-begin',{...b,seconds});if(start.status!=='new')return Response.json(start);
 const account=env.JOB_COORDINATOR.get(env.JOB_COORDINATOR.idFromName('account'));
 const budget=await call(account,'/dragonfly-budget',{epoch:env.DRAGONFLY_BUDGET_EPOCH,max:Number(env.DRAGONFLY_BUDGET_MAX)});
 if(budget.status!=='reserved')return finish({status:'paused-before-upload',error:'Dragonfly free allowance is paused. No audio sent to Hugging Face. Keep this recording and retry after capacity returns, or choose an existing provider deliberately.'});
 let file;try{file=await dragonflyUpload({bytes,key:env.HF_DRAGONFLY_TOKEN,fetchImpl:env.DRAGONFLY_FETCH||fetch});}catch{return finish({status:'failed-final',error:'Dragonfly upload was not confirmed. No inference automatically retried.'});}
 const sent=await call(user,'/dragonfly-sent',b);if(sent.status!=='sent')return Response.json(sent);
 try{const event=await dragonflySubmit({file,language,key:env.HF_DRAGONFLY_TOKEN,fetchImpl:env.DRAGONFLY_FETCH||fetch});return Response.json(await call(user,'/dragonfly-event',{...b,event}));}catch{return Response.json({status:'unknown',error:'Dragonfly submission outcome is unknown. It will not be resubmitted automatically.'});}
}
