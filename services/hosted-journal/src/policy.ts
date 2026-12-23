import { z } from 'zod';
import {
  HostedJournalError, type JournalRecordPolicy, type NativeRecord, type HostedRecord,
  type HostedStore, type Owner, type JournalGraphValidation,
} from 'significant-hobbies-hub/hosted-journal';
import { quarterSchemas, quarterKey, quarterIdentity, normalizedGoalName, quarterUUID, type QuarterKind } from './quarter-policy';

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const date = z.iso.datetime({ offset: true });
const nullableDate = date.nullable();
const day = z.iso.date();
const text = z.string().max(10_000);
const title = text.refine(value => value.trim().length > 0);
const nonnegative = z.number().nonnegative();
const nonnegativeInt = z.number().int().safe().nonnegative();
const kind = z.enum(['focus', 'routine', 'commitment', 'rest', 'enjoyment']);
const flexibility = z.enum(['fixed', 'flexible', 'optional']);
const blockState = z.enum(['planned', 'inProgress', 'completed', 'skipped', 'moved']);
const tags = z.array(uuid).max(500);
const distractionKind = z.enum(['message','notification','person','meeting','email','wanderingThought','rabbitHole','socialFeed','entertainment','otherWork','chore','bodily','environment','other']);
const style = { createdAt: date, archivedAt: nullableDate, tintIndex: z.number().int().min(0).max(15) };
const timed = { start: date, end: date };
export const TIMER_ID = 'active';

/** Exact hosted-safe projections. Private fields never enter the product
 * ledger, even if a native caller accidentally supplies a whole SwiftData row. */
export const schemas = {
  savedTag: z.strictObject({ name: title, ...style }),
  project: z.strictObject({ name: title, ...style, symbolName: text }),
  goal: z.strictObject({ title, ...style, symbolName: text, themeRaw: z.enum(['building','writing','learning','planning','communication','admin','creative','other']).nullable() }),
  planBlock: z.strictObject({ title, plannedStart: date, plannedSeconds: nonnegativeInt.min(60), kindRaw: kind,
    flexibilityRaw: flexibility, stateRaw: blockState, createdAt: date, updatedAt: date,
    projectID: uuid.nullable(), templateID: uuid.nullable(), templateOccurrenceDay: nullableDate, isTemplateOverride: z.boolean(),
    sessionID: uuid.nullable(), actualStartedAt: nullableDate, actualEndedAt: nullableDate, isUnplannedTimeLog: z.boolean(),
    integrationProtection: z.enum(['none','calendar','reminder','both']), privateDeletionProtected: z.boolean().optional() }),
  scheduleTemplate: z.strictObject({ title, projectID: uuid.nullable(), createdAt: date, updatedAt: date, archivedAt: nullableDate,
    startMinutesFromMidnight: z.number().int().min(0).max(1439), plannedSeconds: nonnegativeInt.min(60),
    weekdayMask: z.number().int().min(0).max(127), kindRaw: kind, flexibilityRaw: flexibility, isBehaviorHabit: z.boolean(),
    habitUsesSuggestedTime: z.boolean(), habitVersion: nonnegativeInt.min(1), graduatedAt: nullableDate,
    habitLevelStartedAt: nullableDate, lastProgressPromptedAt: nullableDate }),
  focusSession: z.strictObject({ startedAt: date, endedAt: nullableDate, plannedSeconds: nonnegativeInt, bankedSeconds: nonnegative,
    runningSince: nullableDate, stateRaw: z.enum(['running','paused','finished']), endReasonRaw: z.enum(['completed','endedEarly','abandoned']).nullable(),
    pausedAt: nullableDate, intent: text, computerActiveSeconds: nonnegative, computerAwaySeconds: nonnegative,
    goalID: uuid.nullable(), projectID: uuid.nullable(), tagIDStrings: tags }),
  distraction: z.strictObject({ capturedAt: date, kindRaw: distractionKind.nullable(), kindConfidence: z.number().min(0).max(1),
    kindIsUserSet: z.boolean(), offsetSeconds: nonnegative, didReturnToFocus: z.boolean(), handledAt: nullableDate,
    sessionID: uuid.nullable(), tagIDStrings: tags }),
  habitCompletion: z.strictObject({ habitID: uuid, day: date, isCompleted: z.boolean(), completedAt: nullableDate, createdAt: date, updatedAt: date }),
  dayPlanConfirmation: z.strictObject({ day: date, decisionRaw: z.enum(['usual','adjusted','later']), baselineHash: z.string().regex(/^[0-9a-f]{64}$/u),
    confirmedAt: nullableDate, deferredAt: nullableDate, updatedAt: date }),
  preferences: z.strictObject({ appearanceRaw: z.enum(['system','light','dark']), timetableStartHour: z.number().int().min(0).max(23),
    timetableEndHour: z.number().int().min(1).max(24), timetableShowsLivedTrace: z.boolean(), timetableDimsFinished: z.boolean(), updatedAt: date }),
  plannerPreference: z.strictObject({ value: z.number().finite() }),
  machineActivityDay: z.strictObject({ day: date, activeSeconds: nonnegative, trackedSeconds: nonnegative, createdAt: date }),
  divergenceEvent: z.strictObject({ blockID: uuid, sessionID: uuid.nullable(), distractionID: uuid.nullable(), occurredAt: date,
    kindRaw: z.enum(['estimateOverrun','deliberateReplan','internalPull','externalInterruption','humanNeed','unknown']),
    evidenceRaw: z.enum(['userConfirmed','capturedInterruption','sessionTiming','scheduleChange','unknown']), userConfirmed: z.boolean() }),
  threeThing: z.strictObject({ day, slot: z.number().int().min(0).max(2), thingID: uuid, title, isDone: z.boolean() }),
  checklistItem: z.strictObject({ title, kind: z.enum(['checkbox','number']), rank: nonnegativeInt, archived: z.boolean() }),
  checklistCheck: z.strictObject({ itemID: uuid, day, checked: z.boolean() }),
  checklistNumber: z.strictObject({ itemID: uuid, day, value: z.number().finite() }),
  actualEntry: z.strictObject({ title, ...timed, sourcePlanID: uuid.nullable(), sourceSessionID: quarterUUID.optional(), privateDeletionProtected: z.boolean().optional() }),
  plannerCheckIn: z.strictObject({ title, plannedStart: date, outcome: z.enum(['Successful','Unsuccessful','Blocked']) }),
  timerState: z.strictObject({ activeSessionID: uuid.nullable(), planBlockID: uuid.nullable(), capturePending: z.boolean() }),
  ...quarterSchemas,
} as const;
export type AnchorKind = keyof typeof schemas;
export const kinds = Object.keys(schemas) as AnchorKind[];
export type Payload<K extends AnchorKind> = z.infer<(typeof schemas)[K]>;
export type AnchorRecord = HostedRecord<AnchorKind>;

function invalid(): never {
  throw new HostedJournalError('invalid_record', 'The record does not match an approved Anchor journal projection.');
}

/** JSON.parse discards repeated keys. The raw record is encrypted and used
 * in the native manifest, so reject that ambiguity before any persistence.
 * Syntax is checked by JSON.parse first; this scan also detects escaped key
 * spellings that decode to the same string. */
function uniqueObjectKeys(raw:string) {
  const stack:(Set<string>|null)[]=[];
  for(let i=0;i<raw.length;i++) {
    const char=raw[i];
    if(char==='{')stack.push(new Set());
    else if(char==='[')stack.push(null);
    else if(char==='}'||char===']')stack.pop();
    else if(char==='"') {
      const start=i;
      while(++i<raw.length){if(raw[i]==='\\')i++;else if(raw[i]==='"')break;}
      let next=i+1;while(/\s/u.test(raw[next]??''))next++;
      if(raw[next]!==':')continue;
      const keys=stack.at(-1),key=JSON.parse(raw.slice(start,i+1)) as string;
      if(!keys||keys.has(key))return false;
      keys.add(key);
    }
  }
  return true;
}

function canonicalKey(kind: AnchorKind, id: string) {
  if (Object.hasOwn(quarterSchemas,kind)) return quarterKey(kind as QuarterKind,id);
  if (kind === 'timerState') return id === TIMER_ID;
  if (kind === 'plannerPreference') return ['timetableHourHeight','timetableGridMinutes','plannerReminderLeadMinutes'].includes(id);
  if (kind === 'threeThing') {
    const [dateKey, slot, extra] = id.split('/');
    return extra === undefined && day.safeParse(dateKey).success && ['0','1','2'].includes(slot ?? '');
  }
  if (kind === 'checklistCheck' || kind === 'checklistNumber') {
    const [item, dateKey, extra] = id.split('/');
    return extra === undefined && uuid.safeParse(item).success && day.safeParse(dateKey).success;
  }
  return uuid.safeParse(id).success;
}

export function parsePayload<K extends AnchorKind>(record: {kind: K; id: string; payload: string | null}): Payload<K> | null {
  if (!Object.hasOwn(schemas, record.kind) || !canonicalKey(record.kind, record.id)) invalid();
  if (record.payload === null) return null;
  let raw: unknown;
  try { raw = JSON.parse(record.payload); } catch { invalid(); }
  if(!uniqueObjectKeys(record.payload))invalid();
  const parsed = schemas[record.kind].safeParse(raw);
  if (!parsed.success) invalid();
  const data = parsed.data as Payload<K>;
  validateIdentity(record, data);
  return data;
}

function validateIdentity(record: NativeRecord<AnchorKind>, data: Payload<AnchorKind>) {
  if (Object.hasOwn(quarterSchemas,record.kind)&&!quarterIdentity(record.kind as QuarterKind,record.id,data)) invalid();
  switch (record.kind) {
    case 'threeThing': {
      const value = data as Payload<'threeThing'>;
      if (record.id !== `${value.day}/${value.slot}`) invalid();
      break;
    }
    case 'checklistCheck': case 'checklistNumber': {
      const value = data as Payload<'checklistCheck'> | Payload<'checklistNumber'>;
      if (record.id !== `${value.itemID}/${value.day}`) invalid();
      break;
    }
    case 'actualEntry': {
      const value = data as Payload<'actualEntry'>;
      if (Date.parse(value.end) <= Date.parse(value.start) || (value.sourceSessionID && value.sourcePlanID !== record.id)) invalid();
      break;
    }
    case 'focusSession': {
      const value = data as Payload<'focusSession'>;
      if ((value.stateRaw === 'running') !== (value.runningSince !== null) ||
          (value.stateRaw === 'finished') !== (value.endedAt !== null)) invalid();
      break;
    }
    case 'timerState': {
      const value = data as Payload<'timerState'>;
      if (value.activeSessionID === null && (value.capturePending || value.planBlockID !== null)) invalid();
      break;
    }
  }
}

export const anchorPolicy: JournalRecordPolicy<AnchorKind> = {
  validate(record) { parsePayload(record); },
  requiredRecords: [{kind: 'timerState', id: TIMER_ID}],
  canDelete(kind) { return !["timerState", "focusSession", "distraction", "savedTag", "project", "goal", "scheduleTemplate", "checklistItem", "planRemoval", "routineOccurrenceExclusion"].includes(kind); },
};

async function live<K extends AnchorKind>(owner: Owner, store: HostedStore<AnchorKind>, kind: K, id: string) {
  const row = await store.read(owner, kind, id);
  if (!row || row.payload === null) return null;
  return {record: row, data: parsePayload({...row, kind})!};
}

function protectedLink():never {
  throw new HostedJournalError('protected_record','A recorded time entry cannot silently change its source session.');
}

export async function isRemovedPlanID(owner:Owner,store:HostedStore<AnchorKind>,id:string) {
  if((await store.read(owner,'planRemoval',id))?.payload!=null)return true;
  let after={kind:'',id:''};
  for(;;) {
    const page=await store.scanPage(owner,after,['routineOccurrenceExclusion']);
    if(!page.length)return false;
    for(const row of page)if(row.payload!==null&&parsePayload({...row,kind:'routineOccurrenceExclusion'})!.removedBlockIDs.includes(id))return true;
    after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
  }
}

export async function assertNewQuarterItem(owner:Owner,store:HostedStore<AnchorKind>,id:string) {
  if(await live(owner,store,'checklistItem',id)||await store.read(owner,'quarterGoalAssignment',id))invalid();
  let after={kind:'',id:''};
  for(;;) {
    const page=await store.scanPage(owner,after,['threeThing']);
    if(!page.length)return;
    for(const row of page)if(row.payload!==null&&parsePayload({...row,kind:'threeThing'})!.thingID===id)invalid();
    after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
  }
}

export async function assertUnambiguousSessionLink(owner:Owner,store:HostedStore<AnchorKind>,blockID:string,sessionID:string) {
  let after={kind:'',id:''};
  for(;;) {
    const page=await store.scanPage(owner,after,['planBlock','actualEntry']);
    if(!page.length)return;
    for(const row of page) {
      if(row.id===blockID||row.payload===null)continue;
      const matched=row.kind==='planBlock'?parsePayload({...row,kind:'planBlock'})!.sessionID===sessionID:
        parsePayload({...row,kind:'actualEntry'})!.sourceSessionID===sessionID;
      if(matched)protectedLink();
    }
    after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
  }
}

/** The generic replica outbox must not introduce two separately identified
 * records for the same normalized day or materialized template occurrence. */
function logicalIdentity(record:NativeRecord<AnchorKind>):string|null {
  if(record.payload===null) return null;
  if(record.kind==='threeThing') return 'quarterItem/'+parsePayload({...record,kind:'threeThing'})!.thingID;
  if(record.kind==='checklistItem') return 'quarterItem/'+record.id;
  if(record.kind==='actualEntry') {
    const session=parsePayload({...record,kind:'actualEntry'})!.sourceSessionID;
    if(session)return 'actualSession/'+session;
  }
  if(record.kind==='habitCompletion') {
    const value=parsePayload({...record,kind:'habitCompletion'})!;
    return `habitCompletion/${value.habitID}/${Date.parse(value.day)}`;
  }
  if(record.kind==='dayPlanConfirmation') {
    const value=parsePayload({...record,kind:'dayPlanConfirmation'})!;
    return `dayPlanConfirmation/${Date.parse(value.day)}`;
  }
  if(record.kind==='planBlock') {
    const value=parsePayload({...record,kind:'planBlock'})!;
    if(value.templateID) return `planBlock/${value.templateID}/${Date.parse(value.templateOccurrenceDay??value.plannedStart)}`;
  }
  return null;
}

function privateProtectionDowngraded(previous:boolean|undefined,next:boolean|undefined) {
  return previous===true?next!==true:previous===undefined&&next===false;
}

async function validateLogicalIdentities(owner:Owner,store:HostedStore<AnchorKind>,records:readonly NativeRecord<AnchorKind>[]) {
  const identities=new Set<string>(),changed=new Set(records.map(record=>`${record.kind}/${record.id}`));
  const relevant=new Set<AnchorKind>();
  for(const record of records) {
    const key=logicalIdentity(record);
    if(!key) continue;
    if(identities.has(key)) throw new HostedJournalError('conflict','A planner day record already exists. Refresh before retrying.');
    identities.add(key);relevant.add(record.kind);
    if(record.kind==='threeThing'||record.kind==='checklistItem') {
      relevant.add('threeThing');relevant.add('checklistItem');
      const current=await store.read(owner,record.kind,record.id);
      if((!current||logicalIdentity(current)!==key)&&await store.read(owner,'quarterGoalAssignment',key.slice('quarterItem/'.length))) {
        throw new HostedJournalError('conflict','The planner item identity has already been used.');
      }
    }
  }
  if(!relevant.size) return;
  let after={kind:'',id:''};
  for(;;) {
    const page=await store.scanPage(owner,after,[...relevant]);
    if(!page.length) return;
    for(const row of page) {
      if(changed.has(`${row.kind}/${row.id}`)) continue;
      const key=logicalIdentity(row);
      if(key&&identities.has(key)) throw new HostedJournalError('conflict','A planner day record already exists. Refresh before retrying.');
    }
    after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
  }
}

/** A source snapshot must have no active native timer at cutover. A generic
 * native-replica mutation cannot create a competing active logical timer or
 * change immutable timer facts. Semantic hosted timer commands own those. */
export const anchorGraph: JournalGraphValidation<AnchorKind> = {
  async snapshot(owner, store) {
    const timer = await live(owner, store, 'timerState', TIMER_ID);
    if (!timer || timer.data.activeSessionID !== null || timer.data.planBlockID !== null || timer.data.capturePending) invalid();
    let after = {kind: '', id: ''};
    const liveKeys = new Set<string>();
    const checklistKinds = new Map<string, string>();
    const threeThingIDs = new Set<string>();
    const quarterGoals = new Map<string,string>();
    const quarterGoalNames = new Set<string>();
    const quarterAssignments:Payload<'quarterGoalAssignment'>[] = [];
    const removedPlanIDs = new Set<string>();
    const planSessions = new Map<string,string>();
    const actualSessions = new Map<string,string>();
    const requiredEdges: [AnchorKind, string][] = [];
    const readings: {itemID:string; kind:string}[] = [];
    do {
      const page = await store.scanPage(owner, after, kinds);
      if (!page.length) break;
      for (const row of page) {
        if (row.payload === null) {
          if (!anchorPolicy.canDelete(row.kind)) invalid();
          continue;
        }
        liveKeys.add(`${row.kind}/${row.id}`);
        switch (row.kind) {
          case 'focusSession':
            if (parsePayload({...row, kind:'focusSession'})?.stateRaw !== 'finished') invalid();
            break;
          case 'planBlock': {
            const value = parsePayload({...row, kind:'planBlock'})!;
            if (value.sessionID !== null) {
              requiredEdges.push(['focusSession', value.sessionID]);
              planSessions.set(row.id,value.sessionID);
            }
            break;
          }
          case 'actualEntry': {
            const sessionID=parsePayload({...row,kind:'actualEntry'})!.sourceSessionID;
            if(sessionID) {
              if(actualSessions.has(sessionID))invalid();
              actualSessions.set(sessionID,row.id);
              requiredEdges.push(['focusSession',sessionID]);
            }
            break;
          }
          case 'distraction': {
            const value = parsePayload({...row, kind:'distraction'})!;
            if (value.sessionID !== null) requiredEdges.push(['focusSession', value.sessionID]);
            break;
          }
          case 'checklistItem': checklistKinds.set(row.id, parsePayload({...row, kind:'checklistItem'})!.kind); break;
          case 'threeThing': {
            const value=parsePayload({...row,kind:'threeThing'})!;
            if(threeThingIDs.has(value.thingID)) invalid();
            threeThingIDs.add(value.thingID); break;
          }
          case 'quarterGoal': {
            const value=parsePayload({...row,kind:'quarterGoal'})!,name=normalizedGoalName(value.pillarID,value.name);
            if(quarterGoalNames.has(name)) invalid();
            quarterGoalNames.add(name); quarterGoals.set(value.pillarID,value.generation); break;
          }
          case 'quarterGoalAssignment': quarterAssignments.push(parsePayload({...row,kind:'quarterGoalAssignment'})!); break;
          case 'quarterActivityAttribution': {
            // Hosted record versions are assigned during migration. A native
            // classification becomes authoritative only after a signed refresh
            // against those exact versions and the current basis.
            if(parsePayload({...row,kind:'quarterActivityAttribution'})!.sourceVersion!==null) invalid();
            break;
          }
          case 'planRemoval': removedPlanIDs.add(row.id); break;
          case 'routineOccurrenceExclusion': {
            for(const id of parsePayload({...row,kind:'routineOccurrenceExclusion'})!.removedBlockIDs)removedPlanIDs.add(id);
            break;
          }
          case 'checklistCheck': case 'checklistNumber': {
            const value = parsePayload({...row, kind:row.kind})!;
            readings.push({itemID:value.itemID, kind:row.kind === 'checklistCheck' ? 'checkbox' : 'number'});
            break;
          }
        }
      }
      after = {kind: page.at(-1)!.kind, id: page.at(-1)!.id};
    } while (true);
    if (requiredEdges.some(([kind,id]) => !liveKeys.has(`${kind}/${id}`)) ||
        readings.some(reading => checklistKinds.get(reading.itemID) !== reading.kind)) invalid();
    if([...threeThingIDs].some(id=>checklistKinds.has(id)))invalid();
    for(const [sessionID,id] of actualSessions) {
      if(planSessions.get(id)!==sessionID&&!removedPlanIDs.has(id))invalid();
    }
    for(const [id,sessionID] of planSessions) {
      const actual=actualSessions.get(sessionID);
      if(actual&&actual!==id)invalid();
    }
    for(const assignment of quarterAssignments) {
      if(assignment.itemKind==='threeThing'?!threeThingIDs.has(assignment.itemID):!checklistKinds.has(assignment.itemID)) invalid();
      if(assignment.link==='goal'&&quarterGoals.get(assignment.pillarID!)!==assignment.goalGeneration) invalid();
    }
    if([...removedPlanIDs].some(id=>liveKeys.has(`planBlock/${id}`)))invalid();
  },
  async mutation(owner, store, records) {
    await validateLogicalIdentities(owner,store,records);
    const byKey = new Map(records.map(record => [`${record.kind}/${record.id}`, record]));
    const timer = await live(owner, store, 'timerState', TIMER_ID);
    if (!timer) invalid();
    for (const record of records) {
      if(Object.hasOwn(quarterSchemas,record.kind)) {
        throw new HostedJournalError('protected_record','Use the confirmed quarterly goal or planner occurrence operation.');
      }
      if (record.kind === 'timerState') throw new HostedJournalError('protected_record', 'Use the logical timer operation.');
      if(record.kind==='habitCompletion'||record.kind==='dayPlanConfirmation') {
        const prior=await live(owner,store,record.kind,record.id),next=parsePayload({...record,kind:record.kind});
        if(next&&(!prior||logicalIdentity(prior.record)!==logicalIdentity(record))) {
          throw new HostedJournalError('protected_record','Use the confirmed planner-day operation to create or move day records.');
        }
      }
      if(record.kind==='actualEntry') {
        const prior=await live(owner,store,'actualEntry',record.id),next=parsePayload({...record,kind:'actualEntry'});
        if(prior&&next===null&&prior.data.privateDeletionProtected!==false) {
          throw new HostedJournalError('protected_record','Use the confirmed native operation to preserve private annotations.');
        }
        if(next&&prior?.data.sourceSessionID!==next.sourceSessionID) {
          if(prior?.data.sourceSessionID||!next.sourceSessionID) protectedLink();
          const plan=await live(owner,store,'planBlock',record.id);
          const session=await live(owner,store,'focusSession',next.sourceSessionID);
          if(plan?.data.sessionID!==next.sourceSessionID||session?.data.stateRaw!=='finished') protectedLink();
        }
        if(next?.sourceSessionID)await assertUnambiguousSessionLink(owner,store,record.id,next.sourceSessionID);
        if(prior&&next&&privateProtectionDowngraded(prior.data.privateDeletionProtected,next.privateDeletionProtected)) {
          throw new HostedJournalError('protected_record','Native deletion protection cannot be silently removed.');
        }
      }
      if (record.kind === 'focusSession') {
        const prior = await live(owner, store, 'focusSession', record.id);
        const next = parsePayload({...record, kind: 'focusSession'});
        if (!prior || !next || prior.data.stateRaw !== 'finished' || next.stateRaw !== 'finished') {
          throw new HostedJournalError('protected_record', 'Use the logical timer operation.');
        }
        const { intent: _intent, projectID: _project, tagIDStrings: _tags, ...before } = prior.data;
        const { intent: _newIntent, projectID: _newProject, tagIDStrings: _newTags, ...after } = next;
        if (JSON.stringify(before) !== JSON.stringify(after)) invalid();
      }
      if (record.kind === 'planBlock') {
        const prior = await live(owner, store, 'planBlock', record.id);
        const next = parsePayload({...record, kind:'planBlock'});
        const beforeCalendar=prior?.data.integrationProtection==='calendar'||prior?.data.integrationProtection==='both';
        const nextCalendar=next?.integrationProtection==='calendar'||next?.integrationProtection==='both';
        if(nextCalendar&&!beforeCalendar||beforeCalendar&&next&&prior&&(
          prior.data.title!==next.title||Date.parse(prior.data.plannedStart)!==Date.parse(next.plannedStart)||prior.data.plannedSeconds!==next.plannedSeconds)) {
          throw new HostedJournalError('protected_record','Use the confirmed native calendar publication operation.');
        }
        if(next&&await isRemovedPlanID(owner,store,record.id)) {
          throw new HostedJournalError('protected_record','A removed planner entry cannot be recreated.');
        }
        if(prior&&next===null&&(!prior.data.isUnplannedTimeLog||prior.data.templateID!==null)) {
          throw new HostedJournalError('protected_record','Use the confirmed planner occurrence operation to preserve history and exclusion.');
        }
        if(prior&&next===null&&prior.data.privateDeletionProtected!==false) {
          throw new HostedJournalError('protected_record','Use the confirmed native operation to preserve private annotations.');
        }
        if(prior&&next&&prior.data.isUnplannedTimeLog!==next.isUnplannedTimeLog) {
          throw new HostedJournalError('protected_record','A planner entry cannot change between an occurrence and an unplanned time log.');
        }
        if(next&&(prior?.data.templateID||next.templateID)&&(!prior||logicalIdentity(prior.record)!==logicalIdentity(record))) {
          throw new HostedJournalError('protected_record','Use the confirmed planner-day operation to materialize or place an occurrence.');
        }
        if(prior&&next&&privateProtectionDowngraded(prior.data.privateDeletionProtected,next.privateDeletionProtected)) {
          throw new HostedJournalError('protected_record','Native deletion protection cannot be silently removed.');
        }
        if (record.id === timer.data.planBlockID) throw new HostedJournalError('protected_record', 'The active logical timer owns this block.');
        if (prior?.data.sessionID !== (next?.sessionID ?? undefined) && (prior?.data.sessionID || next?.sessionID)) {
          throw new HostedJournalError('protected_record', 'A timer-linked block cannot be reassigned.');
        }
        if (prior?.data.sessionID && next && (prior.data.actualStartedAt !== next.actualStartedAt || prior.data.actualEndedAt !== next.actualEndedAt || prior.data.stateRaw !== next.stateRaw)) {
          throw new HostedJournalError('protected_record', 'Use the logical timer operation for timer-linked history.');
        }
        if (prior && next) {
          const before = prior.data.integrationProtection, after = next.integrationProtection;
          if ((before === 'calendar' && !['calendar','both'].includes(after)) ||
              (before === 'reminder' && !['reminder','both'].includes(after)) || (before === 'both' && after !== 'both')) {
            throw new HostedJournalError('protected_record', 'Native integration protection cannot be silently removed.');
          }
        }
        if (next === null && prior && (prior.data.sessionID !== null || prior.data.integrationProtection !== 'none')) {
          throw new HostedJournalError('protected_record', 'A linked block requires a semantic native operation.');
        }
      }
      if (record.kind === 'distraction') {
        const prior = await live(owner, store, 'distraction', record.id);
        const next = parsePayload({...record, kind:'distraction'});
        if (!prior || !next) throw new HostedJournalError('protected_record', 'Native capture requires a dedicated confirmed operation.');
        const {kindRaw: _kind, kindConfidence: _confidence, kindIsUserSet: _lock, handledAt: _handled, tagIDStrings: _tags, ...before} = prior.data;
        const {kindRaw: _newKind, kindConfidence: _newConfidence, kindIsUserSet: _newLock, handledAt: _newHandled, tagIDStrings: _newTags, ...after} = next;
        if (JSON.stringify(before) !== JSON.stringify(after) || (prior.data.kindIsUserSet && !next.kindIsUserSet)) invalid();
      }
      if (record.kind === 'checklistItem') {
        const prior = await live(owner, store, 'checklistItem', record.id);
        const next = parsePayload({...record,kind:'checklistItem'});
        if (prior && (!next || prior.data.kind !== next.kind || (prior.data.archived && !next.archived))) invalid();
      }
      if (record.kind === 'checklistCheck' || record.kind === 'checklistNumber') {
        if (record.payload === null) continue;
        const reading = parsePayload({...record, kind: record.kind})!;
        const staged = byKey.get(`checklistItem/${reading.itemID}`);
        const item = staged ? parsePayload({...staged, kind: 'checklistItem'}) : (await live(owner, store, 'checklistItem', reading.itemID))?.data;
        if (!item || item.archived || item.kind !== (record.kind === 'checklistCheck' ? 'checkbox' : 'number')) invalid();
      }
    }
  },
};
