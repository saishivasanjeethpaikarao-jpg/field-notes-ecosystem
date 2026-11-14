// Inactive until the authenticated upload schema and retention path are validated.
export const DRAGONFLY_MODEL='balasriharsha/dragonfly';
export const DRAGONFLY_REVISION='d84fdaeaf6d2c63e57f87f57f9de7c2648938ce6';
export const DRAGONFLY_CONSENT='dragonfly-preview-2026-11-14-v1';
const BASE='https://saishiva23-field-notes-dragonfly-test.hf.space';
const langs={auto:'auto',en:'english',te:'telugu',hi:'hindi'};
export function dragonflyResult(data,seconds){
 if(!Array.isArray(data)||typeof data[0]!=='string'||!data[0].trim())throw Error('unconfirmed');
 const m=data[1];
 if(m?.model!==DRAGONFLY_MODEL||m.revision!==DRAGONFLY_REVISION||!Number.isFinite(m.audio_seconds)||Math.abs(m.audio_seconds-seconds)>.05)throw Error('mismatch');
 return {status:'done',text:data[0].trim(),summary:'',summaryStatus:'disabled-for-safety',engine:DRAGONFLY_MODEL,revision:DRAGONFLY_REVISION,speakersSeparated:false};
}
export async function dragonflyUpload({bytes,key,fetchImpl=fetch}){
 const body=new FormData();body.append('files',new Blob([bytes],{type:'audio/wav'}),'recording.wav');
 const r=await fetchImpl(BASE+'/gradio_api/upload',{method:'POST',signal:AbortSignal.timeout(45000),headers:{Authorization:'Bearer '+key},body});
 if(!r.ok)throw Error('upload');
 const a=await r.json();
 // Only an absolute Gradio cache path can be passed back to the private service.
 if(!Array.isArray(a)||a.length!==1||typeof a[0]!=='string'||!a[0].startsWith('/tmp/gradio/')||a[0].includes('..'))throw Error('upload-shape');
 return {path:a[0],meta:{_type:'gradio.FileData'}};
}
export async function dragonflySubmit({file,language,key,fetchImpl=fetch}){
 if(!Object.hasOwn(langs,language))throw Error('language');
 const r=await fetchImpl(BASE+'/gradio_api/call/transcribe',{method:'POST',signal:AbortSignal.timeout(45000),headers:{Authorization:'Bearer '+key,'Content-Type':'application/json'},body:JSON.stringify({data:[file,langs[language],false]})});
 if(!r.ok)throw Error('submit');
 const a=await r.json();if(typeof a.event_id!=='string'||! /^[a-f0-9]{16,80}$/i.test(a.event_id))throw Error('event');return a.event_id;
}
export async function dragonflyPoll({event,key,seconds,fetchImpl=fetch}){
 if(!/^[a-f0-9]{16,80}$/i.test(event))throw Error('event');
 const r=await fetchImpl(BASE+'/gradio_api/call/transcribe/'+event,{signal:AbortSignal.timeout(90000),headers:{Authorization:'Bearer '+key}});
 if(!r.ok)throw Error('poll');
 // Bounded streamed SSE read, no transcript/body logging and no inference retry.
 const reader=r.body.getReader(),decoder=new TextDecoder();let text='';
 try{while(true){const x=await reader.read();if(x.done)break;text+=decoder.decode(x.value,{stream:true});if(text.length>131072)throw Error('large-result');}}finally{await reader.cancel().catch(()=>{});}
 const blocks=text.split(/\r?\n\r?\n/);
 if(blocks.some(b=>/^event: error\r?$/m.test(b)))return {status:'failed-final',error:'Dragonfly rejected or failed this recording. No automatic inference retry. Original audio is kept.'};
 const complete=blocks.find(b=>/^event: complete\r?$/m.test(b));
 if(!complete)return {status:'pending',retryAfterSeconds:45,error:'Waiting for the original Dragonfly result. No new inference submitted.'};
 const data=complete.split(/\r?\n/).filter(x=>x.startsWith('data:')).map(x=>x.slice(5).trimStart()).join('\n');
 return dragonflyResult(JSON.parse(data),seconds);
}
