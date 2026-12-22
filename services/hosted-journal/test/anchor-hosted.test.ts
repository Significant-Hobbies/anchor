import { beforeAll, afterAll, describe, expect, it } from 'vitest';
import { Miniflare } from 'miniflare';
import { readFileSync } from 'node:fs';
import { JournalCipher, HostedJournalError, ownerKey, snapshotDigest, type HostedPrincipal, type StageInput,
  type ReplicaAuthorization } from 'significant-hobbies-hub/hosted-journal';
import { AnchorHostedJournal } from '../src/journal';
import { anchorPolicy, parsePayload, type AnchorKind } from '../src/policy';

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

beforeAll(async()=>{
  mf=new Miniflare({workers:[{config:{name:'anchor-journal-test',compatibilityDate:'2026-10-19',manifest:{mainModule:'index.js',modules:{'index.js':{type:'esm',contents:'export default {fetch(){return new Response("isolated synthetic fixture")}}'}}},env:{DB:{type:'d1',id:'anchor-journal-test'}}}}]});
  db=await mf.getD1Database('DB') as unknown as D1Database;
  const schema=readFileSync(new URL(import.meta.resolve('significant-hobbies-hub/hosted-journal/schema.sql')),'utf8');
  await db.batch(schema.split(';').filter(statement=>statement.trim()).map(statement=>db.prepare(statement)));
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
  const staged=await journal.replica.stage(principal,{epoch,requestId:requestId(),records:[fixtureRecord('timerState','active',idle),...extra]},authorized);
  await journal.replica.activate(principal,{epoch,count:staged.records.length,digest:await snapshotDigest(staged.records)},authorized);
  return {journal,principal,epoch,staged,clock:(value:number)=>{clock=value}};
}

function timerVersion(status:Awaited<ReturnType<AnchorHostedJournal['timer']['status']>>) {return status.timer.version;}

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
});
