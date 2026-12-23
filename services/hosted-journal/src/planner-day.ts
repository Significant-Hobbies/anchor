import { z } from 'zod';
import { canonicalJson, HostedJournalError, MAX_BATCH_RECORDS, newRecord, sha256,
  type HostedRecord, type HostedStore, type Owner, type RecordWrite } from 'significant-hobbies-hub/hosted-journal';
import { anchorPolicy, parsePayload, isRemovedPlanID, type AnchorKind, type Payload } from './policy';

const uuid = z.string().regex(/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/u);
const hash = z.string().regex(/^[a-f0-9]{64}$/u);
const day = { day:z.iso.date(), timeZone:z.string().min(1).max(100) };
const base = { epoch:z.uuid(), requestId:uuid, confirm:z.literal(true) };
const schedule = {title:z.string().trim().min(1).max(240),projectID:uuid.nullable(),
  kindRaw:z.enum(['focus','routine','commitment','rest','enjoyment']),flexibilityRaw:z.enum(['fixed','flexible','optional']),
  startMinutesFromMidnight:z.number().int().min(0).max(1439),plannedSeconds:z.number().int().min(60).max(86_400),
  weekdayMask:z.number().int().min(0).max(127),isBehaviorHabit:z.boolean(),habitUsesSuggestedTime:z.boolean()};
export const plannerDayRead = z.strictObject({epoch:z.uuid(),...day,habitID:uuid.optional()});
const actions = [
  z.strictObject({...base,...day,action:z.literal('set_habit_completed'),habitID:uuid,checked:z.boolean(),expectedVersion:hash}),
  z.strictObject({...base,...day,action:z.literal('place_habit'),habitID:uuid,id:uuid,plannedStart:z.iso.datetime({offset:true}),
    plannedSeconds:z.number().int().min(60).max(86_400),expectedVersion:hash}),
  z.strictObject({...base,...day,action:z.literal('record_day_confirmation'),decision:z.enum(['usual','adjusted','later']),expectedVersion:hash}),
  z.strictObject({...base,...day,action:z.literal('materialize_day')}),
  z.strictObject({...base,...day,...schedule,action:z.literal('save_schedule_template'),id:uuid,expectedVersion:uuid.nullable(),preservePrivate:z.literal(true).optional()}),
  z.strictObject({...base,...day,action:z.literal('archive_schedule_template'),id:uuid,expectedVersion:uuid,preservePrivate:z.literal(true).optional()}),
  z.strictObject({...base,...day,action:z.literal('reconcile_schedule_template'),id:uuid,expectedVersion:uuid,preservePrivate:z.literal(true).optional()}),
  z.strictObject({...base,...day,action:z.literal('copy_day'),targetDay:z.iso.date(),
    ids:z.array(uuid).min(1).max(MAX_BATCH_RECORDS).refine(ids=>new Set(ids).size===ids.length).optional()}),
  z.strictObject({...base,...day,action:z.literal('delete_schedule_occurrence'),id:uuid,expectedVersion:uuid,
    expectedExclusionVersion:uuid.nullable(),preservePrivate:z.literal(true).optional()}),
] as const;
export const plannerDayAction = z.discriminatedUnion('action',actions);
type Action = z.infer<typeof plannerDayAction>;
type Row = HostedRecord<AnchorKind>;
type Value<K extends AnchorKind> = {record:Row;data:Payload<K>};

function protectedRecord():never { throw new HostedJournalError('protected_record','The planner record requires native handling.'); }
function conflict():never { throw new HostedJournalError('conflict','The selected planner day changed. Read its current version first.'); }

/** Use the first instant of the requested Gregorian day, including 23/25-hour
 * days. Recurring schedules add elapsed minutes from that instant, as the
 * native Calendar date(byAdding: .minute, …) implementation does. */
export class PlannerDay {
  readonly start:number;
  readonly weekdayBit:number;
  private readonly formatter:Intl.DateTimeFormat;

  constructor(readonly key:string,readonly timeZone:string) {
    try {
      this.formatter=new Intl.DateTimeFormat('en-US',{calendar:'gregory',numberingSystem:'latn',timeZone,year:'numeric',month:'2-digit',day:'2-digit',
        hour:'2-digit',minute:'2-digit',second:'2-digit',hourCycle:'h23'});
      const utc=Date.parse(`${key}T00:00:00Z`);
      // Locate the first appearance of this date before binary-searching
      // its boundary. A time-zone rollback near midnight can make calendar
      // dates briefly go backwards across the wider search window.
      let low=utc-129_600_000,high=low;
      while(high<=utc+129_600_000&&this.keyAt(high)!==key) {low=high;high+=1_800_000;}
      if(high>utc+129_600_000) throw new Error();
      while (low<high) {
        const next=Math.floor((low+high)/2);
        if (this.keyAt(next)!==key) low=next+1; else high=next;
      }
      if (this.keyAt(low)!==key) throw new Error();
      this.start=low;
      this.weekdayBit=1<<((new Date(utc).getUTCDay()+6)%7);
    } catch { throw new HostedJournalError('invalid_input','Invalid local planner date or time zone.'); }
  }
  keyAt(timestamp:number) {
    const parts=this.formatter.formatToParts(timestamp);
    const get=(type:string)=>parts.find(part=>part.type===type)?.value??'';
    return `${get('year').padStart(4,'0')}-${get('month')}-${get('day')}`;
  }
  contains(date:string) { return this.keyAt(Date.parse(date))===this.key; }
  secondsAt(timestamp:number) {
    const parts=this.formatter.formatToParts(timestamp);
    const get=(type:string)=>Number(parts.find(part=>part.type===type)?.value);
    return get('hour')*3600+get('minute')*60+get('second');
  }
  /** Native copy-day uses the wall-clock hour/minute/second. On an ambiguous
   * clock time select its first occurrence; for a missing clock time use the
   * first valid time after the gap. */
  atClock(seconds:number) {
    const utc=Date.parse(this.key+'T00:00:00Z');
    const nextKey=new Date(utc+86_400_000).toISOString().slice(0,10);
    let end:number;
    try { end=new PlannerDay(nextKey,this.timeZone).start; }
    catch { end=new PlannerDay(new Date(utc+172_800_000).toISOString().slice(0,10),this.timeZone).start; }
    const wall=Date.parse(this.key+'T00:00:00Z')+seconds*1000;
    const candidates:number[]=[];
    for(let sample=this.start;sample<end;sample+=3_600_000) {
      const local=Date.parse(this.keyAt(sample)+'T00:00:00Z')+this.secondsAt(sample)*1000;
      const match=wall-(local-sample);
      if(this.keyAt(match)===this.key&&this.secondsAt(match)===seconds) candidates.push(match);
    }
    if(candidates.length) return new Date(Math.min(...candidates)).toISOString();
    let low=this.start,high=end;
    while(low<high) {
      const probe=Math.floor((low+high)/2);
      if(this.keyAt(probe)<this.key||(this.keyAt(probe)===this.key&&this.secondsAt(probe)<seconds)) low=probe+1;else high=probe;
    }
    return new Date(low<end?low:this.start).toISOString();
  }
  applies(template:Payload<'scheduleTemplate'>) {
    return !template.archivedAt && (template.weekdayMask===0 || (template.weekdayMask&this.weekdayBit)!==0);
  }
  get isoStart() { return new Date(this.start).toISOString(); }
}

async function deterministicID(domain:string,parts:string[]) {
  const digest=await sha256(canonicalJson([domain,...parts]));
  return `${digest.slice(0,8)}-${digest.slice(8,12)}-5${digest.slice(13,16)}-a${digest.slice(17,20)}-${digest.slice(20,32)}`;
}

function unique<K extends AnchorKind>(rows:Value<K>[]) {
  if(rows.length>1) protectedRecord();
  return rows[0]??null;
}

export class AnchorHostedPlannerDay {
  constructor(private readonly store:HostedStore<AnchorKind>) {}

  private async *scan<K extends AnchorKind>(owner:Owner,kind:K) {
    let after={kind:'',id:''};
    for (;;) {
      const page=await this.store.scanPage(owner,after,[kind]);
      if (!page.length) return;
      for (const record of page) if (record.payload!==null) yield {record,data:parsePayload({...record,kind})!};
      after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
    }
  }
  private async template(owner:Owner,id:string):Promise<Value<'scheduleTemplate'>> {
    const record=await this.store.read(owner,'scheduleTemplate',id);
    if(!record?.payload) throw new HostedJournalError('reference_missing','The habit was not found.');
    return {record,data:parsePayload({...record,kind:'scheduleTemplate'})!};
  }
  private async habitState(owner:Owner,day:PlannerDay,id:string) {
    const habit=await this.template(owner,id);
    if(!habit.data.isBehaviorHabit) protectedRecord();
    const completions:Value<'habitCompletion'>[]=[],blocks:Value<'planBlock'>[]=[];
    for await (const value of this.scan(owner,'habitCompletion'))
      if(value.data.habitID===id&&day.contains(value.data.day)) completions.push(value);
    for await (const value of this.scan(owner,'planBlock'))
      if(value.data.templateID===id&&day.contains(value.data.templateOccurrenceDay??value.data.plannedStart)) blocks.push(value);
    const completion=unique(completions),placed=unique(blocks);
    const completionID=completion?.record.id??await deterministicID('habit-completion',[id,day.isoStart]);
    const prior=completion?.record??await this.store.read(owner,'habitCompletion',completionID);
    if(!completion&&prior?.payload!=null) conflict();
    const version=await sha256(canonicalJson([day.key,day.timeZone,habit.record.version,prior?.version??null,placed?.record.version??null]));
    return {habit,completion,placed,completionID,prior,version};
  }
  private async confirmationState(owner:Owner,day:PlannerDay) {
    const confirmations:Value<'dayPlanConfirmation'>[]=[],baseline:string[][]=[];
    for await (const value of this.scan(owner,'dayPlanConfirmation')) if(day.contains(value.data.day)) confirmations.push(value);
    for await (const value of this.scan(owner,'scheduleTemplate'))
      if(!value.data.archivedAt&&!value.data.isBehaviorHabit) baseline.push([value.record.id,value.record.version]);
    baseline.sort((a,b)=>a[0]!.localeCompare(b[0]!));
    const confirmation=unique(confirmations),baselineHash=await sha256(canonicalJson(baseline));
    const confirmationID=confirmation?.record.id??await deterministicID('day-confirmation',[day.isoStart]);
    const prior=confirmation?.record??await this.store.read(owner,'dayPlanConfirmation',confirmationID);
    if(!confirmation&&prior?.payload!=null) conflict();
    const version=await sha256(canonicalJson([day.key,day.timeZone,prior?.version??null,baselineHash]));
    return {confirmation,baselineHash,confirmationID,prior,version};
  }
  async read(owner:Owner,input:z.infer<typeof plannerDayRead>) {
    const day=new PlannerDay(input.day,input.timeZone);
    if(input.habitID) {
      const value=await this.habitState(owner,day,input.habitID);
      return {kind:'habit' as const,day:input.day,timeZone:input.timeZone,habit:value.habit.record,
        completion:value.completion?.record??null,placedBlock:value.placed?.record??null,version:value.version,sequence:owner.sequence};
    }
    const value=await this.confirmationState(owner,day);
    return {kind:'confirmation' as const,day:input.day,timeZone:input.timeZone,confirmation:value.confirmation?.record??null,
      baselineHash:value.baselineHash,version:value.version,sequence:owner.sequence};
  }

  private write<K extends AnchorKind>(kind:K,id:string,data:Payload<K>,prior:Row|null,now:number) {
    const record={kind,id,payload:JSON.stringify(data)};
    anchorPolicy.validate(record);
    return newRecord(record,prior,now);
  }
  private block(template:Value<'scheduleTemplate'>,day:PlannerDay,start:string,seconds:number,override:boolean,now:number):Payload<'planBlock'> {
    const timestamp=new Date(now).toISOString();
    return {title:template.data.title,plannedStart:start,plannedSeconds:seconds,kindRaw:template.data.kindRaw,
      flexibilityRaw:override?'flexible':template.data.flexibilityRaw,stateRaw:'planned',createdAt:timestamp,updatedAt:timestamp,
      projectID:template.data.projectID,templateID:template.record.id,templateOccurrenceDay:day.isoStart,isTemplateOverride:override,
      sessionID:null,actualStartedAt:null,actualEndedAt:null,isUnplannedTimeLog:false,integrationProtection:'none',privateDeletionProtected:false};
  }
  private async exclusion(owner:Owner,templateID:string,day:PlannerDay) {
    return this.store.read(owner,'routineOccurrenceExclusion',`${templateID}/${day.key}`);
  }
  private async deleteOccurrence(owner:Owner,day:PlannerDay,input:Extract<Action,{action:'delete_schedule_occurrence'}>,now:number,allowPrivatePreservation:boolean) {
    const prior=await this.store.read(owner,'planBlock',input.id);
    if(prior?.version!==input.expectedVersion||prior.payload===null)conflict();
    const block=parsePayload({...prior,kind:'planBlock'})!;
    if(!day.contains(block.templateOccurrenceDay??block.plannedStart)||block.stateRaw==='inProgress'||block.isUnplannedTimeLog||
      block.integrationProtection!=='none'||(block.privateDeletionProtected!==false&&!(allowPrivatePreservation&&input.preservePrivate===true))) protectedRecord();
    const timer=await this.store.read(owner,'timerState','active');
    if(!timer?.payload||parsePayload({...timer,kind:'timerState'})!.planBlockID===input.id)protectedRecord();
    let session:Payload<'focusSession'>|null=null;
    if(block.sessionID) {
      const row=await this.store.read(owner,'focusSession',block.sessionID);
      if(!row?.payload)protectedRecord();
      session=parsePayload({...row,kind:'focusSession'})!;
      if(session.stateRaw!=='finished')protectedRecord();
      for await(const other of this.scan(owner,'planBlock')) {
        if(other.record.id!==input.id&&other.data.sessionID===block.sessionID)protectedRecord();
      }
      for await(const other of this.scan(owner,'actualEntry')) {
        if(other.record.id!==input.id&&other.data.sourceSessionID===block.sessionID)protectedRecord();
      }
    }
    // A scheduled row is independent of completed timer, actual-entry and
    // divergence history. Keep those records and remember its removal for
    // future projection/materialization and blocker suppression.
    const writes:RecordWrite<AnchorKind>[]=[newRecord({kind:'planBlock',id:input.id,payload:null},prior,now)];
    if(block.templateID) {
      const marker=await this.exclusion(owner,block.templateID,day);
      if((marker?.version??null)!==input.expectedExclusionVersion)conflict();
      const before=marker?parsePayload({...marker,kind:'routineOccurrenceExclusion'}):null;
      const removedBlockIDs=[...new Set([...(before?.removedBlockIDs??[]),input.id])].sort();
      writes.push(this.write('routineOccurrenceExclusion',`${block.templateID}/${day.key}`,{templateID:block.templateID,day:day.key,removedBlockIDs},marker,now));
    } else {
      const marker=await this.store.read(owner,'planRemoval',input.id);
      if((marker?.version??null)!==input.expectedExclusionVersion)conflict();
      writes.push(this.write('planRemoval',input.id,{blockID:input.id},marker,now));
    }
    const saved=await this.store.read(owner,'actualEntry',input.id);
    const existing=saved?.payload?parsePayload({...saved,kind:'actualEntry'})!:null;
    if(existing?.sourcePlanID&&existing.sourcePlanID!==input.id)protectedRecord();
    if(existing?.sourceSessionID&&existing.sourceSessionID!==block.sessionID)protectedRecord();
    const start=session?.startedAt??block.actualStartedAt,end=session?.endedAt??block.actualEndedAt;
    // Preserve the same interval that Review used before removal, including
    // a saved edit that superseded a linked focus session.
    if(existing||(start&&end&&Date.parse(end)>Date.parse(start))) {
      const goal=session?.goalID?await this.store.read(owner,'goal',session.goalID):null;
      const title=session?(session.intent||(goal?.payload?parsePayload({...goal,kind:'goal'})!.title:'')||'Focus session'):block.title;
      const history:Payload<'actualEntry'>={
        title:existing?.title??title,start:existing?.start??start!,end:existing?.end??end!,
        sourcePlanID:input.id,...(block.sessionID?{sourceSessionID:block.sessionID}:{}),
        privateDeletionProtected:block.privateDeletionProtected!==false||(existing!==null&&existing.privateDeletionProtected!==false),
      };
      writes.push(this.write('actualEntry',input.id,history,saved,now));
    }
    return writes;
  }
  async plan(owner:Owner,input:Exclude<Action,{action:'materialize_day'}>,now:number,allowPrivatePreservation:boolean):Promise<RecordWrite<AnchorKind>[]> {
    const day=new PlannerDay(input.day,input.timeZone),at=new Date(now).toISOString();
    if(input.action==='delete_schedule_occurrence')return this.deleteOccurrence(owner,day,input,now,allowPrivatePreservation);
    if(input.action==='copy_day') return this.copy(owner,day,input,now);
    if(input.action==='save_schedule_template'||input.action==='archive_schedule_template'||input.action==='reconcile_schedule_template') {
      return this.changeTemplate(owner,day,input,now,allowPrivatePreservation);
    }
    if(input.action==='record_day_confirmation') {
      const state=await this.confirmationState(owner,day);
      if(state.version!==input.expectedVersion) conflict();
      return [this.write('dayPlanConfirmation',state.confirmationID,{day:state.confirmation?.data.day??day.isoStart,decisionRaw:input.decision,baselineHash:state.baselineHash,
        confirmedAt:input.decision==='later'?null:at,deferredAt:input.decision==='later'?at:null,updatedAt:at},state.prior,now)];
    }
    const state=await this.habitState(owner,day,input.habitID);
    if(state.version!==input.expectedVersion) conflict();
    if(!day.applies(state.habit.data)||state.habit.data.graduatedAt) protectedRecord();
    if(input.action==='place_habit') {
      if(!day.contains(input.plannedStart)) protectedRecord();
      if(state.placed) return [];
      if(await this.store.read(owner,'planBlock',input.id)||await isRemovedPlanID(owner,this.store,input.id)) conflict();
      return [this.write('planBlock',input.id,this.block(state.habit,day,input.plannedStart,input.plannedSeconds,true,now),null,now)];
    }
    if(day.key>day.keyAt(now)) protectedRecord();
    return [this.write('habitCompletion',state.completionID,{habitID:input.habitID,day:state.completion?.data.day??day.isoStart,isCompleted:input.checked,
      completedAt:input.checked?at:null,createdAt:state.completion?.data.createdAt??at,updatedAt:at},state.prior,now)];
  }
  private async changeTemplate(owner:Owner,day:PlannerDay,input:Extract<Action,{action:'save_schedule_template'|'archive_schedule_template'|'reconcile_schedule_template'}>,now:number,allowPrivatePreservation:boolean) {
    if(day.key<day.keyAt(now)) protectedRecord();
    const prior=await this.store.read(owner,'scheduleTemplate',input.id);
    if((prior?.version??null)!==input.expectedVersion||prior?.payload===null) conflict();
    const current=prior?parsePayload({...prior,kind:'scheduleTemplate'}):null;
    const timestamp=new Date(now).toISOString();
    let next:Payload<'scheduleTemplate'>;
    if(input.action==='save_schedule_template') {
      if(current&&(current.archivedAt||current.isBehaviorHabit!==input.isBehaviorHabit||current.graduatedAt)) protectedRecord();
      if(input.projectID) {
        const project=await this.store.read(owner,'project',input.projectID);
        if(!project?.payload||parsePayload({...project,kind:'project'})!.archivedAt) protectedRecord();
      }
      next={title:input.title,projectID:input.projectID,createdAt:current?.createdAt??timestamp,updatedAt:timestamp,archivedAt:null,
        startMinutesFromMidnight:input.startMinutesFromMidnight,plannedSeconds:input.plannedSeconds,weekdayMask:input.weekdayMask,
        kindRaw:input.kindRaw,flexibilityRaw:input.flexibilityRaw,isBehaviorHabit:input.isBehaviorHabit,
        habitUsesSuggestedTime:input.habitUsesSuggestedTime,habitVersion:current?.habitVersion??1,graduatedAt:null,
        habitLevelStartedAt:current?.habitLevelStartedAt??(input.isBehaviorHabit?timestamp:null),lastProgressPromptedAt:current?.lastProgressPromptedAt??null};
    } else {
      if(!current||!prior) protectedRecord();
      if(input.action==='archive_schedule_template'&&current.archivedAt) protectedRecord();
      next=input.action==='archive_schedule_template'?{...current,archivedAt:timestamp,updatedAt:timestamp}:current;
    }
    const writes:RecordWrite<AnchorKind>[]=[];
    const templateWrite=input.action==='reconcile_schedule_template'?null:this.write('scheduleTemplate',input.id,next,prior,now);
    if(templateWrite) writes.push(templateWrite);
    const template:Value<'scheduleTemplate'>={record:templateWrite?.record??prior!,data:next};
    // Habits are explicit placements; changes to their suggestion do not
    // rewrite the history of where the owner chose to place them.
    if(next.isBehaviorHabit) return writes;
    let occupied=false;
    for await(const value of this.scan(owner,'planBlock')) {
      const block=value.data,occurrence=block.templateOccurrenceDay??block.plannedStart;
      if(block.templateID!==input.id) continue;
      if(day.contains(occurrence)) occupied=true;
      if(Date.parse(occurrence)<day.start||block.stateRaw!=='planned'||block.isTemplateOverride) continue;
      if(block.sessionID||block.actualStartedAt||block.actualEndedAt||block.isUnplannedTimeLog||block.integrationProtection!=='none') protectedRecord();
      const occurrenceDay=new PlannerDay(day.keyAt(Date.parse(occurrence)),day.timeZone);
      if((await this.exclusion(owner,input.id,occurrenceDay))?.payload!=null)protectedRecord();
      if(!occurrenceDay.applies(next)) {
        if(block.privateDeletionProtected!==false&&!(allowPrivatePreservation&&input.preservePrivate===true)) protectedRecord();
        writes.push(newRecord({kind:'planBlock',id:value.record.id,payload:null},value.record,now));
      } else {
        const updated={...block,title:next.title,projectID:next.projectID,kindRaw:next.kindRaw,flexibilityRaw:next.flexibilityRaw,
          plannedStart:new Date(occurrenceDay.start+next.startMinutesFromMidnight*60_000).toISOString(),plannedSeconds:next.plannedSeconds,updatedAt:timestamp};
        if(canonicalJson({...updated,updatedAt:block.updatedAt})!==canonicalJson(block)) writes.push(this.write('planBlock',value.record.id,updated,value.record,now));
      }
    }
    if(!prior&&!occupied&&day.applies(next)&&(await this.exclusion(owner,input.id,day))?.payload==null) {
      const id=await this.occurrenceID(template,day);
      if(!await this.store.read(owner,'planBlock',id)&&!await isRemovedPlanID(owner,this.store,id)) {
        const start=new Date(day.start+next.startMinutesFromMidnight*60_000).toISOString();
        writes.push(this.write('planBlock',id,this.block(template,day,start,next.plannedSeconds,false,now),null,now));
      }
    }
    if(writes.length>MAX_BATCH_RECORDS) throw new HostedJournalError('too_many_records','Too many future occurrences for one atomic template edit.');
    return writes;
  }
  private async copy(owner:Owner,source:PlannerDay,input:Extract<Action,{action:'copy_day'}>,now:number) {
    const target=new PlannerDay(input.targetDay,input.timeZone),timestamp=new Date(now).toISOString();
    if(source.key===target.key) return [];
    const selected=input.ids?new Set(input.ids):null,writes:RecordWrite<AnchorKind>[]=[];
    for await(const value of this.scan(owner,'planBlock')) {
      const block=value.data;
      if(block.isUnplannedTimeLog||!source.contains(block.plannedStart)||(selected&&!selected.has(value.record.id))) continue;
      const id=await deterministicID('copy-day',[input.requestId,value.record.id]);
      if(await this.store.read(owner,'planBlock',id)||await isRemovedPlanID(owner,this.store,id)) conflict();
      const plannedStart=target.atClock(source.secondsAt(Date.parse(block.plannedStart)));
      writes.push(this.write('planBlock',id,{title:block.title,projectID:block.projectID,kindRaw:block.kindRaw,flexibilityRaw:block.flexibilityRaw,
        plannedStart,plannedSeconds:block.plannedSeconds,stateRaw:'planned',createdAt:timestamp,updatedAt:timestamp,templateID:null,
        templateOccurrenceDay:null,isTemplateOverride:false,sessionID:null,actualStartedAt:null,actualEndedAt:null,isUnplannedTimeLog:false,integrationProtection:'none',privateDeletionProtected:false},null,now));
      selected?.delete(value.record.id);
      if(writes.length>MAX_BATCH_RECORDS) throw new HostedJournalError('too_many_records','Select at most 20 source blocks for one atomic copy.');
    }
    if(selected?.size) throw new HostedJournalError('reference_missing','A selected source plan block is missing.');
    return writes;
  }
  private occurrenceID(template:Value<'scheduleTemplate'>,day:PlannerDay) {
    return deterministicID('schedule-occurrence',[template.record.id,template.record.version,day.isoStart]);
  }
  async materialize(owner:Owner,input:Extract<Action,{action:'materialize_day'}>,now:number) {
    const day=new PlannerDay(input.day,input.timeZone);
    const occupied=new Set<string>(),writes:RecordWrite<AnchorKind>[]=[];
    for await (const value of this.scan(owner,'planBlock'))
      if(value.data.templateID&&day.contains(value.data.templateOccurrenceDay??value.data.plannedStart)) occupied.add(value.data.templateID);
    for await (const template of this.scan(owner,'scheduleTemplate')) {
      if(template.data.isBehaviorHabit||!day.applies(template.data)||occupied.has(template.record.id)) continue;
      if((await this.exclusion(owner,template.record.id,day))?.payload!=null)continue;
      const id=await this.occurrenceID(template,day);
      // An existing tombstone represents an owner deletion. Preserve it even
      // if every device later opens the same day and requests materialization.
      if(await this.store.read(owner,'planBlock',id)||await isRemovedPlanID(owner,this.store,id)) continue;
      if(writes.length===MAX_BATCH_RECORDS) return {writes,hasMore:true};
      const start=new Date(day.start+template.data.startMinutesFromMidnight*60_000).toISOString();
      writes.push(this.write('planBlock',id,this.block(template,day,start,template.data.plannedSeconds,false,now),null,now));
    }
    return {writes,hasMore:false};
  }
}
