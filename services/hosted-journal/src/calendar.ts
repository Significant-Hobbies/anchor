import { z } from 'zod';
import { HostedJournalError, canonicalJson, newRecord, sha256, type HostedPrincipal, type HostedStore, type Owner,
  type HostedRecord, type RecordWrite, type ReplicaAuthorization } from 'significant-hobbies-hub/hosted-journal';
import { anchorPolicy, isRemovedPlanID, parsePayload, type AnchorKind, type Payload } from './policy';

const id=z.string().regex(/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/u);
const version=z.uuid().regex(/^[a-f0-9-]+$/u);
const hash=z.string().regex(/^[a-f0-9]{64}$/u);
const identity={epoch:version,requestId:version,confirm:z.literal(true)};
const mapped={mappedBlockCount:z.number().int().min(0).max(20_000),mappedBlockDigest:hash,mappingFingerprint:hash};
const timing={title:z.string().max(10_000).refine(value=>value.trim().length>0),plannedStart:z.iso.datetime({offset:true}),
  plannedSeconds:z.number().int().safe().min(60)};
export const calendarStatus=z.strictObject({epoch:version});
export const calendarClaim=z.strictObject({...identity,...mapped,expectedPublisherRevision:version.nullable()});
const calendarOperation=z.discriminatedUnion('action',[
  z.strictObject({action:z.literal('create'),id,expectedVersion:z.null(),...timing}),
  z.strictObject({action:z.literal('update'),id,expectedVersion:version,...timing}),
  z.strictObject({action:z.literal('remove'),id,expectedVersion:version}),
  z.strictObject({action:z.literal('detach'),id,expectedVersion:version}),
]);
export const calendarApply=z.strictObject({...identity,...mapped,publisherRevision:version,
  operations:z.array(calendarOperation).min(1).max(10)}).refine(value=>new Set(value.operations.map(operation=>operation.id)).size===value.operations.length);
export const calendarRemove=z.strictObject({...identity,id,expectedVersion:version});
export const calendarRelease=z.strictObject({...identity,publisherRevision:version,mappingFingerprint:hash});
export const calendarNames=['anchor_hosted_calendar_status','anchor_hosted_calendar_claim','anchor_hosted_calendar_apply','anchor_hosted_calendar_remove','anchor_hosted_calendar_release','anchor_hosted_calendar_resolve'] as const;
type Claim=z.infer<typeof calendarClaim>;
type Apply=z.infer<typeof calendarApply>;
type Operation=z.infer<typeof calendarOperation>;
type Publisher={device_id:string;revision:string;request_id:string;request_digest:string;mapping_fingerprint:string};
type Record=HostedRecord<AnchorKind>;
const hasCalendar=(value:Payload<'planBlock'>)=>value.integrationProtection==='calendar'||value.integrationProtection==='both';
function conflict():never {throw new HostedJournalError('conflict','The hosted calendar changed. Refresh its current versions.');}
function denied():never {throw new HostedJournalError('consent_changed','This native replica is not the current calendar publisher.');}
function protectedRecord():never {throw new HostedJournalError('protected_record','This calendar entry contains retained planner or recorded history.');}
function requireActive(owner:Owner,epoch:string) {if(owner.epoch!==epoch||owner.state!=='active')denied();}

/** The product stores only the opaque native publisher grant and approved
 * PlanBlock records. Calendar provider identities and mapping remain native.
 * Publication is guarded by the current publisher revision in the same D1
 * transaction as its ordinary HostedStore native grant/record CAS. */
export class AnchorHostedCalendar {
  constructor(private readonly db:D1Database,private readonly store:HostedStore<AnchorKind>,private readonly clock:()=>number=Date.now) {}
  private publisher(owner:Owner) {
    return this.db.prepare('SELECT device_id,revision,request_id,request_digest,mapping_fingerprint FROM anchor_calendar_publishers WHERE owner_id=? AND epoch=?')
      .bind(owner.owner_id,owner.epoch).first<Publisher>();
  }
  private async authorizeRevision(owner:Owner,revision:string,fingerprint:string,deviceId:string) {
    const historical=await this.db.prepare('SELECT 1 AS found FROM anchor_calendar_publisher_revisions WHERE owner_id=? AND epoch=? AND revision=? AND mapping_fingerprint=? AND device_id=?')
      .bind(owner.owner_id,owner.epoch,revision,fingerprint,deviceId).first();
    if(!historical)denied();
  }
  private async summary(owner:Owner) {
    const ids:string[]=[];
    let after={kind:'',id:''};
    for(;;) {
      const page=await this.store.scanPage(owner,after,['planBlock']);
      if(!page.length)break;
      for(const row of page)if(row.payload!==null&&hasCalendar(parsePayload({...row,kind:'planBlock'})!))ids.push(row.id);
      after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
    }
    return {calendarBlockCount:ids.length,calendarBlockDigest:await sha256(ids.sort().join('\n'))};
  }
  private async verifyMapping(owner:Owner,input:{mappedBlockCount:number;mappedBlockDigest:string}) {
    const summary=await this.summary(owner);
    if(summary.calendarBlockCount!==input.mappedBlockCount||summary.calendarBlockDigest!==input.mappedBlockDigest)conflict();
    return summary;
  }
  async status(principal:HostedPrincipal,input:z.infer<typeof calendarStatus>,deviceId:string,authorize:ReplicaAuthorization) {
    const owner=await this.store.authority(principal);requireActive(owner,input.epoch);await authorize(owner);
    const current=await this.publisher(owner), summary=await this.summary(owner);
    await this.store.assertUnchanged(owner);
    return {...summary,isPublisher:current?.device_id===deviceId,publisherRevision:current?.revision??null,mappingFingerprint:current?.mapping_fingerprint??null};
  }
  private claimReceipt(row:Publisher,input:Claim,deviceId:string,digest:string) {
    if(row.device_id!==deviceId||row.request_digest!==digest)conflict();
    return {isPublisher:true as const,publisherRevision:row.revision,calendarBlockCount:input.mappedBlockCount,calendarBlockDigest:input.mappedBlockDigest,mappingFingerprint:row.mapping_fingerprint};
  }
  async claim(principal:HostedPrincipal,input:Claim,deviceId:string,authorize:ReplicaAuthorization) {
    const owner=await this.store.authority(principal);requireActive(owner,input.epoch);await authorize(owner);
    const prior=await this.publisher(owner),digest=await sha256(canonicalJson(input));
    if(prior?.request_id===input.requestId) {
      await this.store.assertUnchanged(owner);return this.claimReceipt(prior,input,deviceId,digest);
    }
    if((prior?.revision??null)!==input.expectedPublisherRevision||prior&&prior.mapping_fingerprint!==input.mappingFingerprint)conflict();
    await this.verifyMapping(owner,input);
    const nextRevision=crypto.randomUUID();
    // NOT NULL on owner_id makes a stale authority/snapshot/publisher guard
    // fail atomically, without advancing the unrelated replica revision.
    const guard=`owner_id=? AND epoch=? AND state='active' AND consent_revision=? AND native_revision=? AND sequence=?
      AND ((? IS NULL AND NOT EXISTS(SELECT 1 FROM anchor_calendar_publishers p WHERE p.owner_id=hosted_authorities.owner_id AND p.epoch=hosted_authorities.epoch))
        OR EXISTS(SELECT 1 FROM anchor_calendar_publishers p WHERE p.owner_id=hosted_authorities.owner_id AND p.epoch=hosted_authorities.epoch AND p.revision=?))`;
    try {
      const changed=await this.db.prepare(`INSERT INTO anchor_calendar_publishers(owner_id,epoch,device_id,revision,request_id,request_digest,mapping_fingerprint)
        VALUES((SELECT owner_id FROM hosted_authorities WHERE ${guard}),?,?,?,?,?,?)
        ON CONFLICT(owner_id,epoch) DO UPDATE SET device_id=excluded.device_id,revision=excluded.revision,
        request_id=excluded.request_id,request_digest=excluded.request_digest`)
        .bind(owner.owner_id,owner.epoch,owner.consent_revision,owner.native_revision,owner.sequence,input.expectedPublisherRevision,input.expectedPublisherRevision,
          owner.epoch,deviceId,nextRevision,input.requestId,digest,input.mappingFingerprint).run();
      if(changed.meta.changes!==1)conflict();
    } catch {
      const latest=await this.store.authority(principal);requireActive(latest,input.epoch);await authorize(latest);
      const replay=await this.publisher(latest);
      if(replay?.request_id!==input.requestId)conflict();
      await this.store.assertUnchanged(latest);return this.claimReceipt(replay,input,deviceId,digest);
    }
    const verified=await this.publisher(owner);
    if(verified?.revision!==nextRevision)conflict();
    return this.claimReceipt(verified,input,deviceId,digest);
  }
  async release(principal:HostedPrincipal,input:z.infer<typeof calendarRelease>,deviceId:string,authorize:ReplicaAuthorization) {
    const owner=await this.store.authority(principal);requireActive(owner,input.epoch);await authorize(owner);
    const prior=await this.publisher(owner),digest=await sha256(canonicalJson(input));
    const summary=await this.summary(owner);
    await this.authorizeRevision(owner,input.publisherRevision,input.mappingFingerprint,deviceId);
    if(prior?.device_id===''&&prior.request_id===input.requestId&&prior.request_digest===digest) {
      await this.store.assertUnchanged(owner);
      return {...summary,isPublisher:false,publisherRevision:prior.revision,mappingFingerprint:prior.mapping_fingerprint};
    }
    if(prior?.device_id!==deviceId||prior.revision!==input.publisherRevision||prior.mapping_fingerprint!==input.mappingFingerprint)denied();
    const nextRevision=crypto.randomUUID();
    const result=await this.db.prepare(`UPDATE anchor_calendar_publishers SET device_id='',revision=?,request_id=?,request_digest=?
      WHERE owner_id=? AND epoch=? AND device_id=? AND revision=? AND mapping_fingerprint=?
        AND EXISTS(SELECT 1 FROM hosted_authorities h WHERE h.owner_id=anchor_calendar_publishers.owner_id
          AND h.epoch=anchor_calendar_publishers.epoch AND h.state='active' AND h.consent_revision=? AND h.native_revision=? AND h.sequence=?)`)
      .bind(nextRevision,input.requestId,digest,owner.owner_id,owner.epoch,deviceId,input.publisherRevision,input.mappingFingerprint,
        owner.consent_revision,owner.native_revision,owner.sequence).run();
    if(result.meta.changes!==1)conflict();
    return {...summary,isPublisher:false,publisherRevision:nextRevision,mappingFingerprint:input.mappingFingerprint};
  }
  private write<K extends AnchorKind>(kind:K,id:string,data:Payload<K>|null,prior:Record|null,now:number) {
    const row={kind,id,payload:data===null?null:JSON.stringify(data)};anchorPolicy.validate(row);return newRecord(row,prior,now);
  }
  private async guardTimer(owner:Owner,id:string) {
    const timer=await this.store.read(owner,'timerState','active');
    if(timer?.payload==null||parsePayload({...timer,kind:'timerState'})!.planBlockID===id)protectedRecord();
  }
  private async guardHistory(owner:Owner,id:string) {
    let after={kind:'',id:''};
    for(;;) {
      const rows=await this.store.scanPage(owner,after,['actualEntry','divergenceEvent']);
      if(!rows.length)return;
      for(const row of rows)if(row.payload!==null&&(
        row.kind==='actualEntry'&&parsePayload({...row,kind:'actualEntry'})!.sourcePlanID===id||
        row.kind==='divergenceEvent'&&parsePayload({...row,kind:'divergenceEvent'})!.blockID===id))protectedRecord();
      after={kind:rows.at(-1)!.kind,id:rows.at(-1)!.id};
    }
  }
  private async operation(owner:Owner,input:Operation,now:number):Promise<RecordWrite<AnchorKind>[]> {
    const prior=await this.store.read(owner,'planBlock',input.id),at=new Date(now).toISOString();
    if((prior?.version??null)!==input.expectedVersion)conflict();
    if(input.action==='create') {
      if(prior||await isRemovedPlanID(owner,this.store,input.id))protectedRecord();
      return [this.write('planBlock',input.id,{title:input.title,plannedStart:input.plannedStart,plannedSeconds:input.plannedSeconds,
        kindRaw:'commitment',flexibilityRaw:'fixed',stateRaw:'planned',createdAt:at,updatedAt:at,projectID:null,templateID:null,templateOccurrenceDay:null,
        isTemplateOverride:false,sessionID:null,actualStartedAt:null,actualEndedAt:null,isUnplannedTimeLog:false,integrationProtection:'calendar',privateDeletionProtected:false},null,now)];
    }
    if(!prior||prior.payload===null)conflict();
    const block=parsePayload({...prior,kind:'planBlock'})!;
    if(!hasCalendar(block))protectedRecord();
    await this.guardTimer(owner,input.id);
    if(input.action==='detach') {
      return [this.write('planBlock',input.id,{...block,integrationProtection:block.integrationProtection==='both'?'reminder':'none',updatedAt:at},prior,now)];
    }
    // Match the native provider-schedule boundary. An imported block that
    // has been claimed by the owner or timer may only be safely detached.
    if(block.stateRaw!=='planned'||block.sessionID||block.actualStartedAt||block.actualEndedAt||block.isTemplateOverride||
      block.templateID||block.templateOccurrenceDay||block.isUnplannedTimeLog)protectedRecord();
    if(input.action==='update') {
      return [this.write('planBlock',input.id,{...block,title:input.title,plannedStart:input.plannedStart,plannedSeconds:input.plannedSeconds,updatedAt:at},prior,now)];
    }
    if(block.integrationProtection!=='calendar'||block.privateDeletionProtected!==false||block.projectID!==null||
      block.kindRaw!=='commitment'||block.flexibilityRaw!=='fixed')protectedRecord();
    await this.guardHistory(owner,input.id);
    const marker=await this.store.read(owner,'planRemoval',input.id);
    if(marker?.payload!=null)protectedRecord();
    return [this.write('planBlock',input.id,null,prior,now),this.write('planRemoval',input.id,{blockID:input.id},marker,now)];
  }
  async apply(principal:HostedPrincipal,input:Apply,deviceId:string,authorize:ReplicaAuthorization,resolve=false) {
    // On interrupted automatic publication the device resolves the original
    // request, never re-dispatching potentially unselected provider data.
    // The same exact receipt key/hash transaction either returns the prior
    // committed result or reserves a terminal no-write cancellation.
    const now=this.clock();
    return this.store.mutate<{state:'applied'|'cancelled';records:Record[];sequence:number}>(principal,async owner=>{
      requireActive(owner,input.epoch);await authorize(owner);
      await this.authorizeRevision(owner,input.publisherRevision,input.mappingFingerprint,deviceId);
    },`anchor:calendar:${input.publisherRevision}:${input.requestId}`,input,async owner=>{
      const current=await this.publisher(owner);
      if(current?.device_id!==deviceId||current.revision!==input.publisherRevision||current.mapping_fingerprint!==input.mappingFingerprint)conflict();
      if(resolve)return {writes:[],result:{state:'cancelled',records:[],sequence:owner.sequence}};
      await this.verifyMapping(owner,input);
      const writes:RecordWrite<AnchorKind>[]=[];
      for(const operation of input.operations)writes.push(...await this.operation(owner,operation,now));
      return {writes,result:{state:'applied' as const,records:writes.map(write=>write.record),sequence:owner.sequence+writes.length}};
    });
  }
  async remove(principal:HostedPrincipal,input:z.infer<typeof calendarRemove>,authorize:ReplicaAuthorization) {
    const now=this.clock();
    return this.store.mutate(principal,async owner=>{requireActive(owner,input.epoch);await authorize(owner);},
      `anchor:request:${input.requestId}`,input,async owner=>{
        const writes=await this.operation(owner,{action:'remove',id:input.id,expectedVersion:input.expectedVersion},now);
        return {writes,result:{state:'applied' as const,records:writes.map(write=>write.record),sequence:owner.sequence+writes.length}};
      });
  }
}
