import { z } from 'zod';
import { HostedJournalError, newRecord, type HostedStore, type HostedPrincipal, type Owner, type ReplicaAuthorization,
  type HostedRecord, type RecordWrite } from 'significant-hobbies-hub/hosted-journal';
import { anchorPolicy, parsePayload, assertNewQuarterItem, assertUnambiguousSessionLink, isRemovedPlanID, type AnchorKind, type Payload } from './policy';

const uuid=z.string().regex(/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/u);
const base={epoch:z.uuid(),requestId:uuid,confirm:z.literal(true),expectedVersion:uuid.nullable()};
const day={day:z.iso.date(),timeZone:z.string().min(1).max(100)};
const slot={...day,slot:z.number().int().min(0).max(2)};
const title=z.string().trim().min(1).max(240);
const tags=z.array(uuid).max(50).refine(values=>new Set(values).size===values.length);
export const structuredAction=z.discriminatedUnion('action',[
  z.strictObject({...base,...slot,action:z.literal('set_three_thing_title'),title:z.string().trim().max(240)}),
  z.strictObject({...base,...slot,action:z.literal('set_three_thing_done'),checked:z.boolean()}),
  z.strictObject({...base,action:z.literal('add_checklist_item'),id:uuid,kind:z.enum(['checkbox','number']),title}),
  z.strictObject({...base,action:z.literal('rename_checklist_item'),id:uuid,title}),
  z.strictObject({...base,action:z.literal('archive_checklist_item'),id:uuid}),
  z.strictObject({...base,...day,action:z.literal('set_checklist_checked'),itemID:uuid,expectedItemVersion:uuid,checked:z.boolean()}),
  z.strictObject({...base,...day,action:z.literal('set_checklist_number'),itemID:uuid,expectedItemVersion:uuid,value:z.number().finite().nullable()}),
  z.strictObject({...base,action:z.literal('update_session_metadata'),id:uuid,intent:z.string().trim().max(240),projectID:uuid.nullable(),tagIDStrings:tags}),
  z.strictObject({...base,action:z.literal('update_distraction_metadata'),id:uuid,tagIDStrings:tags,
    kind:z.enum(['message','notification','person','meeting','email','wanderingThought','rabbitHole','socialFeed','entertainment','otherWork','chore','bodily','environment','other']).optional(),handled:z.boolean()}),
  z.strictObject({...base,action:z.literal('save_actual_entry'),id:uuid,title,start:z.iso.datetime({offset:true}),end:z.iso.datetime({offset:true}),privateDeletionProtected:z.literal(true).optional()}),
  z.strictObject({...base,expectedVersion:uuid,action:z.literal('delete_actual_entry'),id:uuid,preservePrivate:z.literal(true).optional()}),
  z.strictObject({...base,action:z.literal('save_time_log'),id:uuid,title,start:z.iso.datetime({offset:true}),end:z.iso.datetime({offset:true}).nullable(),
    kindRaw:z.enum(['focus','routine','commitment','rest','enjoyment']),projectID:uuid.nullable(),expectedReviewVersion:uuid.nullable(),privateDeletionProtected:z.literal(true).optional()}),
  z.strictObject({...base,expectedVersion:uuid,action:z.literal('delete_time_log'),id:uuid,preservePrivate:z.literal(true).optional()}),
  z.strictObject({...base,action:z.literal('save_preferences'),id:uuid,appearanceRaw:z.enum(['system','light','dark']),
    timetableStartHour:z.number().int().min(0).max(23),timetableEndHour:z.number().int().min(1).max(24),
    timetableShowsLivedTrace:z.boolean(),timetableDimsFinished:z.boolean()}),
  z.strictObject({...base,action:z.literal('set_planner_preference'),id:z.enum(['timetableHourHeight','timetableGridMinutes','plannerReminderLeadMinutes']),value:z.number().finite()}),
  z.strictObject({...base,action:z.literal('save_planner_check_in'),id:uuid,expectedBlockVersion:uuid,outcome:z.enum(['Successful','Unsuccessful'])}),
]);
type Action=z.infer<typeof structuredAction>;
type Row=HostedRecord<AnchorKind>;
function conflict():never {throw new HostedJournalError('conflict','The selected record changed. Read its current version first.');}
function protectedRecord():never {throw new HostedJournalError('protected_record','This operation requires native handling.');}
function localDay(now:number,timeZone:string) {
  try {
    const parts=new Intl.DateTimeFormat('en-US',{timeZone,year:'numeric',month:'2-digit',day:'2-digit'}).formatToParts(now);
    const get=(type:string)=>parts.find(part=>part.type===type)?.value;
    const result=`${get('year')}-${get('month')}-${get('day')}`;
    if(!z.iso.date().safeParse(result).success)throw new Error();
    return result;
  } catch {throw new HostedJournalError('invalid_input','Invalid local date or time zone.');}
}
function plusDay(day:string,delta:number){return new Date(Date.parse(day+'T00:00:00Z')+delta*86_400_000).toISOString().slice(0,10);}

/** Safe structured planner/history commands. Private reflection content, text
 * checklist items and blocker explanations remain in the native domain. */
export class AnchorHostedStructured {
  constructor(private readonly store:HostedStore<AnchorKind>,private readonly clock:()=>number){}
  async execute(principal:HostedPrincipal,raw:unknown,authorize:ReplicaAuthorization,allowPrivatePreservation=false) {
    const parsed=structuredAction.safeParse(raw);
    if(!parsed.success)throw new HostedJournalError('invalid_input','Invalid Anchor journal operation.');
    const input=parsed.data,now=this.clock();
    if('preservePrivate' in input&&input.preservePrivate&&!allowPrivatePreservation) protectedRecord();
    return this.store.mutate(principal,async owner=>{if(owner.epoch!==input.epoch||owner.state!=='active')conflict();await authorize(owner);},
      // Share request namespace with planner/metadata commands. One request
      // identity cannot be replayed as a different kind of write.
      `anchor:request:${input.requestId}`,raw,async owner=>{
        const writes=await this.plan(owner,input,now,allowPrivatePreservation);
        return {writes,result:{state:'applied' as const,records:writes.map(write=>write.record),sequence:owner.sequence+writes.length}};
      });
  }
  private write<K extends AnchorKind>(kind:K,id:string,data:Payload<K>|null,prior:Row|null,now:number) {
    const record={kind,id,payload:data===null?null:JSON.stringify(data)};
    anchorPolicy.validate(record);return newRecord(record,prior,now);
  }
  private async exact<K extends AnchorKind>(owner:Owner,kind:K,id:string,expected:string|null) {
    const record=await this.store.read(owner,kind,id);
    if((record?.version??null)!==expected)conflict();
    return {record,data:record?parsePayload({...record,kind}):null};
  }
  private async live<K extends AnchorKind>(owner:Owner,kind:K,id:string) {
    const record=await this.store.read(owner,kind,id);
    if(!record?.payload)throw new HostedJournalError('reference_missing','The selected record is missing.');
    return {record,data:parsePayload({...record,kind})!};
  }
  private async checklist(owner:Owner) {
    let after={kind:'',id:''};const result:{record:Row;data:Payload<'checklistItem'>}[]=[];
    do {
      const page=await this.store.scanPage(owner,after,['checklistItem']);if(!page.length)break;
      for(const row of page)if(row.payload!==null)result.push({record:row,data:parsePayload({...row,kind:'checklistItem'})!});
      after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
    }while(true);
    return result;
  }
  private async validateTags(owner:Owner,next:string[],previous:string[]) {
    for(const id of next)if(!previous.includes(id)&&(await this.live(owner,'savedTag',id)).data.archivedAt)protectedRecord();
  }
  private async plan(owner:Owner,input:Action,now:number,allowPrivatePreservation:boolean):Promise<RecordWrite<AnchorKind>[]> {
    if(input.action==='set_three_thing_title'||input.action==='set_three_thing_done') {
      const today=localDay(now,input.timeZone);
      if(input.action==='set_three_thing_done'?input.day!==today:input.day!==today&&input.day!==plusDay(today,1))protectedRecord();
      const id=`${input.day}/${input.slot}`,prior=await this.exact(owner,'threeThing',id,input.expectedVersion);
      if(input.action==='set_three_thing_done') {
        if(!prior.data)protectedRecord();
        if(prior.data.isDone===input.checked)return [];
        return [this.write('threeThing',id,{...prior.data,isDone:input.checked},prior.record,now)];
      }
      if((prior.data?.title??'')===input.title)return [];
      if(input.title)await assertNewQuarterItem(owner,this.store,input.requestId);
      // A changed title is a replacement priority with a distinct stable UUID
      // and reset completion, matching native ThreeThings behavior.
      const writes=[this.write('threeThing',id,input.title?{day:input.day,slot:input.slot,thingID:input.requestId,title:input.title,isDone:false}:null,prior.record,now)];
      if(prior.data) {
        const oldLink=await this.store.read(owner,'quarterGoalAssignment',prior.data.thingID);
        if(oldLink?.payload) {
          if(parsePayload({...oldLink,kind:'quarterGoalAssignment'})!.itemKind!=='threeThing')protectedRecord();
          writes.push(this.write('quarterGoalAssignment',prior.data.thingID,null,oldLink,now));
        }
      }
      return writes;
    }
    if(input.action==='add_checklist_item'||input.action==='rename_checklist_item'||input.action==='archive_checklist_item') {
      const prior=await this.exact(owner,'checklistItem',input.id,input.expectedVersion);
      if(input.action==='add_checklist_item') {
        if(prior.record)conflict();
        await assertNewQuarterItem(owner,this.store,input.id);
        const items=await this.checklist(owner),rank=items.reduce((maximum,item)=>Math.max(maximum,item.data.rank),-1)+1;
        return [this.write('checklistItem',input.id,{title:input.title,kind:input.kind,rank,archived:false},null,now)];
      }
      if(!prior.data||prior.data.archived)protectedRecord();
      if(input.action==='archive_checklist_item')return [this.write('checklistItem',input.id,{...prior.data,archived:true},prior.record,now)];
      const items=await this.checklist(owner),old=prior.data.title.toLowerCase(),replacement=input.title.toLowerCase();
      const sameKind=items.filter(item=>item.data.kind===prior.data!.kind&&item.record.id!==input.id);
      if(old!==replacement&&sameKind.some(item=>item.data.title.toLowerCase()===replacement))protectedRecord();
      const writes=[this.write('checklistItem',input.id,{...prior.data,title:input.title},prior.record,now)];
      if(!sameKind.some(item=>!item.data.archived&&item.data.title.toLowerCase()===old)) {
        for(const item of sameKind)if(item.data.archived&&item.data.title.toLowerCase()===old)writes.push(this.write('checklistItem',item.record.id,{...item.data,title:input.title},item.record,now));
      }
      return writes;
    }
    if(input.action==='set_checklist_checked'||input.action==='set_checklist_number') {
      const today=localDay(now,input.timeZone);
      if(input.day!==today&&input.day!==plusDay(today,-1))protectedRecord();
      const item=await this.live(owner,'checklistItem',input.itemID);
      if(item.record.version!==input.expectedItemVersion)conflict();
      const readingKind=input.action==='set_checklist_checked'?'checkbox':'number';
      if(item.data.archived||item.data.kind!==readingKind)protectedRecord();
      const id=`${input.itemID}/${input.day}`;
      if(input.action==='set_checklist_checked') {
        const prior=await this.exact(owner,'checklistCheck',id,input.expectedVersion);
        const next=input.checked?{itemID:input.itemID,day:input.day,checked:true}:null;
        if(JSON.stringify(prior.data)===JSON.stringify(next))return [];
        return [this.write('checklistCheck',id,next,prior.record,now)];
      }
      const prior=await this.exact(owner,'checklistNumber',id,input.expectedVersion);
      const next=input.value===null?null:{itemID:input.itemID,day:input.day,value:input.value};
      if(JSON.stringify(prior.data)===JSON.stringify(next))return [];
      return [this.write('checklistNumber',id,next,prior.record,now)];
    }
    if(input.action==='update_session_metadata') {
      const prior=await this.exact(owner,'focusSession',input.id,input.expectedVersion);
      if(!prior.data||prior.data.stateRaw!=='finished')protectedRecord();
      if(input.projectID&&input.projectID!==prior.data.projectID&&(await this.live(owner,'project',input.projectID)).data.archivedAt)protectedRecord();
      await this.validateTags(owner,input.tagIDStrings,prior.data.tagIDStrings);
      return [this.write('focusSession',input.id,{...prior.data,intent:input.intent,projectID:input.projectID,tagIDStrings:input.tagIDStrings},prior.record,now)];
    }
    if(input.action==='update_distraction_metadata') {
      const prior=await this.exact(owner,'distraction',input.id,input.expectedVersion);
      if(!prior.data?.sessionID) protectedRecord();
      await this.live(owner,'focusSession',prior.data.sessionID);
      await this.validateTags(owner,input.tagIDStrings,prior.data.tagIDStrings);
      const data={...prior.data,tagIDStrings:input.tagIDStrings,handledAt:input.handled?(prior.data.handledAt??new Date(now).toISOString()):null};
      if(input.kind){data.kindRaw=input.kind;data.kindConfidence=1;data.kindIsUserSet=true;}
      return [this.write('distraction',input.id,data,prior.record,now)];
    }
    if(input.action==='save_actual_entry') {
      const prior=await this.exact(owner,'actualEntry',input.id,input.expectedVersion);
      if(prior.record&&!prior.data)protectedRecord();
      if(Date.parse(input.end)<=Date.parse(input.start)||Date.parse(input.end)>now+60_000)throw new HostedJournalError('invalid_input','Invalid recorded time interval.');
      // Existing Review copies keep their separate linkage; private reflection
      // text is never accepted by this action or overwritten by a hosted edit.
      const protectedDeletion=input.privateDeletionProtected===true||(prior.data?prior.data.privateDeletionProtected!==false:false);
      const plan=await this.store.read(owner,'planBlock',input.id);
      const block=plan?.payload?parsePayload({...plan,kind:'planBlock'})!:null;
      const sourcePlanID=prior.data?.sourcePlanID??(block&&!block.isUnplannedTimeLog?input.id:null);
      const sourceSessionID=prior.data?.sourceSessionID??(sourcePlanID===input.id?block?.sessionID??undefined:undefined);
      if(sourceSessionID&&!prior.data?.sourceSessionID) {
        const session=await this.live(owner,'focusSession',sourceSessionID);
        if(session.data.stateRaw!=='finished')protectedRecord();
      }
      if(sourceSessionID)await assertUnambiguousSessionLink(owner,this.store,input.id,sourceSessionID);
      return [this.write('actualEntry',input.id,{title:input.title,start:input.start,end:input.end,sourcePlanID,
        ...(sourceSessionID?{sourceSessionID}:{}),privateDeletionProtected:protectedDeletion},prior.record,now)];
    }
    if(input.action==='delete_actual_entry') {
      const prior=await this.exact(owner,'actualEntry',input.id,input.expectedVersion);
      if(!prior.data) protectedRecord();
      if(prior.data.privateDeletionProtected!==false&&!(allowPrivatePreservation&&input.preservePrivate===true)) protectedRecord();
      // The native applier retains private reflection revisions separately
      // before consuming this safe-projection tombstone.
      return [this.write('actualEntry',input.id,null,prior.record,now)];
    }
    if(input.action==='save_time_log'||input.action==='delete_time_log') {
      return this.planTimeLog(owner,input,now,allowPrivatePreservation);
    }
    if(input.action==='save_preferences') return this.savePreferences(owner,input,now);
    if(input.action==='set_planner_preference') {
      const allowed={timetableHourHeight:[44,56,84],timetableGridMinutes:[5,10,15,30],plannerReminderLeadMinutes:[-1,0,1,5,10,15,30]};
      if(!allowed[input.id].includes(input.value)) throw new HostedJournalError('invalid_input','Unsupported planner preference value.');
      const prior=await this.exact(owner,'plannerPreference',input.id,input.expectedVersion);
      if(prior.data?.value===input.value) return [];
      return [this.write('plannerPreference',input.id,{value:input.value},prior.record,now)];
    }
    const block=await this.live(owner,'planBlock',input.id);
    if(block.record.version!==input.expectedBlockVersion)conflict();
    const prior=await this.exact(owner,'plannerCheckIn',input.id,input.expectedVersion);
    if(prior.data?.outcome==='Blocked')protectedRecord();
    return [this.write('plannerCheckIn',input.id,{title:block.data.title,plannedStart:block.data.plannedStart,outcome:input.outcome},prior.record,now)];
  }

  private async savePreferences(owner:Owner,input:Extract<Action,{action:'save_preferences'}>,now:number) {
    if(input.timetableStartHour>=input.timetableEndHour) throw new HostedJournalError('invalid_input','The timetable end must follow its start.');
    let latest:{record:Row;data:Payload<'preferences'>}|null=null,after={kind:'',id:''};
    for(;;) {
      const page=await this.store.scanPage(owner,after,['preferences']);if(!page.length)break;
      for(const record of page) {
        if(record.payload===null)continue;
        const data=parsePayload({...record,kind:'preferences'})!;
        const at=Date.parse(data.updatedAt),current=latest?Date.parse(latest.data.updatedAt):-Infinity;
        if(at>current||at===current&&record.id>(latest?.record.id??''))latest={record,data};
      }
      after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
    }
    const prior=await this.exact(owner,'preferences',input.id,input.expectedVersion);
    if(latest?latest.record.id!==input.id:prior.record!==null) conflict();
    const updatedAt=new Date(Math.max(now,latest?Date.parse(latest.data.updatedAt)+1:now)).toISOString();
    return [this.write('preferences',input.id,{appearanceRaw:input.appearanceRaw,timetableStartHour:input.timetableStartHour,
      timetableEndHour:input.timetableEndHour,timetableShowsLivedTrace:input.timetableShowsLivedTrace,timetableDimsFinished:input.timetableDimsFinished,updatedAt},prior.record,now)];
  }

  private async planTimeLog(owner:Owner,input:Extract<Action,{action:'save_time_log'|'delete_time_log'}>,now:number,allowPrivatePreservation:boolean) {
    const prior=await this.exact(owner,'planBlock',input.id,input.expectedVersion);
    if(prior.record&&(!prior.data||!prior.data.isUnplannedTimeLog||prior.data.sessionID||prior.data.templateID||
      prior.data.templateOccurrenceDay||prior.data.integrationProtection!=='none')) protectedRecord();
    if(input.action==='delete_time_log') {
      if(!prior.data) protectedRecord();
      if(prior.data.privateDeletionProtected!==false&&!(allowPrivatePreservation&&input.preservePrivate===true)) protectedRecord();
      // A Review copy is independent. Leave it intact, including its private
      // overlay, when the user's timetable log is removed.
      return [this.write('planBlock',input.id,null,prior.record,now)];
    }
    if(!prior.record&&await isRemovedPlanID(owner,this.store,input.id))protectedRecord();
    const start=Date.parse(input.start),end=input.end===null?null:Date.parse(input.end);
    if(end===null?start>now:end<=start||end>now+60_000) throw new HostedJournalError('invalid_input','Invalid recorded time interval.');
    if(input.projectID && (await this.live(owner,'project',input.projectID)).data.archivedAt) protectedRecord();
    const linked=await this.store.read(owner,'actualEntry',input.id);
    if((linked?.version??null)!==input.expectedReviewVersion) conflict();
    if(!prior.data&&linked) conflict();
    const timestamp=new Date(now).toISOString();
    const next:Payload<'planBlock'>={title:input.title,plannedStart:prior.data?.plannedStart??input.start,
      plannedSeconds:prior.data?.plannedSeconds??Math.max(60,Math.trunc(((end??now)-start)/1000)),
      kindRaw:input.kindRaw,flexibilityRaw:prior.data?.flexibilityRaw??'flexible',stateRaw:end===null?'inProgress':'completed',
      createdAt:prior.data?.createdAt??timestamp,updatedAt:timestamp,projectID:input.projectID,templateID:null,
      templateOccurrenceDay:null,isTemplateOverride:false,sessionID:null,actualStartedAt:input.start,actualEndedAt:input.end,
      isUnplannedTimeLog:true,integrationProtection:'none',privateDeletionProtected:input.privateDeletionProtected===true||(prior.data?prior.data.privateDeletionProtected!==false:false)};
    const writes:RecordWrite<AnchorKind>[]=[this.write('planBlock',input.id,next,prior.record,now)];
    if(prior.data&&linked?.payload&&input.end!==null) {
      const previous=parsePayload({...linked,kind:'actualEntry'})!;
      // A native private note draft can be copied to an ended Review entry.
      // Protect that entry in the same commit before the device applies it.
      writes.push(this.write('actualEntry',input.id,{...previous,title:prior.data.title===input.title?previous.title:input.title,
        start:input.start,end:input.end,privateDeletionProtected:input.privateDeletionProtected===true||previous.privateDeletionProtected!==false},linked,now));
    }
    return writes;
  }
}
