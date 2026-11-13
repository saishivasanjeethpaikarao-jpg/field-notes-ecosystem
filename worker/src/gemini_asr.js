import {Buffer} from 'node:buffer';
const ENDPOINT = 'https://generativelanguage.googleapis.com/v1beta/interactions';
export const GEMINI_MODEL = 'gemini-3.5-transcribe';
export const GEMINI_CONSENT_VERSION = 'gemini-unpaid-2026-11-13-v1';
const LANGUAGES = {te:'te-IN', hi:'hi-IN', en:'en-IN'};
export function geminiRequest(bytes, mimeType = 'audio/wav', language = 'auto') {
  if (!['audio/wav', 'audio/aac'].includes(mimeType)) throw Error('Unsupported recording format.');
  if (language !== 'auto' && !LANGUAGES[language]) throw Error('Unsupported language setting.');
  const base64=Buffer.from(bytes.buffer,bytes.byteOffset,bytes.byteLength).toString('base64');
  const transcription_config = {mode:{type:'verbatim'}};
  if (language !== 'auto') transcription_config.language_codes = [LANGUAGES[language]];
  return {model:`models/${GEMINI_MODEL}`, input:[{type:'audio', data:base64, mime_type:mimeType}], generation_config:{transcription_config}, store:false};
}
// Stream the large base64 field rather than run JSON.stringify over ~13MB.
// Native Buffer avoids JS spreading every sample, important on Workers Free.
export function geminiRequestStream(bytes,mimeType='audio/wav',language='auto'){
 const b64=Buffer.from(bytes.buffer,bytes.byteOffset,bytes.byteLength).toString('base64');
 return geminiPreparedStream([new Response(b64)],mimeType,language);
}
export function geminiPreparedStream(parts,mimeType='audio/wav',language='auto'){
 const small=geminiRequest(new Uint8Array(0),mimeType,language),encode=new TextEncoder();
 const split=JSON.stringify(small).replace('"data":""','"data":"__AUDIO__"').split('__AUDIO__');
 async function* chunks(){yield encode.encode(split[0]);for(const part of parts){const reader=part.body.getReader();try{for(;;){const {done,value}=await reader.read();if(done)break;yield value;}}finally{reader.releaseLock();}}yield encode.encode(split[1]);}
 const iterator=chunks();return new ReadableStream({async pull(controller){const r=await iterator.next();if(r.done)controller.close();else controller.enqueue(r.value);}});
}
export function parseGeminiResponse(body, language = 'auto') {
  if (body.status !== 'completed' || body.model !== GEMINI_MODEL) throw Error('Speech processing did not complete.');
  const steps = body.steps;
  if (!Array.isArray(steps)) throw Error('Speech service returned an unknown result format.');
  const text = steps.filter(s => s.type === 'model_output').flatMap(s => Array.isArray(s.content) ? s.content : []).filter(c => c.type === 'text' && typeof c.text === 'string').map(c => c.text).join('\n').trim();
  if (!text) throw Error('Speech service returned no usable transcript.');
  return {text, summary:'', summaryStatus:'disabled-for-safety', engine:GEMINI_MODEL, requestedLanguage:language, speakers:false};
}
export async function geminiTranscribe({bytes, mimeType, language = 'auto', key, fetchImpl = fetch, preparedBody}) {
  if (!key) throw Error('Speech service is not configured.');
  const response = await fetchImpl(ENDPOINT, {method:'POST',headers:{'Content-Type':'application/json','x-goog-api-key':key},body:preparedBody||geminiRequestStream(bytes,mimeType,language),duplex:'half',signal:AbortSignal.timeout(180000)});
  // Never propagate provider error bodies: they may contain private context.
  if (!response.ok) {
    const error = new Error(response.status === 429 ? 'Free speech quota is unavailable. No fallback was used.' : 'Speech service did not return a transcript. No fallback was used.');
    error.status = response.status;
    throw error;
  }
  return parseGeminiResponse(await response.json(),language);
}
