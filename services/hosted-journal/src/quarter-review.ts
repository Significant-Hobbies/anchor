import { z } from 'zod';
import type { HostedRecord, HostedStore, Owner } from 'significant-hobbies-hub/hosted-journal';
import { parsePayload, type AnchorKind } from './policy';
import { AnchorHostedQuarterGoals, type Attribution, type QuarterSource, type QuarterValue } from './quarter-goals';
import { quarterID, groupOf, presetNames } from './quarter-policy';
import { PlannerDay } from './planner-day';

const dayMS=86_400_000;
const epoch=z.uuid();
const timeZone=z.string().min(1).max(100).refine(value=>{
  try{new Intl.DateTimeFormat('en',{timeZone:value});return true;}catch{return false;}
});
const pagination={offset:z.number().int().min(0).max(10_000).optional(),limit:z.number().int().min(1).max(20).optional()};
const weekStart=z.iso.date().refine(value=>new Date(`${value}T00:00:00Z`).getUTCDay()===1);
export const quarterReviewQuery=z.strictObject({epoch,quarter:z.literal(quarterID),weekStart,timeZone,...pagination});
export const quarterItemsQuery=quarterReviewQuery.extend({onlyNeedsReview:z.boolean().optional()});
export const categoryDriftQuery=z.strictObject({epoch,from:z.iso.datetime({offset:true}),to:z.iso.datetime({offset:true}),timeZone,...pagination})
  .refine(value=>Date.parse(value.to)>Date.parse(value.from)&&Date.parse(value.to)-Date.parse(value.from)<=366*dayMS);
export const quarterReadNames=['anchor_hosted_get_quarter_goal_review','anchor_hosted_list_quarter_review_items','anchor_hosted_get_category_drift'] as const;
export type QuarterReadName=typeof quarterReadNames[number];
type WeekQuery=z.infer<typeof quarterReviewQuery>;
type ItemsQuery=z.infer<typeof quarterItemsQuery>;
type DriftQuery=z.infer<typeof categoryDriftQuery>;
type SourceRole='Schedule'|'Calendar'|'Recorded'|'Focus'|'Three Things'|'Checklist';
type Source={sourceKind:QuarterSource;sourceID:string;sourceVersion:string;title:string};
type Interval=Source&{id:string;start:number;end:number;sourcePlanID:string|null;ongoing:boolean};
type ReviewItem=Source&{sourceRole:SourceRole;occurredAt:string;complete:boolean|null;assignmentVersion:string|null;attribution:Attribution};
type Range={start:number;end:number};
type Row=HostedRecord<AnchorKind>;

function iso(time:number){return new Date(time).toISOString();}
function nextDay(day:string,n:number){return iso(Date.parse(`${day}T00:00:00Z`)+n*dayMS).slice(0,10);}
function inside(time:number,range:Range){return time>=range.start&&time<range.end;}
function clippedSeconds(entry:{start:number;end:number},range:Range){return Math.max(0,Math.min(entry.end,range.end)-Math.max(entry.start,range.start))/1000;}
function page<T>(rows:T[],query:{offset?:number;limit?:number}) {
  const offset=query.offset??0,limit=query.limit??10;
  const selected=rows.slice(offset,offset+limit);
  return {selected,nextOffset:offset+selected.length<rows.length?offset+selected.length:null};
}

/** Mirrors CalendarActuals: a manually recorded Review entry wins by ID,
 * then a finished focus session linked to its plan, then an actual block.
 * An unfinished unplanned log is available for the elapsed goal overview
 * only, rather than being counted as completed history. */
function actualIntervals(plans:QuarterValue<'planBlock'>[],sessions:QuarterValue<'focusSession'>[],
  saved:QuarterValue<'actualEntry'>[],legacyGoals:Map<string,string>,now:number) {
  const ongoingIDs=new Set(plans.filter(value=>value.data.isUnplannedTimeLog&&value.data.stateRaw==='inProgress'&&value.data.actualEndedAt===null).map(value=>value.record.id));
  const actuals=new Map<string,Interval>(),linked=new Map<string,string>();
  for(const value of saved) {
    if(ongoingIDs.has(value.record.id))continue;
    if(value.data.sourceSessionID)linked.set(value.data.sourceSessionID,value.record.id);
    actuals.set(value.record.id,{id:value.record.id,sourceKind:'actualEntry',sourceID:value.record.id,sourceVersion:value.record.version,
      title:value.data.title,start:Date.parse(value.data.start),end:Date.parse(value.data.end),sourcePlanID:value.data.sourcePlanID,ongoing:false});
  }
  for(const value of plans)if(!value.data.isUnplannedTimeLog&&value.data.sessionID&&!linked.has(value.data.sessionID))linked.set(value.data.sessionID,value.record.id);
  for(const value of sessions) {
    const planID=linked.get(value.record.id)??null,id=planID??value.record.id;
    const start=Date.parse(value.data.startedAt),end=value.data.endedAt===null?null:Date.parse(value.data.endedAt);
    if(actuals.has(id)||end===null||end<=start)continue;
    const title=value.data.intent||(value.data.goalID?legacyGoals.get(value.data.goalID):null)||'Focus session';
    actuals.set(id,{id,sourceKind:'focusSession',sourceID:value.record.id,sourceVersion:value.record.version,title,start,end,sourcePlanID:planID,ongoing:false});
  }
  for(const value of plans) {
    const block=value.data,id=value.record.id;
    if(actuals.has(id)||block.actualStartedAt===null)continue;
    const start=Date.parse(block.actualStartedAt);
    const end=block.actualEndedAt!==null?Date.parse(block.actualEndedAt):ongoingIDs.has(id)?Math.max(start+1000,now):null;
    if(end===null||end<=start)continue;
    actuals.set(id,{id,sourceKind:'planBlock',sourceID:id,sourceVersion:value.record.version,title:block.title,start,end,
      sourcePlanID:block.isUnplannedTimeLog?null:id,ongoing:ongoingIDs.has(id)});
  }
  return {actuals:[...actuals.values()],linked};
}

/** The native goalTime oracle divides each elapsed interval across distinct
 * active attributions, not across duplicate or overlapping records. */
function splitTime(intervals:{entry:Interval;key:string}[],range:Range) {
  const events:{time:number;key:string;delta:number}[]=[];
  for(const {entry,key} of intervals) {
    const start=Math.max(range.start,entry.start),end=Math.min(range.end,entry.end);
    if(end<=start)continue;
    events.push({time:start,key,delta:1},{time:end,key,delta:-1});
  }
  events.sort((a,b)=>a.time-b.time);
  const active=new Map<string,number>(),totals=new Map<string,number>();
  let last=range.start;
  for(const event of events) {
    if(event.time>last&&active.size) {
      const share=(event.time-last)/1000/active.size;
      for(const key of active.keys())totals.set(key,(totals.get(key)??0)+share);
    }
    const count=(active.get(event.key)??0)+event.delta;
    if(count===0)active.delete(event.key);else active.set(event.key,count);
    last=event.time;
  }
  return totals;
}
function attributionKey(value:Attribution) {
  if(value.link==='goal')return `goal/${value.pillarID}`;
  return value.link??value.status;
}

type Category='Study'|'Career'|'Meeting'|'Fitness'|'Meal'|'Leisure'|'Rest'|'Work'|'Personal'|'Other';
const cueGroups:readonly [Category,readonly string[]][]=[
  ['Meeting',['standup','sync','meeting','interview','huddle','zoom','retro','retrospective','kickoff','standups','catchup','townhall','demo']],
  ['Personal',['bath','shower','bathing','showering','skincare']],
  ['Work',['code','vibecoding','résumé','jobs','write','draft','design','debug','build','study','research','coding','writing','studying','implementation','debugging','documentation','planning','tests','release','deploy']],
  ['Fitness',['gym','workout','yoga','pilates','swim','cycling','jog','run','running','swimming','walk','walking','exercise']],
  ['Meal',['breakfast','lunch','dinner','brunch','snack','snacks','meal']],
  ['Leisure',['game','gaming','movie','concert','playstation','xbox','movies','cinema','games']],
  ['Rest',['sleep','nap','sleeping','bedtime','break','meditate','meditation']],
  ['Personal',['groceries','dentist','laundry','errands','appointment','doctor','commute','shopping','cleanup']],
  ['Work',['work','focus']],
];
export function scheduleCategory(title:string):Category {
  const letters=new Set(title.toLowerCase().split(/[^\p{L}]+/u));
  if(['study','studying','course','learning'].some(word=>letters.has(word)))return 'Study';
  if(['resume','applications','jobs'].some(word=>letters.has(word)))return 'Career';
  const tokens=title.toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean),words=new Set(tokens),phrase=` ${tokens.join(' ')} `;
  if(/\b1:1\b/u.test(title)||[' stand up ',' 1 on 1 ',' one on one ',' catch up ',' kick off ',' team call ',' board meeting '].some(value=>phrase.includes(value)))return 'Meeting';
  return cueGroups.find(([,cues])=>cues.some(cue=>words.has(cue)))?.[0]??'Other';
}
function duration(entries:{start:number;end:number}[],range:Range) {
  let end=range.start,seconds=0;
  for(const entry of [...entries].sort((a,b)=>a.start-b.start)) {
    seconds+=Math.max(0,Math.min(entry.end,range.end)-Math.max(end,entry.start))/1000;
    end=Math.max(end,entry.end);
  }
  return seconds;
}
function median(values:number[]) {
  if(!values.length)return null;
  const sorted=[...values].sort((a,b)=>a-b);
  return (sorted[Math.floor((sorted.length-1)/2)]!+sorted[Math.floor(sorted.length/2)]!)/2;
}

export class AnchorHostedQuarterReview {
  constructor(private readonly store:HostedStore<AnchorKind>,private readonly quarter:AnchorHostedQuarterGoals) {}
  private async collect<K extends AnchorKind>(owner:Owner,kind:K) {
    const values:QuarterValue<K>[]=[];
    for await(const value of this.quarter.scan(owner,kind))values.push(value);
    return values;
  }
  private async assignmentVersions(owner:Owner) {
    const result=new Map<string,Row>(),kind='quarterGoalAssignment';let after={kind:'',id:''};
    for(;;) {
      const rows=await this.store.scanPage(owner,after,[kind]);if(!rows.length)return result;
      for(const row of rows)result.set(row.id,row);
      after={kind:rows.at(-1)!.kind,id:rows.at(-1)!.id};
    }
  }
  private async timeData(owner:Owner,now:number) {
    const plans=await this.collect(owner,'planBlock'),sessions=await this.collect(owner,'focusSession'),saved=await this.collect(owner,'actualEntry');
    const legacyGoals=new Map((await this.collect(owner,'goal')).map(value=>[value.record.id,value.data.title]));
    return {plans,sessions,legacyGoals,...actualIntervals(plans,sessions,saved,legacyGoals,now)};
  }
  private async weekData(owner:Owner,query:WeekQuery,now:number) {
    const firstDay=new PlannerDay(query.weekStart,query.timeZone),endDay=nextDay(query.weekStart,7),start=firstDay.start;
    const dayStarts=new Map([[query.weekStart,start]]);
    const startOfDay=(day:string)=>{
      const known=dayStarts.get(day);if(known!==undefined)return known;
      const value=new PlannerDay(day,query.timeZone).start;dayStarts.set(day,value);return value;
    };
    const end=startOfDay(endDay);
    const week={start,end},elapsed={start,end:Math.max(start,Math.min(now,end))};
    const goals=await this.quarter.goals(owner),basis=await this.quarter.basis(owner,goals);
    const labels=new Map((await this.collect(owner,'quarterActivityAttribution')).map(value=>[value.record.id,value]));
    const assignmentRows=await this.assignmentVersions(owner);
    const assignments=new Map<string,QuarterValue<'quarterGoalAssignment'>>();
    for(const [id,row] of assignmentRows)if(row.payload!==null)assignments.set(id,{record:row,data:parsePayload({...row,kind:'quarterGoalAssignment'})!});
    const resolve=(source:Source)=>this.quarter.resolve(source.sourceKind,source.sourceID,source.sourceVersion,goals,basis,assignments,labels);
    const {plans,sessions,legacyGoals,actuals,linked}=await this.timeData(owner,now);
    const items:ReviewItem[]=[];
    const add=(source:Source,sourceRole:SourceRole,occurredAt:number,complete:boolean|null=null)=>{
      if(!inside(occurredAt,week))return;
      const assignmentVersion=complete===null?null:assignmentRows.get(source.sourceID)?.version??null;
      items.push({...source,sourceRole,occurredAt:iso(occurredAt),complete,assignmentVersion,attribution:resolve(source)});
    };
    const priorities=await this.collect(owner,'threeThing');
    for(const {record,data} of priorities) {
      if(data.day<query.weekStart||data.day>=endDay)continue;
      add({sourceKind:'threeThing',sourceID:data.thingID,sourceVersion:record.version,title:data.title},'Three Things',startOfDay(data.day),data.isDone);
    }

    const list=await this.collect(owner,'checklistItem'),checks=await this.collect(owner,'checklistCheck'),numbers=await this.collect(owner,'checklistNumber');
    const today=firstDay.keyAt(now),logged=new Map<string,Set<string>>();
    for(const {data} of checks)if(data.checked) {
      const days=logged.get(data.itemID)??new Set();days.add(data.day);logged.set(data.itemID,days);
    }
    for(const {data} of numbers) {
      const days=logged.get(data.itemID)??new Set();days.add(data.day);logged.set(data.itemID,days);
    }
    // Native history retains the first active/archived reading per title and
    // kind on each day. Private note-only readings have no hosted projection.
    list.sort((a,b)=>Number(a.data.archived)-Number(b.data.archived)||a.data.rank-b.data.rank||a.record.id.localeCompare(b.record.id));
    const readings=new Set<string>();
    for(const {record,data} of list) {
      const source={sourceKind:'checklistItem',sourceID:record.id,sourceVersion:record.version,title:data.title} as const;
      const days=logged.get(record.id)??new Set<string>();
      if(!data.archived&&!days.has(today)&&today>=query.weekStart&&today<endDay)add(source,'Checklist',startOfDay(today),false);
      for(const date of days) {
        if(date<query.weekStart||date>=endDay)continue;
        const key=JSON.stringify([date,data.title.toLowerCase(),data.kind]);
        if(readings.has(key))continue;
        readings.add(key);add(source,'Checklist',startOfDay(date),true);
      }
    }
    for(const {record,data} of plans)if(!data.isUnplannedTimeLog) {
      const role=data.integrationProtection==='calendar'||data.integrationProtection==='both'?'Calendar':'Schedule';
      add({sourceKind:'planBlock',sourceID:record.id,sourceVersion:record.version,title:data.title},role,Date.parse(data.plannedStart));
    }
    const sessionIDs=new Set(sessions.map(value=>value.record.id)),linkedIDs=new Set(linked.values());
    for(const entry of actuals)if(!sessionIDs.has(entry.id)&&!linkedIDs.has(entry.id)) {
      const {sourceKind,sourceID,sourceVersion,title}=entry;
      add({sourceKind,sourceID,sourceVersion,title},'Recorded',entry.start);
    }
    for(const {record,data} of sessions) {
      const title=data.intent||(data.goalID?legacyGoals.get(data.goalID):null)||'Focus session';
      add({sourceKind:'focusSession',sourceID:record.id,sourceVersion:record.version,title},'Focus',Date.parse(data.startedAt));
    }
    items.sort((a,b)=>Date.parse(b.occurredAt)-Date.parse(a.occurredAt)||a.sourceRole.localeCompare(b.sourceRole)||a.sourceID.localeCompare(b.sourceID));
    return {week,elapsed,goals,basis,items,actuals,resolve};
  }

  private header(query:WeekQuery,owner:Owner,range:Range,now:number,basisVersion:string) {
    return {quarter:query.quarter,weekStart:query.weekStart,timeZone:query.timeZone,from:iso(range.start),to:iso(range.end),asOf:iso(now),sequence:owner.sequence,basisVersion};
  }
  async review(owner:Owner,query:WeekQuery,now:number) {
    const {elapsed,goals,basis,items,actuals,resolve}=await this.weekData(owner,query,now);
    const totals=splitTime(actuals.map(entry=>({entry,key:attributionKey(resolve(entry))})),elapsed);
    const counts=new Map<string,{linkedItemCount:number;completedItemCount:number}>();
    for(const item of items)if(item.complete!==null&&item.attribution.link==='goal') {
      const id=item.attribution.pillarID!,value=counts.get(id)??{linkedItemCount:0,completedItemCount:0};
      value.linkedItemCount++;if(item.complete)value.completedItemCount++;
      counts.set(id,value);
    }
    const rows=[...goals.values()].map(({data})=>({group:groupOf(data),pillarID:data.pillarID,goalGeneration:data.generation,recordedSeconds:totals.get(`goal/${data.pillarID}`)??0,
      ...(counts.get(data.pillarID)??{linkedItemCount:0,completedItemCount:0})}));
    const presetOrder=Object.keys(presetNames),collator=new Intl.Collator('en',{numeric:true});
    rows.sort((a,b)=>{
      const first=presetOrder.indexOf(a.pillarID),second=presetOrder.indexOf(b.pillarID);
      if(first>=0||second>=0)return (first<0?presetOrder.length:first)-(second<0?presetOrder.length:second);
      return collator.compare(goals.get(a.pillarID)!.data.name??'',goals.get(b.pillarID)!.data.name??'')||a.pillarID.localeCompare(b.pillarID);
    });
    const goalSeconds=rows.reduce((sum,row)=>sum+row.recordedSeconds,0),unrelatedSeconds=totals.get('unrelated')??0,
      reviewSeconds=totals.get('review')??0,missingSeconds=totals.get('missing')??0,staleSeconds=totals.get('stale')??0;
    const paged=page(rows,query);
    return {...this.header(query,owner,elapsed,now,basis),totals:{recordedSeconds:goalSeconds+unrelatedSeconds+reviewSeconds+missingSeconds+staleSeconds,
      goalSeconds,unrelatedSeconds,reviewSeconds,missingSeconds,staleSeconds},rows:paged.selected,nextOffset:paged.nextOffset};
  }
  async items(owner:Owner,query:ItemsQuery,now:number) {
    const {week,basis,items}=await this.weekData(owner,query,now);
    const rows=query.onlyNeedsReview?items.filter(item=>item.attribution.link==='review'||item.attribution.link===null):items,paged=page(rows,query);
    return {...this.header(query,owner,week,now,basis),items:paged.selected,nextOffset:paged.nextOffset};
  }

  async drift(owner:Owner,query:DriftQuery,now:number) {
    const range={start:Date.parse(query.from),end:Date.parse(query.to)};
    const {plans,actuals}=await this.timeData(owner,now);
    const finished=actuals.filter(value=>!value.ongoing&&value.end<=now),unfinishedIDs=new Set(actuals.filter(value=>!value.ongoing&&value.end>now).map(value=>value.id));
    const planned=plans.filter(value=>!value.data.isUnplannedTimeLog&&!unfinishedIDs.has(value.record.id)).map(({record,data})=>({id:record.id,title:data.title,start:Date.parse(data.plannedStart),end:Date.parse(data.plannedStart)+data.plannedSeconds*1000}))
      .filter(value=>value.end<=now&&clippedSeconds(value,range)>0);
    const recorded=finished.filter(value=>clippedSeconds(value,range)>0).sort((a,b)=>a.start-b.start||a.title.localeCompare(b.title));
    const planIDs=new Set(planned.map(value=>value.id)),links=new Map<string,Interval[]>();
    for(const value of recorded) {
      const key=value.sourcePlanID??value.id,group=links.get(key)??[];group.push(value);links.set(key,group);
    }
    const categories=new Set([...planned,...recorded].map(value=>scheduleCategory(value.title)));
    const rows=[...categories].map(category=>{
      const scheduled=planned.filter(value=>scheduleCategory(value.title)===category),logged=recorded.filter(value=>scheduleCategory(value.title)===category);
      let missingCount=0,recoveredSeconds=0;const starts:number[]=[];
      for(const plan of scheduled) {
        const linked=links.get(plan.id);if(!linked?.length){missingCount++;continue;}
        if(inside(plan.start,range)&&inside(linked[0]!.start,range))starts.push((linked[0]!.start-plan.start)/1000);
        const same=linked.filter(value=>scheduleCategory(value.title)===category);
        const within=same.map(value=>({start:Math.max(plan.start,value.start),end:Math.min(plan.end,value.end)}));
        const later=same.map(value=>({start:Math.max(plan.end,value.start),end:value.end}));
        recoveredSeconds+=Math.min(Math.max(0,clippedSeconds(plan,range)-duration(within,range)),duration(later,range));
      }
      const plannedSeconds=duration(scheduled,range),recordedSeconds=duration(logged,range);
      const addedSeconds=duration(logged.filter(value=>value.sourcePlanID===null&&!planIDs.has(value.id)),range);
      return {category,plannedSeconds,recordedSeconds,missingCount,addedSeconds,recoveredSeconds,medianStartShiftSeconds:median(starts),
        deltaSeconds:missingCount===0&&scheduled.length?recordedSeconds-plannedSeconds:null};
    }).sort((a,b)=>b.plannedSeconds-a.plannedSeconds||a.category.localeCompare(b.category));
    const paged=page(rows,query);
    return {from:query.from,to:query.to,timeZone:query.timeZone,sequence:owner.sequence,asOf:iso(now),rows:paged.selected,nextOffset:paged.nextOffset};
  }
}
