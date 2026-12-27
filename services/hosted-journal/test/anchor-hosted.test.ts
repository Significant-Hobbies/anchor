import { beforeAll, afterAll, describe, expect, it, vi } from 'vitest';
import { Miniflare } from 'miniflare';
import { readFileSync } from 'node:fs';
import { JournalCipher, HostedJournalError, ownerKey, snapshotDigest, newRecord, canonicalJson, sha256, type HostedPrincipal, type StageInput,
  type ReplicaAuthorization } from 'significant-hobbies-hub/hosted-journal';
import { AnchorHostedJournal } from '../src/journal';
import { AnchorHostedRuntime } from '../src/runtime';
import { anchorPolicy, parsePayload, type AnchorKind } from '../src/policy';
import { PlannerDay } from '../src/planner-day';
import { scheduleCategory } from '../src/quarter-review';

let mf: Miniflare;
let db: D1Database;
let cipher: JournalCipher;
const authorized: ReplicaAuthorization = owner => {
  if (!owner.native_allowed) throw new HostedJournalError('consent_changed','Synthetic grant revoked.');
};
const mcp: ReplicaAuthorization = owner => {
  if (!owner.mcp_allowed) throw new HostedJournalError('consent_changed','Synthetic MCP revoked.');
};
const owner = (): HostedPrincipal => ({issuer:'https://synthetic.auth0.com/',subject:`google-oauth2|${crypto.randomUUID()}`,appleOwnerFingerprint:crypto.randomUUID().replaceAll('-','').repeat(2)});
const requestId = () => crypto.randomUUID();
const idle = {activeSessionID:null,planBlockID:null,capturePending:false};
const sourceDate = new Date(1000000).toISOString();
const date = (ms: number) => new Date(ms).toISOString();
const plan = {title:'Disposable planner fixture',plannedStart:date(2000000),plannedSeconds:1800,kindRaw:'focus',flexibilityRaw:'flexible',projectID:null};
const fixtureRecord = <K extends AnchorKind>(kind: K,id: string,data:unknown) => ({kind,id,payload:JSON.stringify(data),sourceModifiedAt:1000});
const templateFixture = {title:'Synthetic schedule',projectID:null,createdAt:sourceDate,updatedAt:sourceDate,archivedAt:null,
  startMinutesFromMidnight:180,plannedSeconds:900,weekdayMask:0,kindRaw:'routine',flexibilityRaw:'flexible',isBehaviorHabit:false,
  habitUsesSuggestedTime:false,habitVersion:1,graduatedAt:null,habitLevelStartedAt:null,lastProgressPromptedAt:null};

beforeAll(async()=>{
  mf=new Miniflare({workers:[{config:{name:'anchor-journal-test',compatibilityDate:'2026-10-19',manifest:{mainModule:'index.js',modules:{'index.js':{type:'esm',contents:'export default {fetch(){return new Response("isolated synthetic fixture")}}'}}},env:{DB:{type:'d1',id:'anchor-journal-test'}}}}]});
  db=await mf.getD1Database('DB') as unknown as D1Database;
  const schema=readFileSync(new URL(import.meta.resolve('significant-hobbies-hub/hosted-journal/schema.sql')),'utf8');
  expect(readFileSync(new URL('../migrations/0001_shared_hosted_journal.sql',import.meta.url),'utf8')).toBe(schema);
  const grants=readFileSync(new URL('../migrations/0002_anchor_replica_grants.sql',import.meta.url),'utf8');
  await db.batch((schema+'\n'+grants).split(';').filter(statement=>statement.trim()).map(statement=>db.prepare(statement)));
  const calendar=readFileSync(new URL('../migrations/0003_anchor_calendar_publisher.sql',import.meta.url),'utf8');
  await db.batch(calendar.split('-- calendar-receipt-fence').filter(statement=>statement.trim()).map(statement=>db.prepare(statement)));
  const key=await crypto.subtle.generateKey({name:'AES-GCM',length:256},false,['encrypt','decrypt']);
  if (!('type' in key)) throw new Error('Expected synthetic symmetric key');
  cipher=new JournalCipher('synthetic-v1',new Map([['synthetic-v1',key]]));
});
afterAll(async()=>{await mf?.dispose()});

async function qualify(extra:StageInput<AnchorKind>['records']=[]) {
  const principal=owner();
  let clock=1_000_000;
  const journal=new AnchorHostedJournal(db,cipher,()=>clock);
  const authority=await journal.store.prepare(principal,'d'.repeat(64));
  const epoch=authority.epoch;
  const input=[fixtureRecord('timerState','active',idle),...extra];
  const records:Awaited<ReturnType<typeof journal.replica.stage>>['records']=[];
  for(let offset=0;offset<input.length;offset+=20) {
    const batch=await journal.replica.stage(principal,{epoch,requestId:requestId(),records:input.slice(offset,offset+20)},authorized);
    records.push(...batch.records);
  }
  const staged={records};
  await journal.replica.activate(principal,{epoch,count:staged.records.length,digest:await snapshotDigest(staged.records)},authorized);
  return {journal,principal,epoch,staged,clock:(value:number)=>{clock=value}};
}

function timerVersion(status:Awaited<ReturnType<AnchorHostedJournal['timer']['status']>>) {return status.timer.version;}

describe('Hosted pure reads under concurrent native writes',()=>{
  const tag=(name:string)=>({name,tintIndex:1,createdAt:sourceDate,archivedAt:null});
  it('retries a real D1 CAS invalidation and returns the exact newly committed native version',async()=>{
    const id=requestId(),{journal,principal,epoch,staged}=await qualify([fixtureRecord('savedTag',id,tag('Before'))]);
    const original=staged.records.find(row=>row.id===id)!;
    const read=journal.store.read.bind(journal.store);
    let writes=0,reads=0,committedVersion='';
    const spy=vi.spyOn(journal.store,'read').mockImplementation(async(owner,kind,key)=>{
      const row=await read(owner,kind,key);
      if(kind==='savedTag'&&key===id) {
        reads++;
        if(writes===0){writes++;
          const commit=await journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'savedTag',id,
            expectedVersion:original.version,payload:JSON.stringify(tag('After native save'))}]},authorized);
          committedVersion=commit.records[0]!.version;
        }
      }
      return row;
    });
    try {
      const current=await journal.get(principal,{epoch,kind:'savedTag',id},mcp);
      expect(current.record?.version).toBe(committedVersion);
      expect(parsePayload({...current.record!,kind:'savedTag'})?.name).toBe('After native save');
      expect(current.sequence).toBe((await journal.store.authority(principal)).sequence);
      expect(writes).toBe(1);expect(reads).toBeGreaterThanOrEqual(3);
    } finally {spy.mockRestore();}
  });
  it('rechecks original consent and refuses to return or reread a record after revocation',async()=>{
    const id=requestId(),{journal,principal,epoch}=await qualify([fixtureRecord('savedTag',id,tag('Private synthetic'))]);
    const read=journal.store.read.bind(journal.store);let reads=0;
    const spy=vi.spyOn(journal.store,'read').mockImplementation(async(owner,kind,key)=>{
      const row=await read(owner,kind,key);
      if(kind==='savedTag'&&key===id){reads++;await journal.store.revoke(owner,'mcp');}
      return row;
    });
    try {await expect(journal.get(principal,{epoch,kind:'savedTag',id},mcp)).rejects.toMatchObject({code:'consent_changed'});expect(reads).toBe(1);}
    finally {spy.mockRestore();}
  });
  it('settles idle timer inspection under an unrelated native write and bounds continued read churn',async()=>{
    const id=requestId(),{journal,principal,epoch,staged}=await qualify([fixtureRecord('savedTag',id,tag('Initial'))]);
    const read=journal.store.read.bind(journal.store);let current=staged.records.find(row=>row.id===id)!,commits=0;
    let insideWrite=false,trigger:'timerState'|'savedTag'='timerState';
    const spy=vi.spyOn(journal.store,'read').mockImplementation(async(owner,kind,key)=>{
      const row=await read(owner,kind,key);
      if(!insideWrite&&kind===trigger&&(trigger==='timerState'?commits===0:key===id)) {
        insideWrite=true;
        try {
          const result=await journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'savedTag',id,
            expectedVersion:current.version,payload:JSON.stringify(tag('Concurrent '+(++commits)))}]},authorized);
          current=result.records[0]!;
        } finally {insideWrite=false;}
      }
      return row;
    });
    try {
      expect((await journal.timer.status(principal,epoch,mcp)).session).toBeNull();
      expect(commits).toBe(1);
      trigger='savedTag';
      await expect(journal.get(principal,{epoch,kind:'savedTag',id},mcp)).rejects.toMatchObject({code:'conflict'});
      expect(commits).toBe(4); // three bounded pure-record attempts
    } finally {spy.mockRestore();}
  });
});

describe('Native owner-bound calendar publication',()=>{
  const publisherA='a'.repeat(64),publisherB='b'.repeat(64),publisherC='c'.repeat(64);
  const calendarBlock=(extra:object={})=>({...plan,kindRaw:'commitment',flexibilityRaw:'fixed',createdAt:sourceDate,updatedAt:sourceDate,stateRaw:'planned',
    templateID:null,templateOccurrenceDay:null,isTemplateOverride:false,sessionID:null,actualStartedAt:null,actualEndedAt:null,isUnplannedTimeLog:false,
    integrationProtection:'calendar',privateDeletionProtected:false,...extra});
  const mapped=(status:{calendarBlockCount:number;calendarBlockDigest:string})=>({mappedBlockCount:status.calendarBlockCount,mappedBlockDigest:status.calendarBlockDigest,mappingFingerprint:'f'.repeat(64)});
  it('only accepts an explicit native edit of the same imported occurrence and preserves its links',async()=>{
    const id=requestId(),other=requestId();
    const {journal,principal,epoch,staged}=await qualify([fixtureRecord('planBlock',id,calendarBlock({privateDeletionProtected:true})),
      fixtureRecord('planBlock',other,calendarBlock({integrationProtection:'both'}))]);
    const version=(key:string)=>staged.records.find(row=>row.id===key)!.version;
    const args={...plan,epoch,requestId:requestId(),id,expectedVersion:version(id),confirm:true,action:'save_plan_block',
      title:'Replanned',plannedStart:date(4000000),calendarOverride:true};
    await expect(journal.execute(principal,args,mcp)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.execute(principal,{...args,id:other,expectedVersion:version(other)},authorized,true)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.execute(principal,{...args,calendarOverride:undefined},authorized,true)).rejects.toMatchObject({code:'protected_record'});
    const result=await journal.execute(principal,args,authorized,true);
    expect(await journal.execute(principal,args,authorized,true)).toEqual(result);
    expect(result.records.map(row=>row.kind)).toEqual(['planBlock','divergenceEvent']);
    expect(parsePayload({...result.records[0]!,kind:'planBlock'})).toMatchObject({title:'Replanned',isTemplateOverride:true,
      integrationProtection:'calendar',privateDeletionProtected:true});
    await expect(journal.execute(principal,{...args,requestId:requestId()},authorized,true)).rejects.toMatchObject({code:'conflict'});
    const again=await journal.execute(principal,{...args,requestId:requestId(),expectedVersion:result.records[0]!.version,title:'Edited again'},authorized,true);
    expect(again.records[0]!.id).toBe(id);
  });
  it('claims one publisher only with complete exact migrated IDs, applies idempotent safe imports and prevents stale resurrection',async()=>{
    const existing=requestId(),newID=requestId();
    const {journal,principal,epoch,staged}=await qualify([fixtureRecord('planBlock',existing,calendarBlock())]);
    const original=staged.records.find(row=>row.id===existing)!;
    const status=await journal.calendar.status(principal,{epoch},publisherA,authorized);
    expect(status).toEqual({isPublisher:false,publisherRevision:null,mappingFingerprint:null,calendarBlockCount:1,calendarBlockDigest:await sha256(existing)});
    const claim={epoch,requestId:requestId(),confirm:true as const,expectedPublisherRevision:null,...mapped(status)};
    await expect(journal.calendar.claim(principal,{...claim,mappedBlockCount:0},publisherA,authorized)).rejects.toMatchObject({code:'conflict'});
    const grant=await journal.calendar.claim(principal,claim,publisherA,authorized);
    expect(await journal.calendar.claim(principal,claim,publisherA,authorized)).toEqual(grant);
    expect((await journal.calendar.status(principal,{epoch},publisherB,authorized)).isPublisher).toBe(false);
    const create={epoch,requestId:requestId(),confirm:true as const,publisherRevision:grant.publisherRevision,...mapped(status),operations:[{action:'create' as const,id:newID,expectedVersion:null,title:'Synthetic imported event',plannedStart:date(3000000),plannedSeconds:600}]};
    await expect(journal.calendar.apply(principal,create,publisherB,authorized)).rejects.toMatchObject({code:'consent_changed'});
    const created=await journal.calendar.apply(principal,create,publisherA,authorized);
    expect(await journal.calendar.apply(principal,create,publisherA,authorized)).toEqual(created);
    expect(await journal.calendar.apply(principal,create,publisherA,authorized,true)).toEqual(created);
    expect(parsePayload({...created.records[0]!,kind:'planBlock'})!.integrationProtection).toBe('calendar');
    const nextStatus=await journal.calendar.status(principal,{epoch},publisherA,authorized);
    expect(nextStatus.calendarBlockCount).toBe(2);
    expect(nextStatus.calendarBlockDigest).toBe(await sha256([existing,newID].sort().join('\n')));
    await expect(journal.calendar.apply(principal,{...create,requestId:requestId()},publisherA,authorized)).rejects.toMatchObject({code:'conflict'});
    // Recovery cannot publish a previously selected but interrupted event.
    const cancelledID=requestId(),cancelled={...create,...mapped(nextStatus),requestId:requestId(),operations:[{...create.operations[0]!,id:cancelledID}]};
    const stopped=await journal.calendar.apply(principal,cancelled,publisherA,authorized,true);
    expect(stopped).toMatchObject({state:'cancelled',records:[]});
    expect(await journal.calendar.apply(principal,cancelled,publisherA,authorized)).toEqual(stopped);
    expect((await journal.get(principal,{epoch,kind:'planBlock',id:cancelledID},mcp)).record).toBeNull();
    // Concurrent original dispatch and resolution can commit at most once.
    const racedID=requestId(),race={...cancelled,requestId:requestId(),operations:[{...cancelled.operations[0]!,id:racedID}]};
    const results=await Promise.all([journal.calendar.apply(principal,race,publisherA,authorized,true),journal.calendar.apply(principal,race,publisherA,authorized)]);
    expect(results[0]).toEqual(results[1]);
    const observed=(await journal.get(principal,{epoch,kind:'planBlock',id:racedID},mcp)).record;
    expect(Boolean(observed)).toBe(results[0].state==='applied');
    if(observed)await journal.calendar.remove(principal,{epoch,requestId:requestId(),confirm:true,id:racedID,expectedVersion:observed.version},authorized);

    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'planBlock',id:existing,
      expectedVersion:original.version,payload:JSON.stringify({...calendarBlock(),title:'Bypass synthetic publisher'})}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    const edit={epoch,requestId:requestId(),confirm:true as const,publisherRevision:grant.publisherRevision,...mapped(nextStatus),operations:[{action:'update' as const,id:existing,expectedVersion:original.version,title:'Updated source event',plannedStart:date(4000000),plannedSeconds:1200}]};
    const updated=await journal.calendar.apply(principal,edit,publisherA,authorized);
    expect(updated.records[0]!.id).toBe(existing);
    expect(parsePayload({...updated.records[0]!,kind:'planBlock'})!.title).toBe('Updated source event');
    await expect(journal.calendar.apply(principal,{...edit,requestId:requestId()},publisherA,authorized)).rejects.toMatchObject({code:'conflict'});
    const removed=await journal.calendar.remove(principal,{epoch,requestId:requestId(),confirm:true,id:existing,expectedVersion:updated.records[0]!.version},authorized);
    expect(removed.records.map(row=>[row.kind,row.payload===null])).toEqual([['planBlock',true],['planRemoval',false]]);
    const after=await journal.calendar.status(principal,{epoch},publisherA,authorized);
    expect(after.calendarBlockCount).toBe(1);
    const resurrect={...create,requestId:requestId(),...mapped(after),operations:[{...create.operations[0]!,id:existing}]};
    await expect(journal.calendar.apply(principal,resurrect,publisherA,authorized)).rejects.toThrow();
    expect((await journal.get(principal,{epoch,kind:'planBlock',id:existing},mcp)).record).toBeNull();
    const rawID=requestId();
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'planBlock',id:rawID,expectedVersion:null,payload:JSON.stringify(calendarBlock())}]},authorized)).rejects.toMatchObject({code:'protected_record'});
  });
  it('preserves touched and reminder-linked history and fences a concurrent old publisher without changing other native grants',async()=>{
    const touched=requestId(),both=requestId();
    const {journal,principal,epoch,staged}=await qualify([fixtureRecord('planBlock',touched,calendarBlock({isTemplateOverride:true,privateDeletionProtected:true})),
      fixtureRecord('planBlock',both,calendarBlock({integrationProtection:'both'}))]);
    const status=await journal.calendar.status(principal,{epoch},publisherA,authorized);
    const grant=await journal.calendar.claim(principal,{epoch,requestId:requestId(),confirm:true,expectedPublisherRevision:null,...mapped(status)},publisherA,authorized);
    const ownerBefore=await journal.store.authority(principal);
    const first=staged.records.find(row=>row.id===touched)!,second=staged.records.find(row=>row.id===both)!;
    const base={epoch,requestId:requestId(),confirm:true as const,publisherRevision:grant.publisherRevision,...mapped(status)};
    await expect(journal.calendar.apply(principal,{...base,operations:[{action:'remove',id:touched,expectedVersion:first.version}]},publisherA,authorized)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.calendar.remove(principal,{epoch,requestId:requestId(),confirm:true,id:both,expectedVersion:second.version},authorized)).rejects.toMatchObject({code:'protected_record'});
    const detachedRequestId=requestId();
    const detached=await journal.calendar.apply(principal,{...base,requestId:detachedRequestId,operations:[{action:'detach',id:touched,expectedVersion:first.version},{action:'detach',id:both,expectedVersion:second.version}]},publisherA,authorized);
    expect(parsePayload({...detached.records[0]!,kind:'planBlock'})).toMatchObject({title:plan.title,isTemplateOverride:true,privateDeletionProtected:true,integrationProtection:'none'});
    expect(parsePayload({...detached.records[1]!,kind:'planBlock'})!.integrationProtection).toBe('reminder');
    const empty=await journal.calendar.status(principal,{epoch},publisherA,authorized);
    await expect(journal.calendar.claim(principal,{epoch,requestId:requestId(),confirm:true,expectedPublisherRevision:grant.publisherRevision,...mapped(empty),mappingFingerprint:'e'.repeat(64)},publisherB,authorized)).rejects.toMatchObject({code:'conflict'});
    const competing=[publisherB,publisherC].map(device=>journal.calendar.claim(principal,{epoch,requestId:requestId(),confirm:true,expectedPublisherRevision:grant.publisherRevision,...mapped(empty)},device,authorized));
    const outcomes=await Promise.allSettled(competing);
    expect(outcomes.filter(value=>value.status==='fulfilled')).toHaveLength(1);
    const later=await journal.store.authority(principal);expect(later.native_revision).toBe(ownerBefore.native_revision);
    const staleID=requestId();
    await expect(journal.calendar.apply(principal,{...base,...mapped(empty),requestId:requestId(),operations:[{action:'create',id:staleID,expectedVersion:null,title:'Stale synthetic event',plannedStart:date(5000000),plannedSeconds:600}]},publisherA,authorized)).rejects.toMatchObject({code:'conflict'});
    expect(await journal.calendar.apply(principal,{...base,requestId:detachedRequestId,operations:[{action:'detach',id:touched,expectedVersion:first.version},{action:'detach',id:both,expectedVersion:second.version}]},publisherA,authorized)).toEqual(detached);
    // Exercise the actual D1 receipt trigger independently of the preflight
    // callback: a stale already-planned write cannot commit after transfer.
    await expect(journal.store.mutate(principal,authorized,`anchor:calendar:${grant.publisherRevision}:${requestId()}`,{synthetic:true},async()=>{
      const write=newRecord({kind:'planBlock' as const,id:staleID,payload:JSON.stringify(calendarBlock())},null,6000000);
      return {writes:[write],result:true};
    })).rejects.toThrow();
    expect((await journal.get(principal,{epoch,kind:'planBlock',id:staleID},mcp)).record).toBeNull();
    const winner=(await journal.calendar.status(principal,{epoch},publisherB,authorized)).isPublisher?publisherB:publisherC;
    const active=await journal.calendar.status(principal,{epoch},winner,authorized);
    const release={epoch,confirm:true as const,requestId:requestId(),publisherRevision:active.publisherRevision!,mappingFingerprint:active.mappingFingerprint!};
    const stopped=await journal.calendar.release(principal,release,winner,authorized);
    expect(stopped.isPublisher).toBe(false);
    expect(await journal.calendar.release(principal,release,winner,authorized)).toEqual(stopped);
    expect(stopped.mappingFingerprint).toBe(grant.mappingFingerprint);
    expect((await journal.store.authority(principal)).native_revision).toBe(ownerBefore.native_revision);
  });
});

describe('Anchor hosted journal typed policy and native replica',()=>{
  it('rejects private payload keys, external identifiers and malformed composite identities before any staging',()=>{
    const id=crypto.randomUUID();
    expect(()=>anchorPolicy.validate(fixtureRecord('savedTag',id,{name:'Tag',tintIndex:0,createdAt:sourceDate,archivedAt:null,keyword:'secret'}))).toThrow();
    expect(()=>anchorPolicy.validate(fixtureRecord('planBlock',id,{...plan,createdAt:sourceDate,updatedAt:sourceDate,stateRaw:'planned',
      templateID:null,templateOccurrenceDay:null,isTemplateOverride:false,sessionID:null,actualStartedAt:null,actualEndedAt:null,isUnplannedTimeLog:false,
      integrationProtection:'none',reminderExternalIdentifier:'secret'}))).toThrow();
    expect(()=>anchorPolicy.validate(fixtureRecord('threeThing','2026-12-23/0',{day:'2026-12-23',slot:1,thingID:id,title:'Fixture',isDone:false}))).toThrow();
  });
  it('fails activation with a running source session or missing checklist reference',async()=>{
    const principal=owner();const journal=new AnchorHostedJournal(db,cipher);const authority=await journal.store.prepare(principal,'b'.repeat(64));
    const epoch=authority.epoch;
    const staged=await journal.replica.stage(principal,{epoch,requestId:requestId(),records:[fixtureRecord('timerState','active',{...idle,activeSessionID:crypto.randomUUID()})]},authorized);
    await expect(journal.replica.activate(principal,{epoch,count:1,digest:await snapshotDigest(staged.records)},authorized)).rejects.toMatchObject({code:'invalid_record'});
    const f=owner(); const a=await journal.store.prepare(f,'c'.repeat(64));const item=crypto.randomUUID();
    const bad=await journal.replica.stage(f,{epoch:a.epoch,requestId:requestId(),records:[fixtureRecord('timerState','active',idle),
      fixtureRecord('checklistCheck',`${item}/2026-12-23`,{itemID:item,day:'2026-12-23',checked:true})]},authorized);
    await expect(journal.replica.activate(f,{epoch:a.epoch,count:2,digest:await snapshotDigest(bad.records)},authorized)).rejects.toMatchObject({code:'invalid_record'});
  });
  it('performs confirmed planner CRUD with stable receipts, stale CAS, encrypted feed and tombstone nonreuse',async()=>{
    const {journal,principal,epoch}=await qualify();const id=crypto.randomUUID();
    const create={epoch,requestId:requestId(),id,expectedVersion:null,confirm:true,action:'save_plan_block',...plan};
    const created=await journal.execute(principal,create,mcp);
    expect(await journal.execute(principal,create,mcp)).toEqual(created);
    await expect(journal.execute(principal,{...create,title:'Changed replay'},mcp)).rejects.toMatchObject({code:'conflict'});
    const updated=await journal.execute(principal,{...create,requestId:requestId(),expectedVersion:created.records[0]!.version,title:'Updated disposable fixture'},mcp);
    expect(parsePayload({...updated.records[0]!,kind:'planBlock'})!.title).toBe('Updated disposable fixture');
    await expect(journal.execute(principal,{...create,requestId:requestId(),expectedVersion:created.records[0]!.version},mcp)).rejects.toMatchObject({code:'conflict'});
    const get={epoch,kind:'planBlock',id};
    expect((await journal.get(principal,get,mcp)).record).toEqual(updated.records[0]);
    const deleted=await journal.execute(principal,{epoch,requestId:requestId(),id,expectedVersion:updated.records[0]!.version,confirm:true,action:'delete_plan_block'},mcp);
    expect(deleted.records[0]!.payload).toBeNull();expect((await journal.get(principal,get,mcp)).record).toBeNull();
    await expect(journal.execute(principal,{...create,requestId:requestId()},mcp)).rejects.toMatchObject({code:'conflict'});
    const changes=await journal.replica.changes(principal,{epoch,cursor:0,limit:20},authorized);
    expect(changes.changes.map(c=>c.record)).toEqual(expect.arrayContaining([created.records[0],updated.records[0],deleted.records[0]]));
    const raw=await db.prepare('SELECT sealed FROM hosted_records WHERE owner_id=?').bind(await ownerKey('anchor',principal)).all();
    expect(JSON.stringify(raw.results)).not.toContain('Disposable planner fixture');
    await expect(journal.get(owner(),get,mcp)).rejects.toMatchObject({code:'not_found'});
  });
  it('protects existing integration-linked blocks and retains replanning history',async()=>{
    const id=crypto.randomUUID();
    const {journal,principal,epoch,staged}=await qualify([fixtureRecord('planBlock',id,{...plan,createdAt:sourceDate,updatedAt:sourceDate,
      stateRaw:'planned',templateID:null,templateOccurrenceDay:null,isTemplateOverride:false,sessionID:null,actualStartedAt:null,actualEndedAt:null,isUnplannedTimeLog:false,integrationProtection:'reminder'})]);
    const block=staged.records.find(row=>row.id===id)!;
    await expect(journal.execute(principal,{epoch,requestId:requestId(),id,expectedVersion:block.version,confirm:true,action:'delete_plan_block'},mcp)).rejects.toMatchObject({code:'protected_record'});
    const payload=parsePayload({...block,kind:'planBlock'})!;
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'planBlock',id,expectedVersion:block.version,payload:JSON.stringify({...payload,integrationProtection:'none'})}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    const create={epoch,requestId:requestId(),id:crypto.randomUUID(),expectedVersion:null,confirm:true,action:'save_plan_block',...plan};
    const created=await journal.execute(principal,create,mcp);
    const changed=await journal.execute(principal,{...create,requestId:requestId(),expectedVersion:created.records[0]!.version,plannedSeconds:3600},mcp);
    expect(changed.records.map(row=>row.kind)).toEqual(['planBlock','divergenceEvent']);
    await expect(journal.execute(principal,{epoch,requestId:requestId(),id:create.id,expectedVersion:changed.records[0]!.version,confirm:true,action:'delete_plan_block'},mcp)).rejects.toMatchObject({code:'protected_record'});
  });
  it('fences native attempts to compete with the logical timer and stale or revoked MCP reads',async()=>{
    const {journal,principal,epoch,staged}=await qualify();
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'timerState',id:'active',expectedVersion:staged.records[0]!.version,payload:JSON.stringify(idle)}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    await journal.store.revoke(await journal.store.authority(principal),'mcp');
    await expect(journal.timer.status(principal,epoch,mcp)).rejects.toMatchObject({code:'consent_changed'});
  });
});

describe('Anchor server logical timer',()=>{
  it('preserves planned focus time across pause/resume and late completion with one atomic linked block history',async()=>{
    const {journal,principal,epoch,clock}=await qualify(); const id=crypto.randomUUID(); const sessionID=crypto.randomUUID();
    const block=await journal.execute(principal,{epoch,requestId:requestId(),id,expectedVersion:null,confirm:true,action:'save_plan_block',...plan},mcp);
    let status=await journal.timer.status(principal,epoch,mcp);
    const start={epoch,requestId:requestId(),expectedTimerVersion:timerVersion(status),confirm:true,action:'start_focus',sessionID,minutes:25,intent:plan.title,planBlockID:id,expectedPlanVersion:block.records[0]!.version};
    const started=await journal.timer.execute(principal,start,mcp);
    expect(started.records.map(row=>row.kind)).toEqual(['focusSession','timerState','planBlock']);
    expect(started.deviceEffectsConfirmed).toBe(false);
    status=await journal.timer.status(principal,epoch,mcp);expect(status.deadline).toBe(2_500_000);
    const action=(name:string)=>({action:name,epoch,requestId:requestId(),expectedTimerVersion:status.timer.version,expectedSessionVersion:status.session!.version,confirm:true,sessionID});
    clock(1_300_000);await journal.timer.execute(principal,action('pause_focus'),mcp);
    clock(1_900_000);status=await journal.timer.status(principal,epoch,mcp);expect(status.elapsedSeconds).toBe(300);expect(status.deadline).toBeNull();
    await journal.timer.execute(principal,action('resume_focus'),mcp);
    status=await journal.timer.status(principal,epoch,mcp);expect(status.deadline).toBe(3_100_000);expect(status.elapsedSeconds).toBe(300);
    await expect(journal.timer.execute(principal,action('end_focus'),mcp)).rejects.toMatchObject({code:'protected_record'});
    await journal.timer.execute(principal,action('dismiss_capture'),mcp);
    status=await journal.timer.status(principal,epoch,mcp);const before=status.timer.version;
    clock(3_200_000);status=await journal.timer.status(principal,epoch,mcp);expect(status.session).toBeNull();expect(status.timer.version).not.toBe(before);
    const finished=(await journal.get(principal,{epoch,kind:'focusSession',id:sessionID},mcp)).record!;
    expect(parsePayload({...finished,kind:'focusSession'})).toMatchObject({stateRaw:'finished',endReasonRaw:'completed',bankedSeconds:1500,endedAt:date(3_100_000),computerActiveSeconds:0});
    const completed=(await journal.get(principal,{epoch,kind:'planBlock',id},mcp)).record!;
    expect(parsePayload({...completed,kind:'planBlock'})).toMatchObject({stateRaw:'completed',sessionID,actualEndedAt:date(3_100_000)});
    expect(await journal.timer.execute(principal,start,mcp)).toEqual(started);
  });
  it('enforces a single active owner timer, preserves open-ended elapsed, rejects stale commands',async()=>{
    const {journal,principal,epoch,clock}=await qualify();const status=await journal.timer.status(principal,epoch,mcp);
    const start=()=>({epoch,requestId:requestId(),sessionID:crypto.randomUUID(),expectedTimerVersion:status.timer.version,confirm:true,action:'start_focus',intent:'Synthetic',minutes:0});
    const a=start(),b=start();const results=await Promise.allSettled([journal.timer.execute(principal,a,mcp),journal.timer.execute(principal,b,mcp)]);
    expect(results.filter(result=>result.status==='fulfilled')).toHaveLength(1);
    clock(999_000);let active=await journal.timer.status(principal,epoch,mcp);expect(active.elapsedSeconds).toBe(0);expect(active.deadline).toBeNull();
    clock(1_060_000);active=await journal.timer.status(principal,epoch,mcp);expect(active.elapsedSeconds).toBe(60);
    const end={epoch,requestId:requestId(),sessionID:active.session!.id,expectedTimerVersion:active.timer.version,expectedSessionVersion:active.session!.version,confirm:true,action:'end_focus'};
    await expect(journal.timer.execute(principal,{...end,action:'extend_focus',minutes:5},mcp)).rejects.toMatchObject({code:'conflict'});
    const applied=await journal.timer.execute(principal,end,mcp);expect(parsePayload({...applied.records[0]!,kind:'focusSession'})).toMatchObject({endReasonRaw:'endedEarly',bankedSeconds:60});
    expect(await journal.timer.execute(principal,end,mcp)).toEqual(applied);
  });
  it('records structured distraction capture with exact timer receipt and atomically surrenders without uploading private text',async()=>{
    const {journal,principal,epoch,clock}=await qualify(),sessionID=requestId(),blockID=requestId();
    const block=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_plan_block',id:blockID,expectedVersion:null,...plan},mcp);
    const before=await journal.timer.status(principal,epoch,mcp);
    await journal.timer.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'start_focus',sessionID,intent:plan.title,minutes:25,
      expectedTimerVersion:before.timer.version,planBlockID:blockID,expectedPlanVersion:block.records[0]!.version},mcp);
    clock(1_100_000);
    const running=await journal.timer.status(principal,epoch,mcp);
    const park={epoch,requestId:requestId(),confirm:true,action:'record_distraction',sessionID,expectedTimerVersion:running.timer.version,
      expectedSessionVersion:running.session!.version,distractionID:requestId(),kind:'message',didReturnToFocus:true};
    await expect(journal.timer.execute(principal,{...park,note:'Private note must remain native'},mcp)).rejects.toMatchObject({code:'invalid_input'});
    const parked=await journal.timer.execute(principal,park,mcp);
    expect(await journal.timer.execute(principal,park,mcp)).toEqual(parked);
    expect(parsePayload({...parked.records[0]!,kind:'distraction'})).toMatchObject({sessionID,kindRaw:'message',kindIsUserSet:true,offsetSeconds:100,didReturnToFocus:true});
    await expect(journal.timer.execute(principal,{...park,requestId:requestId(),distractionID:requestId()},mcp)).rejects.toMatchObject({code:'conflict'});
    clock(1_160_000);
    const stillRunning=await journal.timer.status(principal,epoch,mcp);
    const abandoned=await journal.timer.execute(principal,{...park,requestId:requestId(),distractionID:requestId(),kind:'otherWork',didReturnToFocus:false,
      expectedTimerVersion:stillRunning.timer.version,expectedSessionVersion:stillRunning.session!.version},mcp);
    expect(abandoned.records.map(row=>row.kind)).toEqual(['distraction','focusSession','timerState','planBlock']);
    expect(parsePayload({...abandoned.records[0]!,kind:'distraction'})).toMatchObject({offsetSeconds:160,didReturnToFocus:false});
    expect(parsePayload({...abandoned.records[1]!,kind:'focusSession'})).toMatchObject({stateRaw:'finished',endReasonRaw:'abandoned',bankedSeconds:160});
    expect((await journal.timer.status(principal,epoch,mcp)).session).toBeNull();
  });
});

describe('Anchor device-independent analytics and settings',()=>{
  it('reproduces all ten native aggregate shapes from safe records, including DST repeated-hour and dense days',async()=>{
    const session1=requestId(),session2=requestId(),project=requestId(),goal=requestId(),tag=requestId();
    const first={startedAt:'2026-11-01T04:30:00Z',endedAt:'2026-11-01T05:15:00Z',plannedSeconds:2700,bankedSeconds:2700,
      runningSince:null,stateRaw:'finished',endReasonRaw:'completed',pausedAt:null,intent:'First fixture',computerActiveSeconds:0,computerAwaySeconds:0,
      projectID:project,goalID:goal,tagIDStrings:[tag,tag]};
    const second={...first,startedAt:'2026-11-02T12:00:00Z',endedAt:'2026-11-02T12:20:00Z',plannedSeconds:1500,bankedSeconds:1200,endReasonRaw:'endedEarly',projectID:null,tagIDStrings:[]};
    const interruption={capturedAt:'2026-11-01T04:40:00Z',kindRaw:'message',kindConfidence:1,kindIsUserSet:true,offsetSeconds:600,didReturnToFocus:true,handledAt:null,sessionID:session1,tagIDStrings:[]};
    const {journal,principal,epoch,clock}=await qualify([
      fixtureRecord('project',project,{name:'Synthetic project',createdAt:sourceDate,archivedAt:null,tintIndex:0,symbolName:'star'}),
      fixtureRecord('goal',goal,{title:'Synthetic goal',createdAt:sourceDate,archivedAt:null,tintIndex:0,symbolName:'star',themeRaw:'learning'}),
      fixtureRecord('savedTag',tag,{name:'Synthetic tag',createdAt:sourceDate,archivedAt:null,tintIndex:0}),
      fixtureRecord('focusSession',session1,first),fixtureRecord('focusSession',session2,second),
      fixtureRecord('distraction',requestId(),interruption),fixtureRecord('distraction',requestId(),{...interruption,capturedAt:'2026-11-01T05:00:00Z',kindRaw:null,kindConfidence:0,kindIsUserSet:false,offsetSeconds:1800,didReturnToFocus:false}),
      fixtureRecord('machineActivityDay',requestId(),{day:'2026-11-01T04:00:00Z',activeSeconds:400,trackedSeconds:600,createdAt:sourceDate}),
      fixtureRecord('machineActivityDay',requestId(),{day:'2026-11-02T05:00:00Z',activeSeconds:600,trackedSeconds:100,createdAt:sourceDate}),
    ]);
    clock(Date.parse('2026-11-02T18:00:00Z'));
    const query={epoch,from:'2026-11-01T00:00:00Z',to:'2026-11-03T00:00:00Z',timeZone:'America/Havana',limit:20};
    const read=(metric:string)=>journal.getAnalytics(principal,{...query,metric},mcp);
    expect((await read('overview')).rows).toEqual([{sessionCount:2,completedCount:1,abandonedCount:0,focusedSeconds:3900,
      distractionCount:2,parkedAndReturnedCount:1,medianSessionSeconds:1950,longestSessionSeconds:2700,uninterruptedSessionCount:1,deepSessionCount:1,
      currentStreakDays:2,bestStreakDays:2,completionRate:0.5,recoveryRate:0.5,interruptionsPerHour:2/(3900/3600),uninterruptedRate:0.5}]);
    expect((await read('project')).rows).toEqual([{label:'Synthetic project',sessionCount:1,focusedSeconds:2700,completedCount:1,distractionCount:2},
      {label:'No project',sessionCount:1,focusedSeconds:1200,completedCount:0,distractionCount:0}]);
    expect((await read('tag')).rows).toEqual([{label:'Synthetic tag',sessionCount:1,focusedSeconds:2700,completedCount:1,distractionCount:2}]);
    expect((await read('goal')).rows).toEqual([{title:'Synthetic goal',theme:'learning',sessionCount:2,focusedSeconds:3900,completedCount:1,distractionCount:2}]);
    expect((await read('machinePresence')).rows).toEqual([{activeSeconds:1000,trackedSeconds:700,untrackedSeconds:300,trackedRate:0.7}]);
    expect((await read('distraction')).rows).toEqual([{kind:'other',count:1,brokeSessionCount:1,medianOffsetSeconds:1800},
      {kind:'message',count:1,brokeSessionCount:0,medianOffsetSeconds:600}]);
    expect((await read('distractionTiming')).rows).toEqual([{phase:'early',count:1,brokeSessionCount:0},{phase:'middle',count:0,brokeSessionCount:0},{phase:'late',count:1,brokeSessionCount:1}]);
    expect((await read('hour')).rows[0]).toEqual({hour:0,focusedSeconds:2700,distractionCount:2});
    expect((await read('weekday')).rows.slice(0,2)).toEqual([{weekday:1,focusedSeconds:2700,sessionCount:1,distractionCount:2},{weekday:2,focusedSeconds:1200,sessionCount:1,distractionCount:0}]);
    expect((await read('day')).rows).toEqual([{day:'2026-10-31T04:00:00.000Z',focusedSeconds:0,sessionCount:0,distractionCount:0},
      {day:'2026-11-01T04:00:00.000Z',focusedSeconds:2700,sessionCount:1,distractionCount:2},{day:'2026-11-02T05:00:00.000Z',focusedSeconds:1200,sessionCount:1,distractionCount:0}]);
    expect(await journal.getAnalytics(principal,{...query,metric:'hour',offset:20,limit:3},mcp)).toMatchObject({rows:[{hour:20},{hour:21},{hour:22}],nextOffset:23});
    await expect(journal.getAnalytics(owner(),{...query,metric:'overview'},mcp)).rejects.toMatchObject({code:'not_found'});
  });
  it('updates only the latest synced preferences and validates independent planner controls',async()=>{
    const {journal,principal,epoch}=await qualify();
    const id=requestId(),input={epoch,requestId:requestId(),confirm:true,action:'save_preferences',id,expectedVersion:null,appearanceRaw:'dark',
      timetableStartHour:7,timetableEndHour:22,timetableShowsLivedTrace:true,timetableDimsFinished:true};
    const created=await journal.execute(principal,input,mcp);
    await expect(journal.execute(principal,{...input,requestId:requestId(),id:requestId()},mcp)).rejects.toMatchObject({code:'conflict'});
    const updated=await journal.execute(principal,{...input,requestId:requestId(),expectedVersion:created.records[0]!.version,appearanceRaw:'system'},mcp);
    expect(parsePayload({...updated.records[0]!,kind:'preferences'})?.appearanceRaw).toBe('system');
    const grid={epoch,requestId:requestId(),confirm:true,action:'set_planner_preference',id:'timetableGridMinutes',expectedVersion:null,value:15};
    const result=await journal.execute(principal,grid,mcp);expect(parsePayload({...result.records[0]!,kind:'plannerPreference'})).toEqual({value:15});
    await expect(journal.execute(principal,{...grid,requestId:requestId(),expectedVersion:result.records[0]!.version,value:7},mcp)).rejects.toMatchObject({code:'invalid_input'});
  });
});

describe('Anchor planner day and manual time parity',()=>{
  const day='2026-11-01',timeZone='America/New_York';
  const dayStart='2026-11-01T04:00:00.000Z';
  const now=Date.parse('2026-11-01T19:00:00Z');
  it('recognizes both copies of a repeated midnight and rejects a skipped calendar date',()=>{
    const repeated=new PlannerDay('2026-11-01','America/Havana');
    expect(repeated.isoStart).toBe('2026-11-01T04:00:00.000Z');
    expect(repeated.contains('2026-11-01T04:30:00Z')).toBe(true);
    expect(repeated.contains('2026-11-01T05:30:00Z')).toBe(true);
    expect(repeated.atClock(1800)).toBe('2026-11-01T04:30:00.000Z');
    expect(()=>new PlannerDay('2011-12-30','Pacific/Apia')).toThrow();
  });
  it('materializes ordinary recurrence exactly once across concurrent native requests and the DST transition',async()=>{
    const scheduleID=crypto.randomUUID(),habitID=crypto.randomUUID();
    const {journal,principal,epoch,clock}=await qualify([fixtureRecord('scheduleTemplate',scheduleID,templateFixture),
      fixtureRecord('scheduleTemplate',habitID,{...templateFixture,isBehaviorHabit:true})]);
    clock(now);
    const materialize={epoch,requestId:requestId(),confirm:true,action:'materialize_day',day,timeZone};
    const [first,second]=await Promise.all([journal.execute(principal,materialize,mcp),journal.execute(principal,{...materialize,requestId:requestId()},authorized)]);
    expect(first.records.length+second.records.length).toBe(1);
    expect(first.hasMore).toBe(false);expect(second.hasMore).toBe(false);
    const created=(first.records[0]??second.records[0])!;
    expect(parsePayload({...created,kind:'planBlock'})).toMatchObject({templateID:scheduleID,templateOccurrenceDay:dayStart,
      plannedStart:'2026-11-01T07:00:00.000Z',plannedSeconds:900,isTemplateOverride:false});
    expect(await journal.execute(principal,materialize,mcp)).toEqual(first);
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'planBlock',id:created.id,expectedVersion:created.version,payload:null}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    const toggled={...parsePayload({...created,kind:'planBlock'})!,isUnplannedTimeLog:true};
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'planBlock',id:created.id,expectedVersion:created.version,payload:JSON.stringify(toggled)}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'delete_schedule_occurrence',id:created.id,
      day,timeZone,expectedVersion:created.version,expectedExclusionVersion:null},mcp);
    expect((await journal.execute(principal,{...materialize,requestId:requestId()},mcp)).records).toEqual([]);
    await expect(journal.execute(principal,{...materialize,requestId:requestId(),timeZone:'Invalid/Zone'},mcp)).rejects.toMatchObject({code:'invalid_input'});
  });
  it('reports exactly when there is another recurrence batch, with stable replay',async()=>{
    const {journal,principal,epoch,clock}=await qualify(Array.from({length:21},(_,index)=>fixtureRecord('scheduleTemplate',requestId(),{...templateFixture,title:`Synthetic ${index}`})));
    clock(now);
    const command={epoch,requestId:requestId(),confirm:true,action:'materialize_day',day,timeZone};
    const first=await journal.execute(principal,command,mcp);
    expect(first.records).toHaveLength(20);expect(first.hasMore).toBe(true);
    expect(await journal.execute(principal,command,mcp)).toEqual(first);
    const last=await journal.execute(principal,{...command,requestId:requestId()},mcp);
    expect(last.records).toHaveLength(1);expect(last.hasMore).toBe(false);
  });
  it('protects stale day and habit versions; concurrent placements create exactly one occurrence',async()=>{
    const scheduleID=crypto.randomUUID(),habitID=crypto.randomUUID();
    const {journal,principal,epoch,clock,staged}=await qualify([fixtureRecord('scheduleTemplate',scheduleID,templateFixture),
      fixtureRecord('scheduleTemplate',habitID,{...templateFixture,isBehaviorHabit:true})]);
    clock(now);
    const query={epoch,day,timeZone,habitID};
    const snapshot=await journal.getPlannerDay(principal,query,mcp);
    expect(snapshot).toMatchObject({kind:'habit',completion:null,placedBlock:null,version:expect.stringMatching(/^[a-f0-9]{64}$/)});
    const place={...query,requestId:requestId(),confirm:true,action:'place_habit',id:crypto.randomUUID(),expectedVersion:snapshot.version,
      plannedStart:'2026-11-01T12:00:00Z',plannedSeconds:600};
    const placed=await Promise.allSettled([journal.execute(principal,place,mcp),journal.execute(principal,{...place,requestId:requestId(),id:crypto.randomUUID()},authorized)]);
    expect(placed.filter(value=>value.status==='fulfilled')).toHaveLength(1);
    const selected=await journal.getPlannerDay(principal,query,mcp);
    expect(selected.kind).toBe('habit');
    if(selected.kind!=='habit') throw new Error('Expected habit result');
    expect(parsePayload({...selected.placedBlock!,kind:'planBlock'})).toMatchObject({templateID:habitID,templateOccurrenceDay:dayStart,isTemplateOverride:true});
    const complete={...query,requestId:requestId(),confirm:true,action:'set_habit_completed',checked:true,expectedVersion:selected.version};
    const updated=await journal.execute(principal,complete,mcp);
    expect(parsePayload({...updated.records[0]!,kind:'habitCompletion'})).toMatchObject({habitID,day:dayStart,isCompleted:true,completedAt:date(now)});
    await expect(journal.execute(principal,{...complete,requestId:requestId(),checked:false},mcp)).rejects.toMatchObject({code:'conflict'});
    const current=await journal.getPlannerDay(principal,query,mcp);
    const undone=await journal.execute(principal,{...complete,requestId:requestId(),expectedVersion:current.version,checked:false},mcp);
    expect(undone.records[0]!.id).toBe(updated.records[0]!.id);
    expect(parsePayload({...undone.records[0]!,kind:'habitCompletion'})).toMatchObject({isCompleted:false,completedAt:null});

    const decisionQuery={epoch,day,timeZone};
    const before=await journal.getPlannerDay(principal,decisionQuery,mcp);
    const baseline=staged.records.find(row=>row.id===scheduleID)!;
    await journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'scheduleTemplate',id:scheduleID,expectedVersion:baseline.version,
      payload:JSON.stringify({...templateFixture,plannedSeconds:1800})}]},authorized);
    const decision={...decisionQuery,requestId:requestId(),confirm:true,action:'record_day_confirmation',decision:'adjusted',expectedVersion:before.version};
    await expect(journal.execute(principal,decision,mcp)).rejects.toMatchObject({code:'conflict'});
    const refreshed=await journal.getPlannerDay(principal,decisionQuery,mcp);
    const recorded=await journal.execute(principal,{...decision,requestId:requestId(),expectedVersion:refreshed.version},mcp);
    expect(parsePayload({...recorded.records[0]!,kind:'dayPlanConfirmation'})).toMatchObject({decisionRaw:'adjusted',day:dayStart,confirmedAt:date(now),deferredAt:null});
    await expect(journal.getPlannerDay(owner(),decisionQuery,mcp)).rejects.toMatchObject({code:'not_found'});
  });
  it('requires signed semantics for new or moved logical day records even across different timezone instants',async()=>{
    const habitID=crypto.randomUUID(),{journal,principal,epoch}=await qualify([fixtureRecord('scheduleTemplate',habitID,{...templateFixture,isBehaviorHabit:true})]);
    const row=(at=dayStart)=>({kind:'habitCompletion' as const,id:crypto.randomUUID(),expectedVersion:null,payload:JSON.stringify({
      habitID,day:at,isCompleted:true,completedAt:date(now),createdAt:date(now),updatedAt:date(now)})});
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[row(),row()]},authorized)).rejects.toMatchObject({code:'conflict'});
    for(const candidate of [row(),row('2026-11-01T05:00:00Z')])
      await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[candidate]},authorized)).rejects.toMatchObject({code:'protected_record'});
    expect((await journal.list(principal,{epoch,kind:'habitCompletion'},mcp)).records).toHaveLength(0);
  });
  it('keeps the original day instant when the same record is edited from a different timezone',async()=>{
    const habitID=requestId(),{journal,principal,epoch,clock}=await qualify([fixtureRecord('scheduleTemplate',habitID,{...templateFixture,isBehaviorHabit:true})]);
    clock(Date.parse('2026-12-22T20:00:00Z'));
    for(const action of ['set_habit_completed','record_day_confirmation']) {
      const habit=action==='set_habit_completed'?{habitID}:{};
      const utc={epoch,day:'2026-12-22',timeZone:'UTC',...habit};
      const initial=await journal.getPlannerDay(principal,utc,mcp);
      const values=action==='set_habit_completed'?{checked:true}:{decision:'adjusted'};
      const saved=await journal.execute(principal,{...utc,...values,requestId:requestId(),confirm:true,action,expectedVersion:initial.version},mcp);
      const local={epoch,day:'2026-12-21',timeZone:'America/New_York',...habit};
      const snapshot=await journal.getPlannerDay(principal,local,mcp);
      const changed=await journal.execute(principal,{...local,...(action==='set_habit_completed'?{checked:false}:{decision:'later'}),requestId:requestId(),confirm:true,action,expectedVersion:snapshot.version},mcp);
      expect(changed.records[0]!.id).toBe(saved.records[0]!.id);
      expect(JSON.parse(changed.records[0]!.payload!).day).toBe('2026-12-22T00:00:00.000Z');
      const back=await journal.getPlannerDay(principal,utc,mcp);
      expect(back.kind==='habit'?back.completion:back.confirmation).toEqual(changed.records[0]);
    }
  });
  it('fails closed if a historical deterministic ID belongs to a different logical day',async()=>{
    const timestamp='2026-12-22T00:00:00.000Z';
    const hash=await sha256(canonicalJson(['day-confirmation',timestamp]));
    const collision=`${hash.slice(0,8)}-${hash.slice(8,12)}-5${hash.slice(13,16)}-a${hash.slice(17,20)}-${hash.slice(20,32)}`;
    const {journal,principal,epoch}=await qualify([fixtureRecord('dayPlanConfirmation',collision,{day:'2026-12-21T05:00:00.000Z',
      decisionRaw:'usual',baselineHash:'a'.repeat(64),confirmedAt:timestamp,deferredAt:null,updatedAt:timestamp})]);
    await expect(journal.getPlannerDay(principal,{epoch,day:'2026-12-22',timeZone:'UTC'},mcp)).rejects.toMatchObject({code:'conflict'});
  });
  it('updates a time log and its existing Review copy atomically, then deletes the safe records independently',async()=>{
    const {journal,principal,epoch,clock}=await qualify();clock(now);
    const id=crypto.randomUUID(),start='2026-11-01T17:00:00Z',end='2026-11-01T18:00:00Z';
    const command={epoch,requestId:requestId(),confirm:true,action:'save_time_log',id,expectedVersion:null,expectedReviewVersion:null,title:'Manual log',start,end:null,kindRaw:'focus',projectID:null};
    const open=await journal.execute(principal,command,mcp);
    expect(parsePayload({...open.records[0]!,kind:'planBlock'})).toMatchObject({isUnplannedTimeLog:true,stateRaw:'inProgress',actualStartedAt:start,actualEndedAt:null});
    const review=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_actual_entry',id,expectedVersion:null,title:'Review reflection',start,end},mcp);
    await expect(journal.execute(principal,{...command,requestId:requestId(),expectedVersion:open.records[0]!.version,end},mcp)).rejects.toMatchObject({code:'conflict'});
    const corrected=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_actual_entry',id,expectedVersion:review.records[0]!.version,
      title:'Corrected independent reflection',start,end},mcp);
    await expect(journal.execute(principal,{...command,requestId:requestId(),expectedVersion:open.records[0]!.version,expectedReviewVersion:review.records[0]!.version,end},mcp)).rejects.toMatchObject({code:'conflict'});
    const closed=await journal.execute(principal,{...command,requestId:requestId(),expectedVersion:open.records[0]!.version,expectedReviewVersion:corrected.records[0]!.version,end},mcp);
    expect(closed.records.map(row=>row.kind)).toEqual(['planBlock','actualEntry']);
    expect(parsePayload({...closed.records[1]!,kind:'actualEntry'})).toMatchObject({title:'Corrected independent reflection',start,end});
    await expect(journal.execute(principal,{...command,requestId:requestId(),expectedVersion:open.records[0]!.version,end},mcp)).rejects.toMatchObject({code:'conflict'});
    const deletion={epoch,requestId:requestId(),confirm:true,action:'delete_time_log',id,expectedVersion:closed.records[0]!.version};
    expect((await journal.execute(principal,deletion,mcp)).records[0]?.payload).toBeNull();
    expect((await journal.get(principal,{epoch,kind:'actualEntry',id},mcp)).record).toEqual(closed.records[1]);
    await expect(journal.execute(principal,{...deletion,requestId:requestId(),action:'delete_actual_entry',expectedVersion:review.records[0]!.version},mcp)).rejects.toMatchObject({code:'conflict'});
    const deleted=await journal.execute(principal,{...deletion,requestId:requestId(),action:'delete_actual_entry',expectedVersion:closed.records[1]!.version},mcp);
    expect(deleted.records[0]?.payload).toBeNull();
    const privateLogID=requestId();
    const privateLog=await journal.execute(principal,{...command,id:privateLogID,requestId:requestId()},mcp);
    const privateReview=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_actual_entry',id:privateLogID,expectedVersion:null,title:'Synthetic review',start,end},mcp);
    const bothProtected=await journal.execute(principal,{...command,id:privateLogID,requestId:requestId(),expectedVersion:privateLog.records[0]!.version,
      expectedReviewVersion:privateReview.records[0]!.version,end,privateDeletionProtected:true},authorized,true);
    expect(bothProtected.records.map(row=>JSON.parse(row.payload!).privateDeletionProtected)).toEqual([true,true]);
    for(const row of bothProtected.records) await expect(journal.execute(principal,{...deletion,id:row.id,requestId:requestId(),
      action:row.kind==='planBlock'?'delete_time_log':'delete_actual_entry',expectedVersion:row.version},mcp)).rejects.toMatchObject({code:'protected_record'});
  });
  it('protects private-bearing or legacy unknown deletions from MCP and denies forged native consent',async()=>{
    const id=requestId(),legacyBlockID=requestId(),{journal,principal,epoch,clock,staged}=await qualify([
      fixtureRecord('actualEntry',id,{title:'Existing synthetic history',start:'2026-11-01T17:00:00Z',end:'2026-11-01T18:00:00Z',sourcePlanID:null}),
      fixtureRecord('planBlock',legacyBlockID,{...plan,createdAt:sourceDate,updatedAt:sourceDate,stateRaw:'planned',templateID:null,
        templateOccurrenceDay:null,isTemplateOverride:false,sessionID:null,actualStartedAt:null,actualEndedAt:null,isUnplannedTimeLog:false,integrationProtection:'none'})]);
    clock(now);
    const current=staged.records.find(record=>record.id===id)!;
    const legacyBlock=staged.records.find(record=>record.id===legacyBlockID)!;
    for(const record of [current,legacyBlock]) {
      await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:record.kind,id:record.id,expectedVersion:record.version,
        payload:JSON.stringify({...JSON.parse(record.payload!),privateDeletionProtected:false})}]},authorized)).rejects.toMatchObject({code:'protected_record'});
      await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:record.kind,id:record.id,expectedVersion:record.version,payload:null}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    }
    const deletion={epoch,requestId:requestId(),confirm:true,action:'delete_actual_entry',id,expectedVersion:current.version};
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'actualEntry',id,expectedVersion:current.version,payload:null}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.execute(principal,deletion,mcp)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.execute(principal,{...deletion,preservePrivate:true},mcp)).rejects.toMatchObject({code:'protected_record'});
    const removed=await journal.execute(principal,{...deletion,preservePrivate:true},authorized,true);
    expect(removed.records[0]!.payload).toBeNull();
    const created=await journal.execute(principal,{...deletion,action:'save_actual_entry',requestId:requestId(),id:requestId(),expectedVersion:null,title:'Protected fixture',start:'2026-11-01T17:00:00Z',end:'2026-11-01T18:00:00Z',privateDeletionProtected:true},mcp);
    const row=created.records[0]!;
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'actualEntry',id:row.id,expectedVersion:row.version,
      payload:JSON.stringify({...JSON.parse(row.payload!),privateDeletionProtected:false})}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    const {privateDeletionProtected:_protected,...omitted}=JSON.parse(row.payload!);
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'actualEntry',id:row.id,expectedVersion:row.version,
      payload:JSON.stringify(omitted)}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    const clear=await journal.execute(principal,{...deletion,action:'save_actual_entry',requestId:requestId(),id:requestId(),expectedVersion:null,title:'Unprotected fixture',start:'2026-11-01T17:00:00Z',end:'2026-11-01T18:00:00Z'},mcp);
    const clearRow=clear.records[0]!;
    const rawDelete=await journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'actualEntry',id:clearRow.id,expectedVersion:clearRow.version,payload:null}]},authorized);
    expect(rawDelete.records[0]?.payload).toBeNull();
    const block=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_plan_block',id:requestId(),expectedVersion:null,
      ...plan,privateDeletionProtected:true},mcp);
    const protectedBlock=block.records[0]!;
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'planBlock',id:protectedBlock.id,expectedVersion:protectedBlock.version,payload:null}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'delete_plan_block',id:protectedBlock.id,expectedVersion:protectedBlock.version},mcp)).rejects.toMatchObject({code:'protected_record'});
    expect((await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'delete_plan_block',id:protectedBlock.id,expectedVersion:protectedBlock.version,preservePrivate:true},authorized,true)).records[0]?.payload).toBeNull();
  });
  it('creates and reconciles recurring schedule templates, copies authored clock time across DST and archives derivatives only',async()=>{
    const {journal,principal,epoch,clock}=await qualify();clock(now);
    const id=crypto.randomUUID(),save={epoch,requestId:requestId(),confirm:true,action:'save_schedule_template',day,timeZone,id,
      expectedVersion:null,title:'Synthetic recurring planner',projectID:null,kindRaw:'routine',flexibilityRaw:'fixed',
      startMinutesFromMidnight:210,plannedSeconds:900,weekdayMask:0,isBehaviorHabit:false,habitUsesSuggestedTime:false};
    const created=await journal.execute(principal,save,mcp);
    expect(created.records.map(row=>row.kind)).toEqual(['scheduleTemplate','planBlock']);
    expect(parsePayload({...created.records[1]!,kind:'planBlock'})).toMatchObject({templateID:id,plannedStart:'2026-11-01T07:30:00.000Z'});
    expect((await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'materialize_day',day,timeZone},mcp)).records).toEqual([]);
    const changed=await journal.execute(principal,{...save,requestId:requestId(),expectedVersion:created.records[0]!.version,plannedSeconds:1800},mcp);
    expect(changed.records.map(row=>row.id)).toEqual(created.records.map(row=>row.id));
    const copy={epoch,requestId:requestId(),confirm:true,action:'copy_day',day,timeZone,targetDay:'2027-03-14',ids:[created.records[1]!.id]};
    const copied=await journal.execute(principal,copy,mcp);
    expect(parsePayload({...copied.records[0]!,kind:'planBlock'})).toMatchObject({templateID:null,plannedStart:'2027-03-14T07:00:00.000Z',plannedSeconds:1800,stateRaw:'planned'});
    expect(await journal.execute(principal,copy,mcp)).toEqual(copied);
    const derivative=changed.records[1]!;
    await journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'planBlock',id:derivative.id,expectedVersion:derivative.version,
      payload:JSON.stringify({...JSON.parse(derivative.payload!),privateDeletionProtected:true})}]},authorized);
    const archive={epoch,requestId:requestId(),confirm:true,action:'archive_schedule_template',day,timeZone,id,expectedVersion:changed.records[0]!.version};
    await expect(journal.execute(principal,archive,mcp)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.execute(principal,{...archive,preservePrivate:true},mcp)).rejects.toMatchObject({code:'protected_record'});
    const archived=await journal.execute(principal,{...archive,preservePrivate:true},authorized,true);
    expect(archived.records.map(row=>row.kind)).toEqual(['scheduleTemplate','planBlock']);
    expect(archived.records[1]!.payload).toBeNull();
    expect((await journal.get(principal,{epoch,kind:'planBlock',id:copied.records[0]!.id},mcp)).record).toEqual(copied.records[0]);
    const habit=await journal.execute(principal,{...save,requestId:requestId(),id:crypto.randomUUID(),isBehaviorHabit:true},mcp);
    expect(habit.records.map(row=>row.kind)).toEqual(['scheduleTemplate']);
  });
  it('restores the exact archived metadata record without replacing its identity',async()=>{
    const {journal,principal,epoch}=await qualify(),id=crypto.randomUUID();
    const saved=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_tag',id,expectedVersion:null,name:'Synthetic tag',tintIndex:0},mcp);
    const archived=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'archive_metadata',kind:'savedTag',id,expectedVersion:saved.records[0]!.version},mcp);
    const restored=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'restore_metadata',kind:'savedTag',id,expectedVersion:archived.records[0]!.version},mcp);
    expect(restored.records[0]?.id).toBe(id);
    expect(parsePayload({...restored.records[0]!,kind:'savedTag'})).toMatchObject({archivedAt:null,name:'Synthetic tag'});
  });
});


describe('Anchor distinct native replica grants',()=>{
  const device=()=>crypto.randomUUID().replaceAll('-','').repeat(2);
  const proof=()=>{};
  it('recovers first enrollment exactly and adds a second device without replacing the first; revoked signer fails',async()=>{
    const principal=owner(),journal=new AnchorHostedJournal(db,cipher),first=device(),second=device(),migrationId=device();
    const prepared=await journal.grants.prepare(principal,{migrationId,deviceId:first},proof);
    expect(prepared.nativeAllowed).toBe(true);
    expect(await journal.grants.prepare(principal,{migrationId,deviceId:first},proof)).toEqual(prepared);
    await expect(journal.grants.prepare(principal,{migrationId,deviceId:second},proof)).rejects.toMatchObject({code:'conflict'});
    const {epoch}=prepared;
    const add={operation:'add',epoch,requestId:device(),deviceId:second,expectedNativeRevision:prepared.nativeRevision};
    const added=await journal.grants.change(principal,add,proof);
    expect(await journal.grants.change(principal,add,proof)).toEqual(added);
    expect((await journal.grants.status(principal,first,proof)).nativeAllowed).toBe(true);
    expect((await journal.grants.status(principal,second,proof)).nativeAllowed).toBe(true);
    const firstAuth=journal.grants.authorize(first,epoch,added.nativeRevision);
    const staged=await journal.replica.stage(principal,{epoch,requestId:requestId(),records:[fixtureRecord('timerState','active',idle)]},firstAuth);
    await journal.replica.activate(principal,{epoch,count:1,digest:await snapshotDigest(staged.records)},firstAuth);
    await journal.grants.change(principal,{operation:'revoke',epoch,requestId:device(),deviceId:first,expectedNativeRevision:added.nativeRevision},proof);
    const current=await journal.grants.status(principal,second,proof);
    expect((await journal.grants.status(principal,first,proof)).nativeAllowed).toBe(false);
    expect(current.nativeAllowed).toBe(true);
    await expect(journal.replica.changes(principal,{epoch,cursor:0,limit:20},firstAuth)).rejects.toMatchObject({code:'consent_changed'});
    const feed=await journal.replica.changes(principal,{epoch,cursor:0,limit:20},journal.grants.authorize(second,epoch,current.nativeRevision));
    expect(feed.changes.map(c=>c.record)).toEqual(staged.records);
  });
  it('fences an in-flight mutation when the particular replica is revoked or replaced and rejects replayed revoked identities',async()=>{
    const principal=owner(),journal=new AnchorHostedJournal(db,cipher),first=device(),second=device();
    const prepared=await journal.grants.prepare(principal,{migrationId:device(),deviceId:first},proof);
    const {epoch}=prepared;const firstAuth=journal.grants.authorize(first,epoch,prepared.nativeRevision);
    const staged=await journal.replica.stage(principal,{epoch,requestId:requestId(),records:[fixtureRecord('timerState','active',idle)]},firstAuth);
    await journal.replica.activate(principal,{epoch,count:1,digest:await snapshotDigest(staged.records)},firstAuth);
    const deferred=()=>{let resolve!:()=>void;const promise=new Promise<void>(accept=>{resolve=accept;});return {promise,resolve};};
    const started=deferred(), resume=deferred();
    const pendingID=requestId();
    const pending=journal.store.mutate(principal,firstAuth,'synthetic-inflight',{epoch,pendingID},async current=>{
      started.resolve(); await resume.promise;
      const write=newRecord({kind:'savedTag' as const,id:pendingID,payload:JSON.stringify({name:'Synthetic',createdAt:sourceDate,archivedAt:null,tintIndex:0})},null);
      return {writes:[write],result:{sequence:current.sequence+1}};
    });
    const rejected=expect(pending).rejects.toMatchObject({code:'consent_changed'});
    await started.promise;
    const replace={operation:'replace',epoch,requestId:device(),deviceId:second,replacedDeviceId:first,expectedNativeRevision:prepared.nativeRevision};
    const replaced=await journal.grants.change(principal,replace,proof);
    resume.resolve(); await rejected;
    expect(await journal.store.read(await journal.store.authority(principal),'savedTag',pendingID)).toBeNull();
    expect(await journal.grants.change(principal,replace,proof)).toEqual(replaced);
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'savedTag',id:requestId(),expectedVersion:null,payload:JSON.stringify({name:'Synthetic',createdAt:sourceDate,archivedAt:null,tintIndex:0})}]},firstAuth)).rejects.toMatchObject({code:'consent_changed'});
    await expect(journal.grants.change(principal,{operation:'add',epoch,requestId:device(),deviceId:first,expectedNativeRevision:replaced.nativeRevision},proof)).rejects.toMatchObject({code:'conflict'});
    const current=await journal.grants.status(principal,second,proof);
    expect(current.nativeAllowed).toBe(true);
    await journal.grants.change(principal,{operation:'revoke',epoch,requestId:device(),deviceId:second,expectedNativeRevision:current.nativeRevision},proof);
    expect((await journal.grants.status(principal,second,proof)).nativeAllowed).toBe(false);
    expect((await journal.store.authority(principal)).native_allowed).toBe(0);
  });
});


describe('qualified private Anchor product service',()=>{
  it('pins the owner and grant, validates exact RPC payloads, allows bounded typed writes only',async()=>{
    const principal=owner();
    const keyMaterial=Buffer.alloc(32,7).toString('base64url');
    const audience='https://mcp.significanthobbies.com/anchor/mcp';
    const pair=await crypto.subtle.generateKey({name:'RSASSA-PKCS1-v1_5',modulusLength:2048,publicExponent:new Uint8Array([1,0,1]),hash:'SHA-256'},true,['sign','verify']) as CryptoKeyPair;
    const publicKey=await crypto.subtle.exportKey('jwk',pair.publicKey);
    if(!publicKey.kty)throw new Error('Missing synthetic RSA key type');
    const keys=[{...publicKey,kty:publicKey.kty,alg:'RS256',kid:'synthetic-anchor'}];
    const token=async(scope:string,overrides:Record<string,unknown>={})=>{
      const now=Math.floor(Date.now()/1000);const enc=(v:unknown)=>Buffer.from(JSON.stringify(v)).toString('base64url');
      const input=enc({alg:'RS256',kid:'synthetic-anchor',typ:'JWT'})+'.'+enc({iss:principal.issuer,aud:audience,sub:principal.subject,iat:now,exp:now+300,scope,...overrides});
      const signature=await crypto.subtle.sign('RSASSA-PKCS1-v1_5',pair.privateKey,new TextEncoder().encode(input));
      return 'Bearer '+input+'.'+Buffer.from(signature).toString('base64url');
    };
    const readToken=await token('anchor.read');const writeToken=await token('anchor.read anchor.icloud.write');
    const env={AUTH0_ISSUER:principal.issuer,AUTH0_MCP_AUDIENCE:audience,HOSTED_JOURNAL_QUALIFICATION_SUBJECT:principal.subject,
      HOSTED_JOURNAL_QUALIFICATION_APPLE_PIN:principal.appleOwnerFingerprint,HOSTED_JOURNAL_MODE:'qualification',
      HOSTED_JOURNAL_DB:db,HOSTED_JOURNAL_KEYS:JSON.stringify({current:'synthetic',keys:{synthetic:keyMaterial}})};
    const runtime=new AnchorHostedRuntime(env,keys);
    const deviceId='e'.repeat(64),migrationId='f'.repeat(64);
    expect(await runtime.prepare(owner(),{migrationId,deviceId})).toMatchObject({ok:false,error:{code:'unavailable'}});
    expect(await new AnchorHostedRuntime({...env,HOSTED_JOURNAL_MODE:'off'}).prepare(principal,{migrationId,deviceId})).toMatchObject({ok:false,error:{code:'unavailable'}});
    const prepared=await runtime.prepare(principal,{migrationId,deviceId});
    if(!prepared.ok)throw new Error('Synthetic preparation failed');
    const {epoch,nativeRevision}=prepared.data;const grant={epoch,nativeRevision,deviceId};
    const input={epoch,grant,requestId:requestId(),records:[fixtureRecord('timerState','active',idle)]};
    expect(await runtime.stage(principal,{...input,grant:{...grant,deviceId:'a'.repeat(64)}})).toMatchObject({ok:false,error:{code:'consent_changed'}});
    const staged=await runtime.stage(principal,input);if(!staged.ok)throw new Error('Synthetic staging failed');
    const activated=await runtime.activate(principal,{grant,epoch,count:1,digest:await snapshotDigest(staged.data.records)});
    if(!activated.ok)throw new Error('Synthetic activation failed');
    const nativeTimer={epoch,grant,name:'anchor_hosted_timer_status',arguments:{}};
    expect(await runtime.nativeSemantic(principal,nativeTimer)).toMatchObject({ok:true,data:{
      logicalTimer:true,deviceEffectsConfirmed:false,timer:{kind:'timerState',id:'active'},session:null,elapsedSeconds:0,deadline:null}});
    expect(await runtime.nativeSemantic(principal,{...nativeTimer,arguments:{unused:true}})).toMatchObject({ok:false,error:{code:'invalid_input'}});
    expect(await runtime.nativeSemantic(principal,{...nativeTimer,grant:{...grant,deviceId:'a'.repeat(64)}})).toMatchObject({ok:false,error:{code:'consent_changed'}});
    const focusGoals={epoch,grant,name:'anchor_hosted_list_records',arguments:{kind:'goal',limit:20}};
    expect(await runtime.nativeSemantic(principal,focusGoals)).toMatchObject({ok:true,data:{records:[],nextAfterID:null}});
    expect(await runtime.nativeSemantic(principal,{...focusGoals,arguments:{kind:'focusSession',limit:20}})).toMatchObject({ok:false,error:{code:'invalid_input'}});
    const {consentRevision}=activated.data;
    const command={epoch,consentRevision,name:'anchor_hosted_execute',authorization:readToken,arguments:{requestId:requestId(),id:requestId(),expectedVersion:null,confirm:true,action:'save_plan_block',...plan}};
    expect(await runtime.tool(principal,command)).toMatchObject({ok:false,error:{code:'insufficient_scope'}});
    expect(await runtime.tool(principal,{...command,authorization:await token('anchor.read',{permissions:['anchor.icloud.write']})})).toMatchObject({ok:false,error:{code:'insufficient_scope'}});
    expect(await runtime.tool(principal,{...command,authorization:await token('anchor.read anchor.icloud.write',{aud:'https://mcp.significanthobbies.com/calorie/mcp'})})).toMatchObject({ok:false,error:{code:'insufficient_scope'}});
    expect(await runtime.tool(principal,{...command,authorization:await token('anchor.read anchor.icloud.write',{sub:'google-oauth2|unrelated'})})).toMatchObject({ok:false,error:{code:'insufficient_scope'}});
    const written=await runtime.tool(principal,{...command,authorization:writeToken});expect(written.ok).toBe(true);
    expect(await runtime.tool(principal,{...command,authorization:writeToken,arguments:{...command.arguments,notes:'Forbidden fixture note'}})).toMatchObject({ok:false,error:{code:'invalid_input'}});
    const actualArgs={requestId:requestId(),confirm:true,action:'save_actual_entry',id:requestId(),expectedVersion:null,title:'Synthetic protected actual',
      start:'2026-01-01T01:00:00Z',end:'2026-01-01T02:00:00Z',privateDeletionProtected:true};
    const protectedActual=await runtime.nativeSemantic(principal,{epoch,grant,name:'anchor_hosted_execute',arguments:actualArgs});
    if(!protectedActual.ok||!('records' in protectedActual.data)) throw new Error('Expected synthetic protected actual receipt');
    const record=protectedActual.data.records[0]!;
    const deleteArgs={requestId:requestId(),confirm:true,action:'delete_actual_entry',id:record.id,expectedVersion:record.version,preservePrivate:true};
    expect(await runtime.tool(principal,{...command,authorization:writeToken,arguments:deleteArgs})).toMatchObject({ok:false,error:{code:'protected_record'}});
    expect(await runtime.nativeSemantic(principal,{epoch,grant,name:'anchor_hosted_execute',arguments:deleteArgs})).toMatchObject({ok:true,data:{records:[{payload:null}]}});
    const list={epoch,consentRevision,name:'anchor_hosted_list_records',authorization:readToken,arguments:{kind:'planBlock',limit:20}};
    expect(await runtime.tool(principal,list)).toMatchObject({ok:true,data:{records:[{kind:'planBlock',id:command.arguments.id}]}});
    const dayQuery={epoch,consentRevision,name:'anchor_hosted_get_planner_day',authorization:readToken,arguments:{day:'2026-12-23',timeZone:'UTC'}};
    expect(await runtime.tool(principal,dayQuery)).toMatchObject({ok:true,data:{kind:'confirmation',day:'2026-12-23',confirmation:null}});
    const analytics={epoch,consentRevision,name:'anchor_hosted_get_analytics',authorization:readToken,arguments:{metric:'overview',from:'2026-12-22T00:00:00Z',to:'2026-12-24T00:00:00Z',timeZone:'UTC'}};
    expect(await runtime.tool(principal,analytics)).toMatchObject({ok:true,data:{metric:'overview',rows:[{sessionCount:0,focusedSeconds:0}]}});
    expect(await runtime.revokeMcp(principal,{epoch,expectedConsentRevision:consentRevision,authorization:writeToken})).toMatchObject({ok:true,data:{mcpAllowed:false}});
    expect(await runtime.revokeMcp(principal,{epoch,expectedConsentRevision:consentRevision,authorization:writeToken})).toMatchObject({ok:true,data:{mcpAllowed:false}});
    expect(await runtime.revokeMcp(principal,{epoch,expectedConsentRevision:consentRevision+1,authorization:writeToken})).toMatchObject({ok:false,error:{code:'conflict'}});
    expect(await runtime.tool(principal,list)).toMatchObject({ok:false,error:{code:'consent_changed'}});
    expect(await runtime.tool(principal,dayQuery)).toMatchObject({ok:false,error:{code:'consent_changed'}});
    expect(await runtime.tool(principal,analytics)).toMatchObject({ok:false,error:{code:'consent_changed'}});
    expect(await runtime.authority(principal,{deviceId})).toMatchObject({ok:true,data:{nativeAllowed:true,mcpAllowed:false}});
    const nativeArgs={...command.arguments,id:requestId(),requestId:requestId()};
    const native={epoch,grant,name:'anchor_hosted_execute',arguments:nativeArgs};
    const nativeDay={epoch,grant,name:'anchor_hosted_get_planner_day',arguments:dayQuery.arguments};
    expect(await runtime.nativeSemantic(principal,nativeDay)).toMatchObject({ok:true,data:{kind:'confirmation',day:'2026-12-23',confirmation:null}});
    expect(await runtime.nativeSemantic(principal,{...nativeDay,grant:{...grant,deviceId:'a'.repeat(64)}})).toMatchObject({ok:false,error:{code:'consent_changed'}});
    const nativeApplied=await runtime.nativeSemantic(principal,native);
    expect(nativeApplied).toMatchObject({ok:true,data:{state:'applied',records:[{id:nativeArgs.id}]}});
    expect(await runtime.nativeSemantic(principal,native)).toEqual(nativeApplied);
    expect(await runtime.nativeSemantic(principal,{...native,grant:{...grant,deviceId:'a'.repeat(64)}})).toMatchObject({ok:false,error:{code:'consent_changed'}});
    expect(await runtime.authorizeMcp(principal,{epoch,grant,expectedConsentRevision:consentRevision+1})).toMatchObject({ok:false,error:{code:'invalid_input'}});
    expect(await runtime.authorizeMcp(principal,{epoch,grant,expectedConsentRevision:consentRevision+1,confirm:true})).toMatchObject({ok:true,data:{mcpAllowed:true}});
    const revoke={authorization:writeToken,epoch,requestId:'b'.repeat(64),deviceId,expectedNativeRevision:nativeRevision};
    expect(await runtime.revokeReplicaMcp(principal,{...revoke,authorization:readToken})).toMatchObject({ok:false,error:{code:'insufficient_scope'}});
    const revoked=await runtime.revokeReplicaMcp(principal,revoke);expect(revoked).toMatchObject({ok:true,data:{operation:'revoke'}});
    expect(await runtime.revokeReplicaMcp(principal,revoke)).toEqual(revoked);
    expect(await runtime.authority(principal,{deviceId})).toMatchObject({ok:true,data:{nativeAllowed:false}});
  });
});

describe('Anchor hosted structured planner and history parity',()=>{
  it('edits dated priority slots, clears via tombstone and restores with exact version; stale replacement cannot mark done',async()=>{
    const {journal,principal,epoch,clock}=await qualify();clock(Date.parse('2026-12-23T12:00:00Z'));
    const base={epoch,confirm:true,day:'2026-12-23',timeZone:'UTC',slot:0};
    const title={...base,requestId:requestId(),expectedVersion:null,action:'set_three_thing_title',title:'First fixture'};
    const created=await journal.execute(principal,title,mcp);const first=created.records[0]!;
    expect(parsePayload({...first,kind:'threeThing'})).toMatchObject({thingID:title.requestId,isDone:false});
    const checked=await journal.execute(principal,{...base,requestId:requestId(),expectedVersion:first.version,action:'set_three_thing_done',checked:true},mcp);
    expect(parsePayload({...checked.records[0]!,kind:'threeThing'})!.isDone).toBe(true);
    await expect(journal.execute(principal,{...title,requestId:requestId(),expectedVersion:first.version,title:'Stale'},mcp)).rejects.toMatchObject({code:'conflict'});
    const removed=await journal.execute(principal,{...title,requestId:requestId(),expectedVersion:checked.records[0]!.version,title:''},mcp);
    const read=await journal.get(principal,{epoch,kind:'threeThing',id:'2026-12-23/0'},mcp);expect(read.record).toBeNull();expect(read.tombstoneVersion).toBe(removed.records[0]!.version);
    const restored=await journal.execute(principal,{...title,requestId:requestId(),expectedVersion:read.tombstoneVersion,title:'Replacement fixture'},mcp);
    expect(parsePayload({...restored.records[0]!,kind:'threeThing'})!.isDone).toBe(false);
    await expect(journal.execute(principal,{...base,day:'2026-12-24',requestId:requestId(),expectedVersion:null,action:'set_three_thing_done',checked:true},mcp)).rejects.toMatchObject({code:'protected_record'});
  });
  it('stores numeric zero, clears and restores with current composite versions, archives item without deleting readings',async()=>{
    const {journal,principal,epoch,clock}=await qualify();clock(Date.parse('2026-12-23T12:00:00Z'));
    const id=requestId();const base={epoch,confirm:true};
    const added=await journal.execute(principal,{...base,requestId:requestId(),id,expectedVersion:null,action:'add_checklist_item',kind:'number',title:'Synthetic measure'},mcp);
    const item=added.records[0]!;
    const input={...base,requestId:requestId(),action:'set_checklist_number',itemID:id,expectedItemVersion:item.version,expectedVersion:null,day:'2026-12-22',timeZone:'UTC',value:0};
    const zero=await journal.execute(principal,input,mcp);expect(parsePayload({...zero.records[0]!,kind:'checklistNumber'})!.value).toBe(0);
    await expect(journal.execute(principal,{...input,requestId:requestId(),day:'2026-12-21'},mcp)).rejects.toMatchObject({code:'protected_record'});
    const cleared=await journal.execute(principal,{...input,requestId:requestId(),expectedVersion:zero.records[0]!.version,value:null},mcp);
    const restored=await journal.execute(principal,{...input,requestId:requestId(),expectedVersion:cleared.records[0]!.version,value:4},mcp);
    await journal.execute(principal,{...base,requestId:requestId(),id,expectedVersion:item.version,action:'archive_checklist_item'},mcp);
    await expect(journal.execute(principal,{...input,requestId:requestId(),expectedVersion:restored.records[0]!.version,value:5},mcp)).rejects.toMatchObject({code:'conflict'});
    expect((await journal.get(principal,{epoch,kind:'checklistNumber',id:`${id}/2026-12-22`},mcp)).record).toEqual(restored.records[0]);
  });
  it('preserves immutable timer facts and private blocked check-ins while updating authorized history metadata',async()=>{
    const sessionID=requestId(),blockID=requestId();
    const priorSession={startedAt:sourceDate,endedAt:date(1_060_000),plannedSeconds:60,bankedSeconds:60,runningSince:null,stateRaw:'finished',endReasonRaw:'completed',pausedAt:null,intent:'Before',computerActiveSeconds:10,computerAwaySeconds:5,goalID:null,projectID:null,tagIDStrings:[]};
    const {journal,principal,epoch,staged}=await qualify([fixtureRecord('focusSession',sessionID,priorSession),fixtureRecord('planBlock',blockID,{...plan,createdAt:sourceDate,updatedAt:sourceDate,stateRaw:'planned',templateID:null,templateOccurrenceDay:null,isTemplateOverride:false,sessionID:null,actualStartedAt:null,actualEndedAt:null,isUnplannedTimeLog:false,integrationProtection:'none'}),fixtureRecord('plannerCheckIn',blockID,{title:plan.title,plannedStart:plan.plannedStart,outcome:'Blocked'})]);
    const session=staged.records.find(row=>row.kind==='focusSession')!,block=staged.records.find(row=>row.kind==='planBlock')!,checkIn=staged.records.find(row=>row.kind==='plannerCheckIn')!;
    const updated=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,expectedVersion:session.version,id:sessionID,action:'update_session_metadata',intent:'After',projectID:null,tagIDStrings:[]},mcp);
    expect(parsePayload({...updated.records[0]!,kind:'focusSession'})).toEqual({...priorSession,intent:'After'});
    await expect(journal.execute(principal,{epoch,requestId:requestId(),confirm:true,expectedVersion:checkIn.version,id:blockID,expectedBlockVersion:block.version,action:'save_planner_check_in',outcome:'Successful'},mcp)).rejects.toMatchObject({code:'protected_record'});
  });
});

describe('quarterly goals and occurrence removal coverage',()=>{
  const goal=(pillarID:string,generation:string,name:string|null=null)=>({quarter:'2027Q1',pillarID,name,outcome:'Synthetic outcome',commitment:'Synthetic commitment',generation});
  const quarterArgs=(epoch:string,action:string)=>({epoch,quarter:'2027Q1',requestId:requestId(),confirm:true,action});
  const standalone=(title:string,plannedStart:string,overrides:Record<string,unknown>={})=>({...plan,title,plannedStart,createdAt:sourceDate,updatedAt:sourceDate,
    stateRaw:'planned',templateID:null,templateOccurrenceDay:null,isTemplateOverride:false,sessionID:null,actualStartedAt:null,actualEndedAt:null,
    isUnplannedTimeLog:false,integrationProtection:'none',privateDeletionProtected:false,...overrides});

  it('limits each fixed pillar to three goals across saves, moves and imports',async()=>{
    const {journal,principal,epoch}=await qualify([]);
    const definitions=['Run','Sleep','Swim','Walk'].map(name=>({name,pillarID:requestId(),group:'health',outcome:name,commitment:''}));
    const save=(index:number,group='health')=>({...quarterArgs(epoch,'save_quarter_goal'),...definitions[index]!,group,expectedVersion:null});
    await expect(journal.execute(principal,{...quarterArgs(epoch,'import_quarter_goals'),goals:definitions},mcp)).rejects.toMatchObject({code:'invalid_input'});
    await expect(journal.execute(principal,save(0,'other'),mcp)).rejects.toThrow();
    await expect(journal.execute(principal,{...save(0),outcome:'Run\nSleep'},mcp)).rejects.toThrow();
    for(const i of [0,1,2])await journal.execute(principal,save(i),mcp);
    await expect(journal.execute(principal,save(3),mcp)).rejects.toMatchObject({code:'conflict'});
    const extra=await journal.execute(principal,save(3,'personalFulfillment'),mcp);
    expect(parsePayload({...extra.records[0]!,kind:'quarterGoal'})?.group).toBe('personalFulfillment');
    await expect(journal.execute(principal,{...save(3),expectedVersion:extra.records[0]!.version},mcp)).rejects.toMatchObject({code:'conflict'});
  });

  it('strictly validates new projections, never accepts private rule data or hidden marker identity',async()=>{
    const generation=requestId(),itemID=requestId();
    expect(()=>anchorPolicy.validate(fixtureRecord('quarterGoal','2027Q1/pay',{...goal('pay',generation),privateRule:'sensitive title'}))).toThrow();
    const duplicate=JSON.stringify(goal('pay',generation)).replace('"outcome":','"\\u006futcome":"Hidden first value","outcome":');
    expect(()=>anchorPolicy.validate({kind:'quarterGoal',id:'2027Q1/pay',payload:duplicate})).toThrow();
    expect(()=>anchorPolicy.validate(fixtureRecord('quarterGoal','2027Q1/pay',goal('fitness',generation)))).toThrow();
    expect(()=>anchorPolicy.validate(fixtureRecord('quarterGoal','2027Q1/pay',goal('pay',generation,'No goal')))).toThrow();
    expect(()=>anchorPolicy.validate(fixtureRecord('quarterGoalAssignment',itemID,{itemKind:'checklistItem',itemID,link:'unrelated',pillarID:'pay',goalGeneration:generation}))).toThrow();
    expect(()=>anchorPolicy.validate(fixtureRecord('quarterActivityAttribution',`actualEntry/${itemID}`,{sourceKind:'actualEntry',sourceID:itemID,sourceVersion:null,basisVersion:'1'.repeat(64),link:'review',pillarID:null,goalGeneration:null,derivedAt:sourceDate}))).toThrow();
    expect(()=>anchorPolicy.validate({kind:'routineOccurrenceExclusion',id:'private-calendar-event/2026-12-22',payload:null})).toThrow();
    const principal=owner(),journal=new AnchorHostedJournal(db,cipher),authority=await journal.store.prepare(principal,'a'.repeat(64)),epoch=authority.epoch;
    const bad=await journal.replica.stage(principal,{epoch,requestId:requestId(),records:[fixtureRecord('timerState','active',idle),
      fixtureRecord('quarterGoal','2027Q1/pay',goal('pay',generation)),
      fixtureRecord('quarterGoalAssignment',itemID,{itemKind:'checklistItem',itemID,link:'goal',pillarID:'pay',goalGeneration:generation})]},authorized);
    await expect(journal.replica.activate(principal,{epoch,count:bad.records.length,digest:await snapshotDigest(bad.records)},authorized)).rejects.toMatchObject({code:'invalid_record'});
  });

  it('deletes a goal regardless of assignment count with generation-safe recreation, exact item CAS and native-only writes',async()=>{
    const generation=requestId(),records:StageInput<AnchorKind>['records']=[fixtureRecord('quarterGoal','2027Q1/pay',goal('pay',generation))];
    const ids=Array.from({length:22},()=>requestId());
    for(const [rank,id] of ids.entries()) {
      records.push(fixtureRecord('checklistItem',id,{title:`Synthetic checklist ${rank}`,kind:'checkbox',rank,archived:false}),
        fixtureRecord('quarterGoalAssignment',id,{itemKind:'checklistItem',itemID:id,link:'goal',pillarID:'pay',goalGeneration:generation}));
    }
    const {journal,principal,epoch}=await qualify(records),id=ids[0]!;
    const first=(await journal.get(principal,{epoch,kind:'quarterGoal',id:'2027Q1/pay'},mcp)).record!;
    const assignment=(await journal.get(principal,{epoch,kind:'quarterGoalAssignment',id},mcp)).record!;
    const item=(await journal.get(principal,{epoch,kind:'checklistItem',id},mcp)).record!;
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'quarterGoal',id:first.id,expectedVersion:first.version,payload:null}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    const update={...quarterArgs(epoch,'save_quarter_goal'),pillarID:'pay',name:'Synthetic pay',outcome:'Updated outcome',commitment:'Updated promise',expectedVersion:first.version};
    const edited=await journal.execute(principal,update,mcp);
    expect(parsePayload({...edited.records[0]!,kind:'quarterGoal'})?.generation).toBe(generation);
    expect(await journal.execute(principal,update,mcp)).toEqual(edited);
    await expect(journal.execute(principal,{...update,requestId:requestId(),pillarID:'learning',expectedVersion:null},mcp)).rejects.toMatchObject({code:'conflict'});
    const deletion={...quarterArgs(epoch,'delete_quarter_goal'),pillarID:'pay',expectedVersion:edited.records[0]!.version};
    await expect(journal.execute(principal,{...deletion,requestId:requestId()},mcp)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.execute(principal,{...update,requestId:requestId(),expectedVersion:edited.records[0]!.version,group:'health'},mcp))
      .rejects.toMatchObject({code:'protected_record'});
    for(const itemID of ids) {
      const old=(await journal.get(principal,{epoch,kind:'quarterGoalAssignment',id:itemID},mcp)).record!;
      const target=(await journal.get(principal,{epoch,kind:'checklistItem',id:itemID},mcp)).record!;
      await journal.execute(principal,{...quarterArgs(epoch,'set_quarter_goal_assignment'),itemKind:'checklistItem',itemID,
        expectedVersion:old.version,expectedItemVersion:target.version,link:'pillar',pillarID:'wealth',goalGeneration:null},mcp);
    }
    const removed=await journal.execute(principal,deletion,mcp);
    expect(removed.records).toHaveLength(1); expect(removed.records[0]!.payload).toBeNull();
    const retained=(await journal.get(principal,{epoch,kind:'quarterGoalAssignment',id},mcp)).record!;
    expect(retained.version).not.toBe(assignment.version);
    expect(parsePayload({...retained,kind:'quarterGoalAssignment'})).toMatchObject({link:'pillar',pillarID:'wealth',goalGeneration:null});
    const recreated=await journal.execute(principal,{...update,requestId:requestId(),expectedVersion:removed.records[0]!.version},mcp);
    const newGeneration=parsePayload({...recreated.records[0]!,kind:'quarterGoal'})!.generation;
    expect(newGeneration).not.toBe(generation);
    expect((await journal.list(principal,{epoch,kind:'quarterGoalAssignment',limit:20},mcp)).records).toHaveLength(20);
    const assign={...quarterArgs(epoch,'set_quarter_goal_assignment'),itemKind:'checklistItem',itemID:id,expectedVersion:retained.version,expectedItemVersion:item.version,
      link:'goal',pillarID:'pay',goalGeneration:newGeneration};
    await expect(journal.execute(principal,{...assign,expectedItemVersion:requestId()},mcp)).rejects.toMatchObject({code:'conflict'});
    await expect(journal.execute(principal,{...assign,requestId:requestId(),goalGeneration:generation},mcp)).rejects.toMatchObject({code:'reference_missing'});
    const assigned=await journal.execute(principal,assign,mcp);
    expect(parsePayload({...assigned.records[0]!,kind:'quarterGoalAssignment'})?.goalGeneration).toBe(newGeneration);
    const reset={...assign,requestId:requestId(),link:'automatic',pillarID:null,goalGeneration:null,expectedVersion:assigned.records[0]!.version};
    const resetReceipt=await journal.execute(principal,reset,mcp);
    expect(resetReceipt.records[0]!.payload).toBeNull();
    const repeated=await journal.execute(principal,{...reset,requestId:requestId(),expectedVersion:resetReceipt.records[0]!.version},mcp);
    expect(repeated.records).toHaveLength(1);expect(repeated.records[0]!.payload).toBeNull();
  });

  it('accepts direct pillar assignments with no goals and rejects mismatched generations',async()=>{
    const id=requestId();
    const {journal,principal,epoch,clock}=await qualify([
      fixtureRecord('threeThing','2026-12-23/0',{day:'2026-12-23',slot:0,thingID:id,title:'Walk',isDone:true})]);
    clock(Date.parse('2026-12-23T13:00:00Z'));
    const thing=(await journal.get(principal,{epoch,id:'2026-12-23/0',kind:'threeThing'},mcp)).record!;
    const assign={...quarterArgs(epoch,'set_quarter_goal_assignment'),itemKind:'threeThing',itemID:id,expectedVersion:null,
      expectedItemVersion:thing.version,link:'pillar',pillarID:'health',goalGeneration:null};
    await expect(journal.execute(principal,{...assign,pillarID:'fitness'},mcp)).rejects.toThrow();
    await expect(journal.execute(principal,{...assign,goalGeneration:requestId()},mcp)).rejects.toThrow();
    await journal.execute(principal,assign,mcp);
    const summary=await journal.getQuarter(principal,'anchor_hosted_get_quarter_goal_review',
      {epoch,quarter:'2027Q1',weekStart:'2026-12-21',timeZone:'UTC'},mcp);
    expect(summary).toMatchObject({rows:expect.arrayContaining([expect.objectContaining({pillarID:'health',completedItemCount:1})])});
  });

  it('uses exact native-only attribution revisions, shares overlapping elapsed time and exposes stale labels honestly',async()=>{
    const pay=requestId(),fitness=requestId(),a=requestId(),b=requestId(),c=requestId(),priority=requestId(),item=requestId();
    const start='2026-12-23T10:00:00Z',mid='2026-12-23T10:30:00Z',endA='2026-12-23T11:00:00Z',endB='2026-12-23T11:30:00Z',endC='2026-12-23T12:00:00Z';
    const {journal,principal,epoch,clock}=await qualify([
      fixtureRecord('quarterGoal','2027Q1/pay',goal('pay',pay)),fixtureRecord('quarterGoal','2027Q1/fitness',goal('fitness',fitness)),
      fixtureRecord('actualEntry',a,{title:'Synthetic career',start,end:endA,sourcePlanID:null,privateDeletionProtected:false}),
      fixtureRecord('actualEntry',b,{title:'Synthetic exercise',start:mid,end:endB,sourcePlanID:null,privateDeletionProtected:false}),
      fixtureRecord('actualEntry',c,{title:'Synthetic unclassified',start:endB,end:endC,sourcePlanID:null,privateDeletionProtected:false}),
      fixtureRecord('threeThing','2026-12-23/0',{day:'2026-12-23',slot:0,thingID:priority,title:'Synthetic priority',isDone:true}),
      fixtureRecord('checklistItem',item,{title:'Synthetic checkbox',kind:'checkbox',rank:0,archived:false}),
      fixtureRecord('checklistCheck',`${item}/2026-12-22`,{itemID:item,day:'2026-12-22',checked:true}),
      fixtureRecord('quarterGoalAssignment',item,{itemKind:'checklistItem',itemID:item,link:'goal',pillarID:'fitness',goalGeneration:fitness}),
    ]);
    clock(Date.parse('2026-12-23T13:00:00Z'));
    const current=await journal.store.authority(principal),goals=await journal.quarterGoals.goals(current),basis=await journal.quarterGoals.basis(current,goals);
    const sourceA=(await journal.get(principal,{epoch,id:a,kind:'actualEntry'},mcp)).record!,sourceB=(await journal.get(principal,{epoch,id:b,kind:'actualEntry'},mcp)).record!;
    const sourcePriority=(await journal.get(principal,{epoch,id:'2026-12-23/0',kind:'threeThing'},mcp)).record!;
    const attribution=(sourceKind:string,sourceID:string,sourceVersion:string,pillarID:string,goalGeneration:string)=>({sourceKind,sourceID,sourceVersion,pillarID,goalGeneration,
      link:'goal',basisVersion:basis,derivedAt:'2026-12-23T12:30:00Z',expectedVersion:null});
    const command={...quarterArgs(epoch,'set_quarter_activity_attributions'),items:[attribution('actualEntry',a,sourceA.version,'pay',pay),
      attribution('actualEntry',b,sourceB.version,'fitness',fitness),attribution('threeThing',priority,sourcePriority.version,'pay',pay)]};
    await expect(journal.execute(principal,command,mcp)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.execute(principal,{...command,items:[{...command.items[0],basisVersion:'0'.repeat(64)}]},authorized,true)).rejects.toMatchObject({code:'conflict'});
    const applied=await journal.execute(principal,command,authorized,true);expect(applied.records).toHaveLength(3);
    expect(await journal.execute(principal,command,authorized,true)).toEqual(applied);
    await expect(journal.execute(principal,command,mcp)).rejects.toMatchObject({code:'protected_record'});
    const query={epoch,quarter:'2027Q1',weekStart:'2026-12-21',timeZone:'UTC'};
    const summary=await journal.getQuarter(principal,'anchor_hosted_get_quarter_goal_review',query,mcp);
    expect(summary).toMatchObject({from:'2026-12-21T00:00:00.000Z',to:'2026-12-23T13:00:00.000Z',basisVersion:basis,
      totals:{recordedSeconds:7200,goalSeconds:5400,unrelatedSeconds:0,reviewSeconds:0,missingSeconds:1800,staleSeconds:0},rows:[
        {pillarID:'wealth',recordedSeconds:2700,linkedItemCount:1,completedItemCount:1},
        {pillarID:'health',recordedSeconds:2700,linkedItemCount:2,completedItemCount:1},
        {pillarID:'relationships',recordedSeconds:0},{pillarID:'personalFulfillment',recordedSeconds:0},
      ]});
    const list=await journal.getQuarter(principal,'anchor_hosted_list_quarter_review_items',{...query,onlyNeedsReview:true},mcp);
    expect(list).toMatchObject({to:'2026-12-28T00:00:00.000Z',items:[{sourceKind:'actualEntry',sourceID:c,sourceRole:'Recorded',attribution:{status:'missing',link:null}}]});
    await journal.execute(principal,{...quarterArgs(epoch,'set_quarter_goal_review'),enabled:true,expectedVersion:null},mcp);
    const stale=await journal.getQuarter(principal,'anchor_hosted_get_quarter_goal_review',query,mcp);
    expect(stale).toMatchObject({totals:{recordedSeconds:7200,goalSeconds:0,missingSeconds:1800,staleSeconds:5400},rows:[{pillarID:'wealth',linkedItemCount:0},{pillarID:'health',linkedItemCount:2},{pillarID:'relationships'},{pillarID:'personalFulfillment'}]});
  });

  it('keeps original occurrence exclusions across template revisions and preserves linked completed history',async()=>{
    const templateID=requestId(),blockID=requestId(),sessionID=requestId(),day='2026-12-23',moved='2026-12-24T03:00:00.000Z';
    const session={startedAt:'2026-12-24T03:00:00.000Z',endedAt:'2026-12-24T03:30:00.000Z',plannedSeconds:1800,bankedSeconds:1800,runningSince:null,stateRaw:'finished',
      endReasonRaw:'completed',pausedAt:null,intent:'Synthetic work',computerActiveSeconds:0,computerAwaySeconds:0,goalID:null,projectID:null,tagIDStrings:[]};
    const {journal,principal,epoch,clock}=await qualify([
      fixtureRecord('scheduleTemplate',templateID,templateFixture),fixtureRecord('focusSession',sessionID,session),
      fixtureRecord('planBlock',blockID,standalone('Moved routine',moved,{templateID,templateOccurrenceDay:'2026-12-23T00:00:00.000Z',isTemplateOverride:true,
        stateRaw:'completed',sessionID,actualStartedAt:session.startedAt,actualEndedAt:session.endedAt})),
      fixtureRecord('actualEntry',blockID,{title:'Edited session',start:'2026-12-24T05:00:00Z',end:'2026-12-24T06:00:00Z',sourcePlanID:blockID,privateDeletionProtected:false}),
    ]);
    clock(Date.parse('2026-12-25T10:00:00Z'));
    const block=(await journal.get(principal,{epoch,kind:'planBlock',id:blockID},mcp)).record!;
    const remove={epoch,requestId:requestId(),confirm:true,action:'delete_schedule_occurrence',id:blockID,expectedVersion:block.version,day,timeZone:'UTC',expectedExclusionVersion:null};
    await expect(journal.execute(principal,{...remove,day:'2026-12-24'},mcp)).rejects.toMatchObject({code:'protected_record'});
    const query={epoch,quarter:'2027Q1',weekStart:'2026-12-21',timeZone:'UTC'};
    const before=await journal.getQuarter(principal,'anchor_hosted_get_quarter_goal_review',query,mcp);
    const deleted=await journal.execute(principal,remove,mcp);
    expect(deleted.records.map(record=>record.kind)).toEqual(['planBlock','routineOccurrenceExclusion','actualEntry']);
    expect(parsePayload({...deleted.records[2]!,kind:'actualEntry'})).toMatchObject({
      title:'Edited session',start:'2026-12-24T05:00:00Z',end:'2026-12-24T06:00:00Z',sourcePlanID:blockID,sourceSessionID:sessionID});
    expect(before).toMatchObject({totals:{recordedSeconds:3600}});
    expect(await journal.getQuarter(principal,'anchor_hosted_get_quarter_goal_review',query,mcp)).toMatchObject({totals:{recordedSeconds:3600}});
    const edit={epoch,requestId:requestId(),confirm:true,action:'save_actual_entry',id:blockID,expectedVersion:deleted.records[2]!.version,
      title:'Edited again',start:'2026-12-24T05:00:00Z',end:'2026-12-24T05:30:00Z'};
    const edited=await journal.execute(principal,edit,mcp);
    expect(parsePayload({...edited.records[0]!,kind:'actualEntry'})).toMatchObject({sourcePlanID:blockID,sourceSessionID:sessionID});
    const raw=parsePayload({...edited.records[0]!,kind:'actualEntry'})!;
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'actualEntry',id:blockID,expectedVersion:edited.records[0]!.version,
      payload:JSON.stringify({...raw,sourceSessionID:requestId()})}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    expect(parsePayload({...deleted.records[1]!,kind:'routineOccurrenceExclusion'})).toEqual({templateID,day,removedBlockIDs:[blockID]});
    expect(await journal.execute(principal,remove,mcp)).toEqual(deleted);
    expect((await journal.get(principal,{epoch,id:sessionID,kind:'focusSession'},mcp)).record).not.toBeNull();
    const materialize=()=>journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'materialize_day',day,timeZone:'UTC'},mcp);
    expect((await materialize()).records).toEqual([]);
    const template=(await journal.get(principal,{epoch,kind:'scheduleTemplate',id:templateID},mcp)).record!;
    const {title,projectID,kindRaw,flexibilityRaw,startMinutesFromMidnight,plannedSeconds,weekdayMask,isBehaviorHabit,habitUsesSuggestedTime}=templateFixture;
    await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_schedule_template',id:templateID,expectedVersion:template.version,day:'2026-12-25',timeZone:'UTC',
      title,projectID,kindRaw,flexibilityRaw,startMinutesFromMidnight,plannedSeconds,weekdayMask,isBehaviorHabit,habitUsesSuggestedTime},mcp);
    expect((await materialize()).records).toEqual([]);
  });

  it('preserves actual fallback for completed non-timer occurrences and guards migrated removal IDs',async()=>{
    const id=requestId(),removed=requestId(),excluded=requestId(),templateID=requestId(),day='2026-12-23';
    const {journal,principal,epoch,clock}=await qualify([
      fixtureRecord('planBlock',id,standalone('Synthetic completed work',day+'T09:00:00Z',{stateRaw:'completed',
        actualStartedAt:day+'T09:00:00Z',actualEndedAt:day+'T10:00:00Z'})),
      fixtureRecord('planRemoval',removed,{blockID:removed}),
      fixtureRecord('routineOccurrenceExclusion',templateID+'/'+day,{templateID,day,removedBlockIDs:[excluded]}),
    ]);
    clock(Date.parse(day+'T12:00:00Z'));
    const query={epoch,quarter:'2027Q1',weekStart:'2026-12-21',timeZone:'UTC'};
    expect(await journal.getQuarter(principal,'anchor_hosted_get_quarter_goal_review',query,mcp)).toMatchObject({totals:{recordedSeconds:3600}});
    const block=(await journal.get(principal,{epoch,kind:'planBlock',id},mcp)).record!;
    const deleted=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'delete_schedule_occurrence',id,expectedVersion:block.version,
      expectedExclusionVersion:null,day,timeZone:'UTC'},mcp);
    expect(deleted.records.map(row=>row.kind)).toEqual(['planBlock','planRemoval','actualEntry']);
    expect(parsePayload({...deleted.records[2]!,kind:'actualEntry'})).toMatchObject({title:'Synthetic completed work',sourcePlanID:id,start:day+'T09:00:00Z',end:day+'T10:00:00Z'});
    expect(await journal.getQuarter(principal,'anchor_hosted_get_quarter_goal_review',query,mcp)).toMatchObject({totals:{recordedSeconds:3600}});
    for(const blockedID of [removed,excluded]) {
      const {title,plannedStart,plannedSeconds,kindRaw,flexibilityRaw,projectID}=standalone('Synthetic planned',day+'T11:00:00Z') as typeof plan;
      await expect(journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_plan_block',id:blockedID,expectedVersion:null,
        title,plannedStart,plannedSeconds,kindRaw,flexibilityRaw,projectID},mcp)).rejects.toMatchObject({code:'protected_record'});
      await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'planBlock',id:blockedID,expectedVersion:null,
        payload:JSON.stringify(standalone('Synthetic planned',day+'T11:00:00Z'))}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    }
  });

  it('rejects cross-domain priority/checklist item UUID collisions at cutover and after activation',async()=>{
    const id=requestId(),day='2026-12-23',priority={day,slot:0,thingID:id,title:'Synthetic priority',isDone:false};
    const checklist={title:'Synthetic checklist',kind:'checkbox',rank:0,archived:false};
    await expect(qualify([fixtureRecord('threeThing',day+'/0',priority),fixtureRecord('checklistItem',id,checklist)])).rejects.toMatchObject({code:'invalid_record'});
    const {journal,principal,epoch,clock}=await qualify([fixtureRecord('threeThing',day+'/0',priority)]);
    clock(Date.parse(day+'T12:00:00Z'));
    await expect(journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'add_checklist_item',id,expectedVersion:null,
      title:checklist.title,kind:checklist.kind},mcp)).rejects.toMatchObject({code:'invalid_record'});
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'checklistItem',id,expectedVersion:null,
      payload:JSON.stringify(checklist)}]},authorized)).rejects.toMatchObject({code:'conflict'});
    const other=requestId();
    const added=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'add_checklist_item',id:other,expectedVersion:null,
      title:checklist.title,kind:checklist.kind},mcp);
    await expect(journal.execute(principal,{epoch,requestId:other,confirm:true,action:'set_three_thing_title',day,timeZone:'UTC',slot:1,
      expectedVersion:null,title:'Synthetic priority'},mcp)).rejects.toMatchObject({code:'invalid_record'});
    expect((await journal.get(principal,{epoch,kind:'checklistItem',id:other},mcp)).record).toEqual(added.records[0]);
    const current=(await journal.get(principal,{epoch,kind:'threeThing',id:day+'/0'},mcp)).record!;
    await journal.execute(principal,{...quarterArgs(epoch,'set_quarter_goal_assignment'),itemKind:'threeThing',itemID:id,expectedVersion:null,
      expectedItemVersion:current.version,link:'review',pillarID:null,goalGeneration:null},mcp);
    const replacement=await journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'set_three_thing_title',day,timeZone:'UTC',
      slot:0,expectedVersion:current.version,title:'New synthetic priority'},mcp);
    expect(replacement.records.map(row=>row.kind)).toEqual(['threeThing','quarterGoalAssignment']);
    expect(replacement.records[1]).toMatchObject({id,payload:null});
    await expect(journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'add_checklist_item',id,expectedVersion:null,
      title:checklist.title,kind:checklist.kind},mcp)).rejects.toMatchObject({code:'invalid_record'});
    const activeID=JSON.parse(replacement.records[0]!.payload!).thingID;
    const linked=await journal.execute(principal,{...quarterArgs(epoch,'set_quarter_goal_assignment'),itemKind:'threeThing',itemID:activeID,
      expectedVersion:null,expectedItemVersion:replacement.records[0]!.version,link:'review',pillarID:null,goalGeneration:null},mcp);
    await journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'threeThing',id:day+'/0',expectedVersion:replacement.records[0]!.version,
      payload:JSON.stringify({...priority,thingID:requestId()})}]},authorized);
    expect(await journal.get(principal,{epoch,kind:'quarterGoalAssignment',id:activeID},mcp)).toMatchObject({record:null,tombstoneVersion:linked.records[0]!.version});
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'checklistItem',id:activeID,expectedVersion:null,
      payload:JSON.stringify(checklist)}]},authorized)).rejects.toMatchObject({code:'conflict'});
  });

  it('rejects creation of ambiguous linked actuals from legacy duplicate plan-session links',async()=>{
    const sessionID=requestId(),one=requestId(),two=requestId(),day='2026-12-23';
    const session={startedAt:day+'T09:00:00Z',endedAt:day+'T09:30:00Z',plannedSeconds:1800,bankedSeconds:1800,runningSince:null,stateRaw:'finished',
      endReasonRaw:'completed',pausedAt:null,intent:'Synthetic work',computerActiveSeconds:0,computerAwaySeconds:0,goalID:null,projectID:null,tagIDStrings:[]};
    const block=standalone('Linked work',day+'T09:00:00Z',{stateRaw:'completed',sessionID,actualStartedAt:session.startedAt,actualEndedAt:session.endedAt});
    const {journal,principal,epoch,clock}=await qualify([fixtureRecord('focusSession',sessionID,session),fixtureRecord('planBlock',one,block),fixtureRecord('planBlock',two,block)]);
    clock(Date.parse(day+'T12:00:00Z'));
    for(const id of [one,two])await expect(journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_actual_entry',id,
      expectedVersion:null,title:'Synthetic edited',start:day+'T10:00:00Z',end:day+'T11:00:00Z'},mcp)).rejects.toMatchObject({code:'protected_record'});
    const priorData={title:'Synthetic edited',start:day+'T10:00:00Z',end:day+'T11:00:00Z',sourcePlanID:one,sourceSessionID:sessionID,privateDeletionProtected:false};
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'actualEntry',id:one,expectedVersion:null,
      payload:JSON.stringify(priorData)}]},authorized)).rejects.toMatchObject({code:'protected_record'});
    // Simulate the historical invalid state through the core ledger alone so
    // both normal entry points are exercised without bypassing new guards.
    const seeded=newRecord({kind:'actualEntry' as const,id:one,payload:JSON.stringify(priorData)},null,Date.parse(day+'T12:00:00Z'));
    await journal.store.mutate(principal,authorized,'synthetic-old-link:'+one,priorData,async()=>({writes:[seeded],result:true}));
    const expectedVersion=seeded.record.version;
    await expect(journal.execute(principal,{epoch,requestId:requestId(),confirm:true,action:'save_actual_entry',id:one,expectedVersion,
      title:'Synthetic correction',start:priorData.start,end:priorData.end},mcp)).rejects.toMatchObject({code:'protected_record'});
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'actualEntry',id:one,expectedVersion,
      payload:JSON.stringify({...priorData,title:'Synthetic correction'})}]},authorized)).rejects.toMatchObject({code:'protected_record'});
  });

  it('keeps blocker suppression on old standalone deletion and derives drift from finished linked actual intervals',async()=>{
    const blockID=requestId(),extraID=requestId(),from='2026-12-23T00:00:00Z',to='2026-12-24T00:00:00Z';
    const {journal,principal,epoch,clock}=await qualify([
      fixtureRecord('planBlock',blockID,standalone('Study course','2026-12-23T09:00:00Z')),
      fixtureRecord('plannerCheckIn',blockID,{title:'Study course',plannedStart:'2026-12-23T09:00:00Z',outcome:'Blocked'}),
      fixtureRecord('actualEntry',extraID,{title:'Study course',start:'2026-12-23T10:00:00Z',end:'2026-12-23T11:00:00Z',sourcePlanID:null,privateDeletionProtected:false}),
    ]);
    clock(Date.parse(to));
    expect(scheduleCategory('Study distributed systems')).toBe('Study');expect(scheduleCategory('1:1 sync')).toBe('Meeting');expect(scheduleCategory('Resume applications')).toBe('Career');
    const drift=await journal.getQuarter(principal,'anchor_hosted_get_category_drift',{epoch,from,to,timeZone:'UTC'},mcp);
    expect(drift).toMatchObject({from,to,rows:[{category:'Study',plannedSeconds:1800,recordedSeconds:3600,missingCount:1,addedSeconds:3600,recoveredSeconds:0,medianStartShiftSeconds:null,deltaSeconds:null}]});
    const block=(await journal.get(principal,{epoch,id:blockID,kind:'planBlock'},mcp)).record!;
    const deleted=await journal.execute(principal,{epoch,id:blockID,requestId:requestId(),confirm:true,action:'delete_plan_block',expectedVersion:block.version},mcp);
    expect(deleted.records.map(row=>row.kind)).toEqual(['planBlock','planRemoval']);
    expect((await journal.get(principal,{epoch,id:blockID,kind:'plannerCheckIn'},mcp)).record).not.toBeNull();
    expect(parsePayload({...deleted.records[1]!,kind:'planRemoval'})).toEqual({blockID});
    await expect(journal.replica.commit(principal,{epoch,requestId:requestId(),mutations:[{kind:'planBlock',id:blockID,expectedVersion:deleted.records[0]!.version,payload:JSON.stringify(standalone('Restored','2026-12-23T09:00:00Z'))}]},authorized)).rejects.toMatchObject({code:'protected_record'});
  });
});
