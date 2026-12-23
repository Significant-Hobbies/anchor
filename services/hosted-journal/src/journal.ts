import { z } from 'zod';
import { HostedStore, HostedReplicaSync, HostedJournalError, newRecord, authorityResult, validUUID,
  type HostedPrincipal, type JournalCipher, type Owner, type ReplicaAuthorization, type HostedRecord,
  type RecordWrite } from 'significant-hobbies-hub/hosted-journal';
import { anchorPolicy, anchorGraph, kinds, parsePayload, type AnchorKind, type Payload } from './policy';
import { AnchorLogicalTimer } from './timer';
import { AnchorReplicaGrants } from './replicas';
import { AnchorHostedStructured } from './structured';
import { AnchorHostedPlannerDay, plannerDayAction, plannerDayRead } from './planner-day';
import { HostedAnchorAnalytics, analyticsQuery } from './analytics';

const uuid = z.string().refine(value => validUUID(value) && value === value.toLowerCase());
const version = uuid;
const epoch = z.string().min(1).max(128);
const title = z.string().trim().min(1).max(240);
const tintIndex = z.number().int().min(0).max(15);
const style = { tintIndex, symbolName: z.string().min(1).max(100) };
const base = { requestId: uuid, epoch, id: uuid, expectedVersion: version.nullable(), confirm: z.literal(true) };
const schedule = { title, plannedStart: z.iso.datetime({offset:true}), plannedSeconds: z.number().int().min(60).max(86_400),
  kindRaw: z.enum(['focus','routine','commitment','rest','enjoyment']), flexibilityRaw: z.enum(['fixed','flexible','optional']), projectID: uuid.nullable() };
export const journalAction = z.discriminatedUnion('action', [
  z.strictObject({...base, action:z.literal('save_tag'), name:title, tintIndex}),
  z.strictObject({...base, action:z.literal('save_project'), name:title, ...style}),
  z.strictObject({...base, action:z.literal('save_goal'), title, ...style,
    themeRaw:z.enum(['building','writing','learning','planning','communication','admin','creative','other']).nullable()}),
  z.strictObject({...base, expectedVersion:version, action:z.literal('archive_metadata'), kind:z.enum(['savedTag','project','goal'])}),
  z.strictObject({...base, expectedVersion:version, action:z.literal('restore_metadata'), kind:z.enum(['savedTag','project','goal'])}),
  z.strictObject({...base, action:z.literal('save_plan_block'), ...schedule,privateDeletionProtected:z.literal(true).optional()}),
  z.strictObject({...base, expectedVersion:version, action:z.literal('delete_plan_block'),preservePrivate:z.literal(true).optional()}),
]);
type Action = z.infer<typeof journalAction>;
type Row = HostedRecord<AnchorKind>;
type ExecutionReceipt = {state:'applied';records:Row[];sequence:number;hasMore?:boolean};

function conflict(message = 'The selected Anchor record changed. Read its current version first.'): never {
  throw new HostedJournalError('conflict', message);
}
function protectedRecord(): never {
  throw new HostedJournalError('protected_record', 'The record requires a native operation to preserve linked state.');
}
function requireActive(owner: Owner, requestedEpoch: string) {
  if (owner.epoch !== requestedEpoch || owner.state !== 'active') conflict('The hosted Anchor authority changed.');
}
const mcpRead = z.strictObject({epoch,kind:z.enum(kinds),id:z.string().min(1).max(128)});
const mcpList = z.strictObject({epoch,kind:z.enum(kinds),afterID:z.string().max(128).optional(),limit:z.number().int().min(1).max(20).optional()});

/** Product policy on the reusable encrypted journal. The RPC adapter supplies
 * verified Google/Apple principal and a mandatory per-request grant check. */
export class AnchorHostedJournal {
  readonly store: HostedStore<AnchorKind>;
  readonly replica: HostedReplicaSync<AnchorKind>;
  readonly timer: AnchorLogicalTimer;
  readonly grants: AnchorReplicaGrants;
  readonly structured: AnchorHostedStructured;
  readonly plannerDay: AnchorHostedPlannerDay;
  readonly analytics: HostedAnchorAnalytics;

  constructor(db: D1Database, cipher: JournalCipher, private readonly clock: () => number = Date.now) {
    this.store = new HostedStore(db,cipher,'anchor',anchorPolicy);
    this.replica = new HostedReplicaSync(this.store,anchorGraph);
    this.timer = new AnchorLogicalTimer(this.store,clock);
    this.grants = new AnchorReplicaGrants(db,this.store);
    this.structured = new AnchorHostedStructured(this.store,clock);
    this.plannerDay = new AnchorHostedPlannerDay(this.store);
    this.analytics = new HostedAnchorAnalytics(this.store);
  }

  async authority(principal: HostedPrincipal, authorize: ReplicaAuthorization) {
    const owner = await this.store.authority(principal);
    await authorize(owner);
    await this.store.assertUnchanged(owner);
    return authorityResult(owner);
  }

  async get(principal: HostedPrincipal, raw: unknown, authorize: ReplicaAuthorization) {
    const parsed = mcpRead.safeParse(raw);
    if (!parsed.success) throw new HostedJournalError('invalid_input','Invalid Anchor journal key.');
    const {epoch:requestedEpoch,kind,id} = parsed.data;
    anchorPolicy.validate({kind,id,payload:null});
    // Read history after settling any due logical session, so a disconnected
    // device is not needed to observe its completed elapsed time.
    await this.timer.status(principal,requestedEpoch,authorize);
    const owner = await this.store.authority(principal);
    requireActive(owner,requestedEpoch); await authorize(owner);
    const record = await this.store.read(owner,kind,id);
    await this.store.assertUnchanged(owner);
    return {record:record?.payload == null ? null : record,tombstoneVersion:record?.payload===null?record.version:null,sequence:owner.sequence};
  }

  async list(principal: HostedPrincipal, raw: unknown, authorize: ReplicaAuthorization) {
    const parsed = mcpList.safeParse(raw);
    if (!parsed.success) throw new HostedJournalError('invalid_input','Invalid Anchor journal page.');
    const {epoch:requestedEpoch,kind,afterID='',limit=20} = parsed.data;
    if (afterID) anchorPolicy.validate({kind,id:afterID,payload:null});
    await this.timer.status(principal,requestedEpoch,authorize);
    const owner = await this.store.authority(principal);
    requireActive(owner,requestedEpoch); await authorize(owner);
    const page = await this.store.recordPage(owner,{kind,id:afterID},[kind],limit+1);
    const rows = page.slice(0,limit);
    await this.store.assertUnchanged(owner);
    return {records:rows.filter(row=>row.payload!==null), nextAfterID:page.length>limit ? rows.at(-1)!.id : null, sequence:owner.sequence};
  }

  async execute(principal: HostedPrincipal, raw: unknown, authorize: ReplicaAuthorization,allowPrivatePreservation=false):Promise<ExecutionReceipt> {
    const parsed = journalAction.safeParse(raw);
    if (!parsed.success) {
      const dayAction=plannerDayAction.safeParse(raw);
      if (!dayAction.success) return this.structured.execute(principal,raw,authorize,allowPrivatePreservation);
      const input=dayAction.data,now=this.clock();
      if('preservePrivate' in input&&input.preservePrivate&&!allowPrivatePreservation) protectedRecord();
      return this.store.mutate(principal,async owner=>{requireActive(owner,input.epoch);await authorize(owner);},
        `anchor:request:${input.requestId}`,raw,async owner=>{
          const outcome:{writes:RecordWrite<AnchorKind>[];hasMore?:boolean}=input.action==='materialize_day'?await this.plannerDay.materialize(owner,input,now):
            {writes:await this.plannerDay.plan(owner,input,now,allowPrivatePreservation)};
          return {writes:outcome.writes,result:{state:'applied' as const,records:outcome.writes.map(write=>write.record),sequence:owner.sequence+outcome.writes.length,
            ...(outcome.hasMore===undefined?{}:{hasMore:outcome.hasMore})}};
        });
    }
    const input = parsed.data;
    if('preservePrivate' in input&&input.preservePrivate&&!allowPrivatePreservation) protectedRecord();
    const now = this.clock();
    return this.store.mutate(principal,async owner=>{requireActive(owner,input.epoch);await authorize(owner);},
      `anchor:request:${input.requestId}`,raw,async owner=>{
        const writes = await this.plan(owner,input,now,allowPrivatePreservation);
        return {writes,result:{state:'applied' as const,records:writes.map(write=>write.record),sequence:owner.sequence+writes.length}};
      });
  }

  async getPlannerDay(principal:HostedPrincipal,raw:unknown,authorize:ReplicaAuthorization) {
    const parsed=plannerDayRead.safeParse(raw);
    if(!parsed.success) throw new HostedJournalError('invalid_input','Invalid planner day request.');
    const input=parsed.data;
    await this.timer.status(principal,input.epoch,authorize);
    const owner=await this.store.authority(principal);
    requireActive(owner,input.epoch);await authorize(owner);
    const result=await this.plannerDay.read(owner,input);
    await this.store.assertUnchanged(owner);
    return result;
  }

  async getAnalytics(principal:HostedPrincipal,raw:unknown,authorize:ReplicaAuthorization) {
    const parsed=analyticsQuery.safeParse(raw);
    if(!parsed.success) throw new HostedJournalError('invalid_input','Invalid Anchor analytics query.');
    const input=parsed.data;
    await this.timer.status(principal,input.epoch,authorize);
    const owner=await this.store.authority(principal);
    requireActive(owner,input.epoch);await authorize(owner);
    const result=await this.analytics.read(owner,input,this.clock());
    await this.store.assertUnchanged(owner);
    return result;
  }

  private write<K extends AnchorKind>(kind: K, id: string, data: Payload<K> | null, prior: Row | null, now: number) {
    const record = {kind,id,payload:data === null ? null : JSON.stringify(data)};
    anchorPolicy.validate(record);
    return newRecord(record,prior,now);
  }

  private async prior(owner: Owner, kind: AnchorKind, input: Action) {
    const record = await this.store.read(owner,kind,input.id);
    if ((record?.version ?? null) !== input.expectedVersion || (record && record.payload === null)) conflict();
    return record;
  }

  private async plan(owner: Owner, input: Action, now: number,allowPrivatePreservation:boolean): Promise<RecordWrite<AnchorKind>[]> {
    const at = new Date(now).toISOString();
    if (input.action === 'archive_metadata'||input.action==='restore_metadata') {
      const prior = await this.prior(owner,input.kind,input);
      if (!prior) conflict();
      const data = parsePayload({...prior,kind:input.kind})!;
      const archive=input.action==='archive_metadata';
      if (archive?(data.archivedAt!==null):(data.archivedAt===null)) protectedRecord();
      return [this.write(input.kind,input.id,{...data,archivedAt:archive?at:null},prior,now)];
    }
    if (input.action === 'save_tag') {
      const prior = await this.prior(owner,'savedTag',input);
      const data = prior ? parsePayload({...prior,kind:'savedTag'}) : null;
      if (data?.archivedAt) protectedRecord();
      return [this.write('savedTag',input.id,{name:input.name,tintIndex:input.tintIndex,createdAt:data?.createdAt??at,archivedAt:null},prior,now)];
    }
    if (input.action === 'save_project') {
      const prior = await this.prior(owner,'project',input);
      const data = prior ? parsePayload({...prior,kind:'project'}) : null;
      if (data?.archivedAt) protectedRecord();
      return [this.write('project',input.id,{name:input.name,tintIndex:input.tintIndex,symbolName:input.symbolName,createdAt:data?.createdAt??at,archivedAt:null},prior,now)];
    }
    if (input.action === 'save_goal') {
      const prior = await this.prior(owner,'goal',input);
      const data = prior ? parsePayload({...prior,kind:'goal'}) : null;
      if (data?.archivedAt) protectedRecord();
      return [this.write('goal',input.id,{title:input.title,tintIndex:input.tintIndex,symbolName:input.symbolName,themeRaw:input.themeRaw,createdAt:data?.createdAt??at,archivedAt:null},prior,now)];
    }
    const prior = await this.prior(owner,'planBlock',input);
    const data = prior ? parsePayload({...prior,kind:'planBlock'}) : null;
    if (data && (data.stateRaw!=='planned'||data.sessionID||data.actualStartedAt||data.actualEndedAt||data.templateID||
      data.templateOccurrenceDay||data.isTemplateOverride||data.isUnplannedTimeLog||data.integrationProtection!=='none')) protectedRecord();
    if (input.action === 'delete_plan_block') {
      if (!prior) conflict();
      if(data?.privateDeletionProtected!==false&&!(allowPrivatePreservation&&input.preservePrivate===true)) protectedRecord();
      let after = {kind:'',id:''};
      do {
        const page = await this.store.scanPage(owner,after,['divergenceEvent','actualEntry']);
        if (!page.length) break;
        for (const row of page) {
          if (row.payload===null) continue;
          if (row.kind==='divergenceEvent' && parsePayload({...row,kind:'divergenceEvent'})!.blockID===input.id) protectedRecord();
          if (row.kind==='actualEntry' && parsePayload({...row,kind:'actualEntry'})!.sourcePlanID===input.id) protectedRecord();
        }
        after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
      } while (true);
      return [this.write('planBlock',input.id,null,prior,now)];
    }
    if (input.projectID) {
      const project=await this.store.read(owner,'project',input.projectID);
      if (!project?.payload || parsePayload({...project,kind:'project'})!.archivedAt) protectedRecord();
    }
    const next: Payload<'planBlock'> = {title:input.title,plannedStart:input.plannedStart,plannedSeconds:input.plannedSeconds,
      kindRaw:input.kindRaw,flexibilityRaw:input.flexibilityRaw,projectID:input.projectID,createdAt:data?.createdAt??at,updatedAt:at,
      stateRaw:'planned',templateID:null,templateOccurrenceDay:null,isTemplateOverride:false,sessionID:null,actualStartedAt:null,
      actualEndedAt:null,isUnplannedTimeLog:false,integrationProtection:'none',
      privateDeletionProtected:input.privateDeletionProtected===true||(data?data.privateDeletionProtected!==false:false)};
    const writes: RecordWrite<AnchorKind>[] = [this.write('planBlock',input.id,next,prior,now)];
    if (data && (Date.parse(data.plannedStart)!==Date.parse(next.plannedStart)||data.plannedSeconds!==next.plannedSeconds)) {
      if (await this.store.read(owner,'divergenceEvent',input.requestId)) conflict();
      writes.push(this.write('divergenceEvent',input.requestId,{blockID:input.id,sessionID:null,distractionID:null,
        occurredAt:at,kindRaw:'deliberateReplan',evidenceRaw:'scheduleChange',userConfirmed:false},null,now));
    }
    return writes;
  }
}
