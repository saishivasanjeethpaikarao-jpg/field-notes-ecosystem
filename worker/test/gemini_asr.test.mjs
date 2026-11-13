import test from 'node:test';
import assert from 'node:assert/strict';
import {geminiRequest,geminiRequestStream,parseGeminiResponse,geminiTranscribe} from '../src/gemini_asr.js';
const result = {status:'completed',model:'gemini-3.5-transcribe',steps:[{type:'model_output',content:[{type:'text',text:'మాటలు'}]}]};
test('Auto/verbatim inline audio, no language hint, no stored interaction',()=>{
 const p=geminiRequest(new Uint8Array([1,2,3]));
 assert.equal(p.store,false);assert.equal(p.input[0].data,'AQID');assert.equal(p.input[0].mime_type,'audio/wav');
 assert.deepEqual(p.generation_config.transcription_config,{mode:{type:'verbatim'}});
 assert.equal(p.model,'models/gemini-3.5-transcribe');
});
test('manual language is explicit BCP47 and invalid choices fail',()=>{
 for(const [a,b] of [['te','te-IN'],['hi','hi-IN'],['en','en-IN']]) assert.deepEqual(geminiRequest(new Uint8Array([1]),'audio/aac',a).generation_config.transcription_config.language_codes,[b]);
 assert.throws(()=>geminiRequest(new Uint8Array([1]),'audio/wav','ta'));
 assert.throws(()=>geminiRequest(new Uint8Array([1]),'image/png'));
});
test('actual observed steps shape parsed without summary or detected-language claim',()=>{
 assert.deepEqual(parseGeminiResponse(result),{text:'మాటలు',summary:'',summaryStatus:'disabled-for-safety',engine:'gemini-3.5-transcribe',requestedLanguage:'auto',speakers:false});
});
test('incomplete, wrong model and empty success cannot replace prior text',()=>{
 for(const body of [{...result,status:'incomplete'},{...result,model:'other'},{...result,steps:[]},{...result,steps:null}]) assert.throws(()=>parseGeminiResponse(body));
});
test('one HTTP attempt only; no fallback or logged provider body on quota error',async()=>{
 let calls=0;
 await assert.rejects(geminiTranscribe({bytes:new Uint8Array([1]),key:'fake-test',fetchImpl:async()=>{calls++;return {ok:false,status:429,json:()=>{throw Error('must not read private error body')}}}}),/No fallback/);
 assert.equal(calls,1);
});
test('success sends credential header only, never in URL or payload',async()=>{
 let seen;
 const r=await geminiTranscribe({bytes:new Uint8Array([1]),key:'fake-test',fetchImpl:async(url,options)=>{seen={url,options};return {ok:true,json:async()=>result}}});
 assert.equal(r.text,'మాటలు');assert.equal(seen.options.headers['x-goog-api-key'],'fake-test');assert.ok(!seen.url.includes('fake-test'));assert.ok(!(await new Response(seen.options.body).text()).includes('fake-test'));
});

test('streamed request preserves full five-minute byte payload and config',async()=>{
 const b=new Uint8Array(9600044);for(let i=0;i<b.length;i+=1021)b[i]=i%251;
 const payload=JSON.parse(await new Response(geminiRequestStream(b,'audio/wav','hi')).text());
 assert.deepEqual(Buffer.from(payload.input[0].data,'base64'),Buffer.from(b));
 assert.equal(payload.store,false);assert.deepEqual(payload.generation_config.transcription_config.language_codes,['hi-IN']);
});
