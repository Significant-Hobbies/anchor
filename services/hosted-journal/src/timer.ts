import { z } from 'zod';
import { HostedJournalError, newRecord, validUUID, type HostedPrincipal, type HostedStore,
  type HostedRecord, type Owner, type RecordWrite, type ReplicaAuthorization } from 'significant-hobbies-hub/hosted-journal';
import { anchorPolicy, parsePayload, TIMER_ID, type AnchorKind, type Payload } from './policy';

type Session = Payload<'focusSession'>;
type Timer = Payload<'timerState'>;
type Record = HostedRecord<AnchorKind>;
const uuid = z.string().refine(value => validUUID(value) && value === value.toLowerCase());
const expected = z.string().min(1).max(256);
const minutes = z.number().int().min(1).max(1440);
const base = { requestId: uuid, epoch: z.string().min(1).max(128), expectedTimerVersion: expected, confirm: z.literal(true) };
const active = { ...base, sessionID: uuid, expectedSessionVersion: expected };
export const timerAction = z.discriminatedUnion('action', [
  z.strictObject({ ...base, action: z.literal('start_focus'), sessionID: uuid, intent: z.string().trim().min(1).max(240),
    minutes: z.number().int().min(0).max(1440), goalID: uuid.optional(), projectID: uuid.optional(),
    tagIDStrings: z.array(uuid).max(50).optional(), planBlockID: uuid.optional(), expectedPlanVersion: expected.optional() }),
  z.strictObject({ ...active, action: z.literal('pause_focus') }),
  z.strictObject({ ...active, action: z.literal('resume_focus') }),
  z.strictObject({ ...active, action: z.literal('extend_focus'), minutes }),
  z.strictObject({ ...active, action: z.literal('end_focus') }),
  z.strictObject({ ...active, action: z.literal('dismiss_capture') }),
  z.strictObject({ ...active, action: z.literal('record_distraction'),distractionID:uuid,
    kind:z.enum(['message','notification','person','meeting','email','wanderingThought','rabbitHole','socialFeed','entertainment','otherWork','chore','bodily','environment','other']).optional(),
    tagIDStrings:z.array(uuid).max(50).refine(ids=>new Set(ids).size===ids.length).optional(),didReturnToFocus:z.boolean() }),
]);
export type TimerAction = z.infer<typeof timerAction>;
export type TimerReceipt = { state: 'applied'; logicalTimer: true; deviceEffectsConfirmed: false; records: Record[]; sequence: number };

function conflict(message = 'The logical timer changed. Read its current state first.'): never {
  throw new HostedJournalError('conflict', message);
}
function protectedRecord(): never {
  throw new HostedJournalError('protected_record', 'The selected record requires native device handling.');
}
function requireEpoch(owner: Owner, epoch: string) {
  if (owner.state !== 'active' || owner.epoch !== epoch) conflict('The hosted journal authority changed.');
}
const iso = (ms: number) => new Date(ms).toISOString();

/** The same wall-clock account as Swift TimeAccount, with milliseconds at the
 * wire boundary. A negative open interval never rewinds earned time. */
export function elapsed(session: Session, now: number): number {
  return session.bankedSeconds + (session.runningSince === null ? 0 : Math.max(0, now - Date.parse(session.runningSince)) / 1000);
}
export function dueAt(session: Session): number | null {
  if (session.stateRaw !== 'running' || session.runningSince === null || session.plannedSeconds <= 0) return null;
  return Date.parse(session.runningSince) + Math.round(Math.max(0, session.plannedSeconds - session.bankedSeconds) * 1000);
}
function finished(session: Session, at: number, reason:'endedEarly'|'abandoned'='endedEarly'): Session {
  const bankedSeconds = elapsed(session, at);
  return { ...session, bankedSeconds, stateRaw: 'finished', runningSince: null, endedAt: iso(at),
    endReasonRaw: session.plannedSeconds > 0 && bankedSeconds >= session.plannedSeconds ? 'completed' : reason };
}
export function transition(session: Session, timer: Timer, input: Exclude<TimerAction, {action: 'start_focus'|'record_distraction'}>, now: number): {session: Session; timer: Timer} {
  if (timer.capturePending && input.action !== 'dismiss_capture') protectedRecord();
  if (input.action === 'dismiss_capture') {
    if (!timer.capturePending) conflict('There is no pending logical return prompt.');
    return {session, timer: {...timer, capturePending: false}};
  }
  switch (input.action) {
    case 'pause_focus':
      if (session.stateRaw !== 'running') conflict();
      return {session:{...session, bankedSeconds: elapsed(session, now), runningSince: null, stateRaw: 'paused', pausedAt: iso(now)}, timer};
    case 'resume_focus':
      if (session.stateRaw !== 'paused') conflict();
      return {session:{...session, runningSince: iso(now), pausedAt: null, stateRaw: 'running'}, timer:{...timer,capturePending:true}};
    case 'extend_focus':
      if (session.stateRaw !== 'running' || session.plannedSeconds <= 0 || !Number.isSafeInteger(session.plannedSeconds + input.minutes * 60)) conflict();
      return {session:{...session, plannedSeconds: session.plannedSeconds + input.minutes * 60}, timer};
    case 'end_focus':
      return {session:finished(session, now), timer:{activeSessionID:null,planBlockID:null,capturePending:false}};
  }
}

export class AnchorLogicalTimer {
  constructor(private readonly store: HostedStore<AnchorKind>, private readonly clock: () => number = Date.now) {}

  private async get<K extends AnchorKind>(owner: Owner, kind: K, id: string) {
    const record = await this.store.read(owner, kind, id);
    if (!record || record.payload === null) throw new HostedJournalError('reference_missing', 'The selected Anchor record is missing.');
    return {record, data: parsePayload({...record, kind})!};
  }
  private write<K extends AnchorKind>(kind: K, id: string, data: Payload<K>, before: Record | null, at: number): RecordWrite<AnchorKind> {
    const record = {kind, id, payload: JSON.stringify(data)};
    anchorPolicy.validate(record);
    return newRecord(record, before, at);
  }
  private receipt(owner: Owner, writes: RecordWrite<AnchorKind>[]): {writes: RecordWrite<AnchorKind>[]; result: TimerReceipt} {
    return { writes, result: {state: 'applied', logicalTimer: true, deviceEffectsConfirmed: false,
      records: writes.map(write => write.record), sequence: owner.sequence + writes.length} };
  }
  private async active(owner: Owner) {
    const timer = await this.get(owner, 'timerState', TIMER_ID);
    const session = timer.data.activeSessionID === null ? null : await this.get(owner, 'focusSession', timer.data.activeSessionID);
    if (session && session.data.stateRaw === 'finished') conflict('The logical timer state needs reconciliation.');
    return {timer, session};
  }
  private async finishWrites(owner: Owner, timer: Awaited<ReturnType<AnchorLogicalTimer['active']>>['timer'],
                             session: {record: Record; data: Session}, at: number,reason:'endedEarly'|'abandoned'='endedEarly') {
    const result = finished(session.data, at,reason);
    const writes = [this.write('focusSession', session.record.id, result, session.record, at),
      this.write('timerState', TIMER_ID, {activeSessionID:null,planBlockID:null,capturePending:false}, timer.record, at)];
    if (timer.data.planBlockID !== null) {
      const block = await this.get(owner, 'planBlock', timer.data.planBlockID);
      if (block.data.sessionID !== session.record.id || block.data.isUnplannedTimeLog) conflict('The linked planned block changed.');
      writes.push(this.write('planBlock', block.record.id, {...block.data, actualEndedAt: result.endedAt,
        stateRaw: 'completed', updatedAt: iso(at)}, block.record, at));
    }
    return writes;
  }

  /** Natural timer completion is an effect of the previously committed start,
   * not a new user mutation. A late read freezes at the original deadline. */
  private async settleDue(principal: HostedPrincipal, epoch: string, authorize: ReplicaAuthorization) {
    const owner = await this.store.authority(principal);
    requireEpoch(owner, epoch); await authorize(owner);
    const {timer, session} = await this.active(owner);
    const deadline = session ? dueAt(session.data) : null;
    if (!session || deadline === null || this.clock() < deadline) { await this.store.assertUnchanged(owner); return; }
    const key = `timer:due:${session.record.id}:${session.record.version}`;
    await this.store.mutate(principal, async current => { requireEpoch(current, epoch); await authorize(current); },
      key, {epoch, sessionID: session.record.id, version: session.record.version, deadline}, async current => {
        const latest = await this.active(current);
        if (!latest.session || latest.session.record.id !== session.record.id || latest.session.record.version !== session.record.version ||
            latest.timer.record.version !== timer.record.version || dueAt(latest.session.data) !== deadline) conflict();
        return this.receipt(current, await this.finishWrites(current, latest.timer, latest.session, deadline));
      });
  }

  async status(principal: HostedPrincipal, epoch: string, authorize: ReplicaAuthorization) {
    await this.settleDue(principal, epoch, authorize);
    const owner = await this.store.authority(principal);
    requireEpoch(owner, epoch); await authorize(owner);
    const {timer, session} = await this.active(owner);
    await this.store.assertUnchanged(owner);
    return { logicalTimer: true, deviceEffectsConfirmed: false, timer: timer.record, session: session?.record ?? null,
      elapsedSeconds: session ? elapsed(session.data, Math.min(this.clock(), dueAt(session.data) ?? Infinity)) : 0, deadline: session ? dueAt(session.data) : null };
  }

  async execute(principal: HostedPrincipal, raw: unknown, authorize: ReplicaAuthorization): Promise<TimerReceipt> {
    const parsed = timerAction.safeParse(raw);
    if (!parsed.success) throw new HostedJournalError('invalid_input', 'Invalid logical timer operation.');
    const input = parsed.data;
    const now = this.clock();
    // Resolve a due session before a distinct command. Existing receipt replay
    // must still work after a session expired or was ended on another device.
    try { await this.settleDue(principal, input.epoch, authorize); } catch (error) {
      if (!(error instanceof HostedJournalError) || error.code !== 'conflict') throw error;
    }
    return this.store.mutate(principal, async owner => {
      requireEpoch(owner, input.epoch); await authorize(owner);
    }, `anchor:request:${input.requestId}`, raw, async owner => {
      const current = await this.active(owner);
      if (current.timer.record.version !== input.expectedTimerVersion) conflict();
      if (input.action === 'start_focus') {
        if (current.session) conflict('A logical focus session is already active.');
        return this.receipt(owner, await this.startWrites(owner, current.timer, input, now));
      }
      const session = current.session;
      if (!session || session.record.id !== input.sessionID || session.record.version !== input.expectedSessionVersion) conflict();
      const deadline = dueAt(session.data);
      if (deadline !== null && now >= deadline) conflict('The planned focus session already finished.');
      if (input.action === 'end_focus') {
        if (current.timer.data.capturePending) protectedRecord();
        return this.receipt(owner, await this.finishWrites(owner, current.timer, session, now));
      }
      if(input.action==='record_distraction') {
        return this.receipt(owner,await this.recordDistraction(owner,current.timer,session,input,now));
      }
      const next = transition(session.data, current.timer.data, input, now);
      const writes: RecordWrite<AnchorKind>[] = [];
      if (input.action !== 'dismiss_capture') writes.push(this.write('focusSession', input.sessionID, next.session, session.record, now));
      if (JSON.stringify(next.timer) !== JSON.stringify(current.timer.data)) writes.push(this.write('timerState', TIMER_ID, next.timer, current.timer.record, now));
      // Every timer action advances the active timer version, even if its
      // active pointer is unchanged, so a stale state cannot target a newer run.
      if (!writes.some(write => write.record.kind === 'timerState')) writes.push(this.write('timerState', TIMER_ID, next.timer, current.timer.record, now));
      return this.receipt(owner, writes);
    });
  }

  private async recordDistraction(owner:Owner,timer:Awaited<ReturnType<AnchorLogicalTimer['active']>>['timer'],
    session:{record:Record;data:Session},input:Extract<TimerAction,{action:'record_distraction'}>,now:number) {
    if(await this.store.read(owner,'distraction',input.distractionID)) conflict('The distraction identity has already been used.');
    const tags=input.tagIDStrings??[];
    for(const id of tags) if((await this.get(owner,'savedTag',id)).data.archivedAt) protectedRecord();
    const capture=this.write('distraction',input.distractionID,{capturedAt:iso(now),kindRaw:input.kind??null,
      kindConfidence:input.kind?1:0,kindIsUserSet:input.kind!==undefined,offsetSeconds:elapsed(session.data,now),
      didReturnToFocus:input.didReturnToFocus,handledAt:null,sessionID:session.record.id,tagIDStrings:tags},null,now);
    if(!input.didReturnToFocus) return [capture,...await this.finishWrites(owner,timer,session,now,'abandoned')];
    return [capture,this.write('timerState',TIMER_ID,{...timer.data,capturePending:false},timer.record,now)];
  }

  private async startWrites(owner: Owner, timer: Awaited<ReturnType<AnchorLogicalTimer['active']>>['timer'],
                            input: Extract<TimerAction, {action:'start_focus'}>, now: number) {
    if (await this.store.read(owner, 'focusSession', input.sessionID)) conflict('The session identity has already been used.');
    if ((input.planBlockID === undefined) !== (input.expectedPlanVersion === undefined)) throw new HostedJournalError('invalid_input','A plan block requires its exact version.');
    const goal = input.goalID ? await this.get(owner, 'goal', input.goalID) : null;
    if (goal?.data.archivedAt) protectedRecord();
    let projectID = input.projectID ?? null;
    const tags = input.tagIDStrings ?? [];
    if (new Set(tags).size !== tags.length) throw new HostedJournalError('invalid_input','Repeated tag identity.');
    for (const id of tags) if ((await this.get(owner, 'savedTag', id)).data.archivedAt) protectedRecord();
    const block = input.planBlockID ? await this.get(owner, 'planBlock', input.planBlockID) : null;
    if (block) {
      if (block.record.version !== input.expectedPlanVersion) conflict('The planned block changed.');
      const data = block.data;
      if (data.integrationProtection !== 'none' || data.stateRaw !== 'planned' || data.isUnplannedTimeLog ||
          data.sessionID !== null || data.actualStartedAt !== null || data.actualEndedAt !== null ||
          Date.parse(data.plannedStart) + data.plannedSeconds * 1000 <= now) protectedRecord();
      projectID ??= data.projectID;
    }
    if (projectID && (await this.get(owner,'project',projectID)).data.archivedAt) protectedRecord();
    const session: Session = {startedAt:iso(now),endedAt:null,plannedSeconds:input.minutes*60,bankedSeconds:0,runningSince:iso(now),
      stateRaw:'running',endReasonRaw:null,pausedAt:null,intent:input.intent,computerActiveSeconds:0,computerAwaySeconds:0,
      goalID:input.goalID ?? null,projectID,tagIDStrings:tags};
    const writes = [this.write('focusSession',input.sessionID,session,null,now),
      this.write('timerState',TIMER_ID,{activeSessionID:input.sessionID,planBlockID:input.planBlockID ?? null,capturePending:false},timer.record,now)];
    if (block) {
      writes.push(this.write('planBlock',block.record.id,{...block.data, sessionID:input.sessionID,actualStartedAt:iso(now),stateRaw:'inProgress',updatedAt:iso(now)},block.record,now));
      if (input.intent !== block.data.title) {
        if (await this.store.read(owner,'divergenceEvent',input.requestId)) conflict();
        writes.push(this.write('divergenceEvent',input.requestId,{blockID:block.record.id,sessionID:input.sessionID,distractionID:null,
          occurredAt:iso(now),kindRaw:'deliberateReplan',evidenceRaw:'userConfirmed',userConfirmed:true},null,now));
      }
    }
    return writes;
  }
}
