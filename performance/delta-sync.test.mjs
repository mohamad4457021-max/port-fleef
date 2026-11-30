// Isolated regression harness; no real authentication, HTTP, Supabase or IndexedDB.
import {SECTIONS,makeDelta,applyDelta,packDelta,pendingDelta,readPending} from './delta-sync.mjs';
const assert=(x,msg)=>{if(!x)throw Error(msg)};
const equal=(a,b)=>JSON.stringify(a)===JSON.stringify(b);
const bytes=x=>new TextEncoder().encode(JSON.stringify(x)).length;
const fixture=n=>({version:1,...Object.fromEntries(SECTIONS.map(k=>[k,[]])),assets:Array.from({length:n},(_,i)=>({id:'a'+i,code:'A'+i,meter:100,notes:'سجل اختبار معزول'}))});
const clone=x=>JSON.parse(JSON.stringify(x));
const expectError=(fn,code)=>{let caught=false;try{fn()}catch(e){caught=e.message===code}assert(caught,'expected '+code)};
const results=[];
for(const n of [25000,50000]){
 const base=fixture(n),next=clone(base);next.assets[13].meter=101;next.audit.unshift({id:'event',action:'تعديل'});
 const patch=packDelta(base,next);assert(equal(applyDelta(base,patch),next),'large fixture roundtrip');
 results.push({records:n,snapshotBytes:bytes(next),patchBytes:bytes(patch),roundTrip:true});
}
const base=fixture(50),next=clone(base);next.assets[2].meter=110;next.assets.splice(1,1);next.assets.reverse();next.audit.unshift({id:'new'});
const patch=makeDelta(base,next);
assert(equal(applyDelta(base,patch),next),'delete, update, order and prepend');
expectError(()=>applyDelta(base,{version:1,sections:{unknown:{}}}),'INVALID_PATCH');
expectError(()=>applyDelta(base,{version:1,sections:{assets:{remove:['a1','a1'],upsert:[],prepend:[]}}}),'INVALID_IDS');
expectError(()=>applyDelta(base,{version:1,sections:{assets:{remove:[],upsert:[],prepend:[],order:['a0']}}}),'INVALID_ORDER');
expectError(()=>packDelta(base,next,{maxBytes:1}),'PATCH_TOO_LARGE');
class MockServer{
 constructor(state){this.state=clone(state);this.revision=7;this.archive=new Map();this.queue=Promise.resolve();this.commits=0}
 save(raw,network='online'){
  const task=this.queue.then(()=>{
   if(network==='before')throw Error('OFFLINE');
   const {expected,patch}=readPending(raw);
   if(expected===this.revision){
    const candidate=applyDelta(this.state,patch);
    if(!equal(candidate,this.state)){this.archive.set(this.revision,this.state);this.state=candidate;this.revision++;this.commits++}
   }else if(expected===this.revision-1&&this.archive.has(expected)&&equal(applyDelta(this.archive.get(expected),patch),this.state)){
    // Retried acknowledgement, no second commit.
   }else throw Error('REVISION_CONFLICT');
   if(network==='after')throw Error('ACK_LOST');
   return this.revision;
  });this.queue=task.catch(()=>{});return task;
 }
}
const server=new MockServer(base), pending=[];
for(let i=0;i<50;i++){const s=clone(base);s.assets[i].meter=101+i;pending.push(pendingDelta(7,base,s))}
const concurrent=await Promise.allSettled(pending.map(x=>server.save(x)));
assert(concurrent.filter(x=>x.status==='fulfilled').length===1,'one winner');
assert(concurrent.filter(x=>x.status==='rejected'&&x.reason.message==='REVISION_CONFLICT').length===49,'49 stale writers rejected');
assert(server.commits===1&&server.revision===8&&server.state.assets.length===50,'no lost rows');
const rebase=async()=>{for(let i=1;i<50;i++){const b=clone(server.state),n=clone(b);n.assets[i].meter=101+i;await server.save(pendingDelta(server.revision,b,n))}};
await rebase();assert(server.commits===50&&server.state.assets.every((x,i)=>x.meter===101+i),'all 50 disjoint edits after explicit rebase');
const before=clone(server.state),changed=clone(before);changed.assets[0].meter=999;
const raw=pendingDelta(server.revision,before,changed),rev=server.revision;
try{await server.save(raw,'before');throw Error('accepted offline')}catch(e){assert(e.message==='OFFLINE','precommit offline')}
assert(server.revision===rev,'no commit on offline');
try{await server.save(raw,'after');throw Error('ack unexpectedly delivered')}catch(e){assert(e.message==='ACK_LOST','postcommit lost ack')}
assert(server.revision===rev+1,'exactly one commit despite lost ack');
assert(await server.save(raw)===rev+1&&server.commits===51,'immutable retry idempotent');
assert(server.state.assets[0].meter===999,'offline edit preserved');
results.push({simulatedClients:50,initialAccepted:1,initialConflicts:49,acceptedAfterExplicitRebase:50,offlineBeforeCommit:'pass',lostAcknowledgement:'pass',retryNoDoubleWrite:'pass'});
console.log(JSON.stringify(results));
