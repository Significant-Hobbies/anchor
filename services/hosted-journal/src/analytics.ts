import { z } from 'zod';
import { HostedJournalError, type HostedStore, type Owner } from 'significant-hobbies-hub/hosted-journal';
import { parsePayload, type AnchorKind, type Payload } from './policy';
import { elapsed } from './timer';
import { PlannerDay } from './planner-day';

const metric=z.enum(['overview','project','tag','goal','distraction','hour','weekday','day','distractionTiming','machinePresence']);
export const analyticsQuery=z.strictObject({epoch:z.uuid(),from:z.iso.datetime({offset:true}),to:z.iso.datetime({offset:true}),
  timeZone:z.string().min(1).max(100),metric,offset:z.number().int().min(0).max(10_000).optional(),limit:z.number().int().min(1).max(20).optional()})
  .refine(query=>{const duration=Date.parse(query.to)-Date.parse(query.from);return duration>0&&duration<=366*86_400_000;});
type Query=z.infer<typeof analyticsQuery>;
type Interruption=Pick<Payload<'distraction'>,'capturedAt'|'kindRaw'|'offsetSeconds'|'didReturnToFocus'>;
type Sample={data:Payload<'focusSession'>;seconds:number;distractions:Interruption[]};
type WorkStat={sessionCount:number;focusedSeconds:number;completedCount:number;distractionCount:number};
type GoalStat=WorkStat&{theme?:NonNullable<Payload<'goal'>['themeRaw']>};
const emptyWork=():WorkStat=>({sessionCount:0,focusedSeconds:0,completedCount:0,distractionCount:0});
const dayMS=86_400_000;
const median=(values:number[])=>{values.sort((a,b)=>a-b);const middle=Math.floor(values.length/2);return !values.length?0:
  values.length%2?values[middle]!:(values[middle-1]!+values[middle]!)/2;};
function addWork(stat:WorkStat,sample:Sample) {
  stat.sessionCount++;stat.focusedSeconds+=sample.seconds;stat.completedCount+=sample.data.endReasonRaw==='completed'?1:0;
  stat.distractionCount+=sample.distractions.length;
}
function plusDay(day:string,delta:number) { return new Date(Date.parse(day+'T00:00:00Z')+delta*dayMS).toISOString().slice(0,10); }

class CalendarParts {
  private readonly formatter:Intl.DateTimeFormat;
  constructor(zone:string) {
    try { this.formatter=new Intl.DateTimeFormat('en-US',{calendar:'gregory',numberingSystem:'latn',timeZone:zone,year:'numeric',month:'2-digit',day:'2-digit',hour:'2-digit',hourCycle:'h23'}); }
    catch { throw new HostedJournalError('invalid_input','Invalid analytics time zone.'); }
  }
  parts(timestamp:number) {
    const parts=this.formatter.formatToParts(timestamp);
    const get=(key:string)=>parts.find(part=>part.type===key)?.value??'';
    const day=`${get('year').padStart(4,'0')}-${get('month')}-${get('day')}`;
    return {day,hour:Number(get('hour')),weekday:new Date(day+'T00:00:00Z').getUTCDay()+1};
  }
}

/** Pure safe projections of the same calculations as Anchor's native
 * AnalyticsEngine. Record pages are decrypted and released one at a time;
 * only the fields required for the chosen aggregate are retained. */
export class HostedAnchorAnalytics {
  constructor(private readonly store:HostedStore<AnchorKind>) {}
  private async *scan<K extends AnchorKind>(owner:Owner,kind:K) {
    let after={kind:'',id:''};
    for(;;) {
      const page=await this.store.scanPage(owner,after,[kind]);
      if(!page.length) return;
      for(const record of page) if(record.payload!==null) yield {id:record.id,data:parsePayload({...record,kind})!};
      after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
    }
  }
  private async *sessions(owner:Owner,query:Query,now:number) {
    const bySession=new Map<string,Interruption[]>();
    for await(const {data} of this.scan(owner,'distraction')) {
      if(!data.sessionID) continue;
      const distraction={capturedAt:data.capturedAt,kindRaw:data.kindRaw,offsetSeconds:data.offsetSeconds,didReturnToFocus:data.didReturnToFocus};
      const existing=bySession.get(data.sessionID);
      if(existing) existing.push(distraction);else bySession.set(data.sessionID,[distraction]);
    }
    const from=Date.parse(query.from),to=Date.parse(query.to);
    for await(const {id,data} of this.scan(owner,'focusSession')) {
      const start=Date.parse(data.startedAt);
      if(start<from||start>=to) continue;
      yield {data,seconds:elapsed(data,now),distractions:bySession.get(id)??[]} satisfies Sample;
    }
  }
  private async metadata<K extends 'project'|'savedTag'|'goal'>(owner:Owner,kind:K) {
    const values=new Map<string,Payload<K>>();let bytes=0;
    for await(const {id,data} of this.scan(owner,kind)) {
      bytes+=new TextEncoder().encode(JSON.stringify(data)).length;
      if(bytes>8_000_000) throw new HostedJournalError('too_many_records','Too many metadata labels for one analytics query.');
      values.set(id,data);
    }
    return values;
  }
  async read(owner:Owner,query:Query,now:number) {
    const calendar=new CalendarParts(query.timeZone);
    let rows:object[];
    switch(query.metric) {
      case 'machinePresence': rows=[await this.machine(owner,query)];break;
      case 'overview': rows=[await this.overview(owner,query,calendar,now)];break;
      case 'project': case 'tag': case 'goal': rows=await this.work(owner,query,now);break;
      case 'distraction': case 'distractionTiming': rows=await this.interruptions(owner,query,now);break;
      default: rows=await this.timeBuckets(owner,query,calendar,now);
    }
    const offset=query.offset??0,limit=query.limit??10,available=rows.slice(offset);
    for(let count=Math.min(available.length,limit);count>=0;count--) {
      const result={metric:query.metric,from:query.from,to:query.to,timeZone:query.timeZone,rows:available.slice(0,count),
        nextOffset:available.length>count?offset+count:null};
      if(count===0&&available.length) break;
      if(new TextEncoder().encode(JSON.stringify(result)).length<=12_000) return result;
    }
    throw new HostedJournalError('too_many_records','An analytics row exceeds the supported response size.');
  }
  private async machine(owner:Owner,query:Query) {
    let activeSeconds=0,totalTracked=0;
    const from=Date.parse(query.from),to=Date.parse(query.to);
    for await(const {data} of this.scan(owner,'machineActivityDay')) {
      const date=Date.parse(data.day);
      if(date>=from&&date<to) {activeSeconds+=data.activeSeconds;totalTracked+=data.trackedSeconds;}
    }
    const trackedSeconds=Math.min(activeSeconds,totalTracked);
    return {activeSeconds,trackedSeconds,untrackedSeconds:Math.max(0,activeSeconds-trackedSeconds),trackedRate:activeSeconds>0?Math.min(1,trackedSeconds/activeSeconds):0};
  }
  private async overview(owner:Owner,query:Query,calendar:CalendarParts,now:number) {
    const durations:number[]=[],days=new Set<string>();
    let sessionCount=0,completedCount=0,abandonedCount=0,focusedSeconds=0,distractionCount=0,parkedAndReturnedCount=0;
    let uninterruptedSessionCount=0,deepSessionCount=0,longestSessionSeconds=0;
    for await(const sample of this.sessions(owner,query,now)) {
      const {data,seconds,distractions}=sample;
      focusedSeconds+=seconds;distractionCount+=distractions.length;parkedAndReturnedCount+=distractions.filter(d=>d.didReturnToFocus).length;
      if(seconds>=60) days.add(calendar.parts(Date.parse(data.startedAt)).day);
      if(data.stateRaw!=='finished') continue;
      sessionCount++;durations.push(seconds);longestSessionSeconds=Math.max(longestSessionSeconds,seconds);
      completedCount+=data.endReasonRaw==='completed'?1:0;abandonedCount+=data.endReasonRaw==='abandoned'?1:0;
      uninterruptedSessionCount+=distractions.length===0?1:0;deepSessionCount+=seconds>=2700?1:0;
    }
    let cursor=calendar.parts(now).day,currentStreakDays=0,bestStreakDays=0,run=0,previous='';
    if(!days.has(cursor)) cursor=plusDay(cursor,-1);
    while(days.has(cursor)) {currentStreakDays++;cursor=plusDay(cursor,-1);}
    for(const day of [...days].sort()) {run=previous&&plusDay(previous,1)===day?run+1:1;bestStreakDays=Math.max(bestStreakDays,run);previous=day;}
    return {sessionCount,completedCount,abandonedCount,focusedSeconds,distractionCount,parkedAndReturnedCount,
      medianSessionSeconds:median(durations),longestSessionSeconds,uninterruptedSessionCount,deepSessionCount,currentStreakDays,bestStreakDays,
      completionRate:sessionCount?completedCount/sessionCount:0,recoveryRate:distractionCount?parkedAndReturnedCount/distractionCount:1,
      interruptionsPerHour:focusedSeconds<60?0:distractionCount/(focusedSeconds/3600),uninterruptedRate:sessionCount?uninterruptedSessionCount/sessionCount:0};
  }
  private async work(owner:Owner,query:Query,now:number) {
    const projects=query.metric==='project'?await this.metadata(owner,'project'):null;
    const tags=query.metric==='tag'?await this.metadata(owner,'savedTag'):null;
    const goals=query.metric==='goal'?await this.metadata(owner,'goal'):null;
    const groups=new Map<string,GoalStat>();let labelBytes=0;
    for await(const sample of this.sessions(owner,query,now)) {
      const {data}=sample,goal=data.goalID?goals?.get(data.goalID):null;
      const labels=projects?[data.projectID?projects.get(data.projectID)?.name||'No project':'No project']:
        tags?[...new Set(data.tagIDStrings.flatMap(id=>tags.get(id)?.name??[]))]:[goal?.title||data.intent||'Unassigned'];
      for(const label of labels) {
        let stat=groups.get(label);
        if(!stat) {
          labelBytes+=new TextEncoder().encode(label).length;
          if(labelBytes>8_000_000) throw new HostedJournalError('too_many_records','Narrow the analytics date range to reduce the number of labels.');
          stat=emptyWork();groups.set(label,stat);
        }
        if(goal?.themeRaw&&!stat.theme) stat.theme=goal.themeRaw;
        addWork(stat,sample);
      }
    }
    const ordered=[...groups].sort(([a,x],[b,y])=>y.focusedSeconds-x.focusedSeconds||(goals?0:y.sessionCount-x.sessionCount)||a.localeCompare(b));
    return ordered.map(([label,stat])=>goals?{title:label,...stat}:{label,...stat});
  }
  private async interruptions(owner:Owner,query:Query,now:number) {
    const byKind=new Map<string,{offsets:number[];brokeSessionCount:number}>();
    const phases=['early','middle','late'] as const;
    const timing=phases.map(phase=>({phase,count:0,brokeSessionCount:0}));
    for await(const sample of this.sessions(owner,query,now)) for(const item of sample.distractions) {
      if(query.metric==='distraction') {
        const kind=item.kindRaw??'other';let group=byKind.get(kind);
        if(!group) {group={offsets:[],brokeSessionCount:0};byKind.set(kind,group);}
        group.offsets.push(item.offsetSeconds);group.brokeSessionCount+=item.didReturnToFocus?0:1;
      } else {
        const duration=Math.max(1,sample.data.plannedSeconds||Math.trunc(sample.seconds)),progress=item.offsetSeconds/duration;
        const bucket=timing[progress<1/3?0:progress<2/3?1:2]!;
        bucket.count++;bucket.brokeSessionCount+=item.didReturnToFocus?0:1;
      }
    }
    if(query.metric==='distractionTiming') return timing;
    return [...byKind].map(([kind,value])=>({kind,count:value.offsets.length,brokeSessionCount:value.brokeSessionCount,medianOffsetSeconds:median(value.offsets)}))
      .sort((a,b)=>b.count-a.count||b.brokeSessionCount-a.brokeSessionCount||a.kind.localeCompare(b.kind));
  }
  private async timeBuckets(owner:Owner,query:Query,calendar:CalendarParts,now:number) {
    const hours=Array.from({length:24},(_,hour)=>({hour,focusedSeconds:0,distractionCount:0}));
    const weekdays=Array.from({length:7},(_,index)=>({weekday:index+1,focusedSeconds:0,sessionCount:0,distractionCount:0}));
    const days=new Map<string,{day:string;focusedSeconds:number;sessionCount:number;distractionCount:number}>();
    if(query.metric==='day') {
      let cursor=calendar.parts(Date.parse(query.from)).day;
      const last=calendar.parts(Date.parse(query.to)-1).day;
      while(cursor<=last) {
        // Calendar.date(byAdding: .day) skips a civil date that never occurred.
        try {days.set(cursor,{day:new PlannerDay(cursor,query.timeZone).isoStart,focusedSeconds:0,sessionCount:0,distractionCount:0});} catch {}
        cursor=plusDay(cursor,1);
      }
    }
    for await(const sample of this.sessions(owner,query,now)) {
      const {day,hour,weekday}=calendar.parts(Date.parse(sample.data.startedAt));
      if(query.metric==='hour') {
        hours[hour]!.focusedSeconds+=sample.seconds;
        for(const item of sample.distractions) hours[calendar.parts(Date.parse(item.capturedAt)).hour]!.distractionCount++;
      } else {
        const bucket=query.metric==='weekday'?weekdays[weekday-1]:days.get(day);
        if(bucket) {bucket.sessionCount++;bucket.focusedSeconds+=sample.seconds;bucket.distractionCount+=sample.distractions.length;}
      }
    }
    return query.metric==='hour'?hours:query.metric==='weekday'?weekdays:[...days.values()];
  }
}
