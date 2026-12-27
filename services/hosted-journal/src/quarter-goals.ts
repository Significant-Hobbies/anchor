import { z } from 'zod';
import { HostedJournalError, newRecord, sha256, type HostedRecord, type HostedStore,
  type Owner, type RecordWrite } from 'significant-hobbies-hub/hosted-journal';
import { anchorPolicy, parsePayload, type AnchorKind, type Payload } from './policy';
import { quarterID, quarterUUID, quarterPillar, quarterItem, quarterLink, quarterSource, quarterBasis,
  associationID, validLink, goalFields, groupOf, pillarLimit, singleLineGoal, normalizedGoalName, validGoalDefinition } from './quarter-policy';

const base={epoch:z.uuid(),requestId:quarterUUID,confirm:z.literal(true),quarter:z.literal(quarterID)};
const association={pillarID:associationID.nullable(),goalGeneration:quarterUUID.nullable()};
const definition=z.strictObject(goalFields).refine(validGoalDefinition).refine(singleLineGoal);
export const quarterAction=z.discriminatedUnion('action',[
  z.strictObject({...base,action:z.literal('save_quarter_goal'),...goalFields,expectedVersion:quarterUUID.nullable()}).refine(validGoalDefinition).refine(singleLineGoal),
  z.strictObject({...base,action:z.literal('delete_quarter_goal'),pillarID:quarterPillar,expectedVersion:quarterUUID}),
  z.strictObject({...base,action:z.literal('set_quarter_goal_assignment'),itemKind:quarterItem,itemID:quarterUUID,
    expectedVersion:quarterUUID.nullable(),expectedItemVersion:quarterUUID,...association,link:quarterLink.or(z.literal('automatic'))}).refine(validLink),
  z.strictObject({...base,action:z.literal('set_quarter_goal_review'),expectedVersion:quarterUUID.nullable(),enabled:z.boolean()}),
  z.strictObject({...base,action:z.literal('import_quarter_goals'),goals:z.array(definition).min(1).max(12)})
    .refine(value=>new Set(value.goals.map(goal=>goal.pillarID)).size===value.goals.length),
  z.strictObject({...base,action:z.literal('set_quarter_activity_attributions'),items:z.array(z.strictObject({
    sourceKind:quarterSource,sourceID:quarterUUID,sourceVersion:quarterUUID,basisVersion:quarterBasis,link:quarterLink,...association,
    derivedAt:z.iso.datetime({offset:true}),expectedVersion:quarterUUID.nullable(),
  }).refine(validLink)).min(1).max(20)}).refine(value=>new Set(value.items.map(item=>`${item.sourceKind}/${item.sourceID}`)).size===value.items.length),
]);
type Action=z.infer<typeof quarterAction>;
export type QuarterSource=z.infer<typeof quarterSource>;
export type QuarterItem=z.infer<typeof quarterItem>;
type LinkFields=Pick<Payload<'quarterGoalAssignment'>,'link'|'pillarID'|'goalGeneration'>;
type Record=HostedRecord<AnchorKind>;
export type QuarterValue<K extends AnchorKind>={record:Record;data:Payload<K>};
export type GoalValues=Map<string,QuarterValue<'quarterGoal'>>;
export type Attribution={status:'explicit'|'derived'|'missing'|'stale';link:LinkFields['link']|null;pillarID:string|null;goalGeneration:string|null;derivedAt:string|null};

function conflict():never {throw new HostedJournalError('conflict','The quarterly goal record changed. Read its current version.');}
function missing():never {throw new HostedJournalError('reference_missing','The selected quarterly goal or source item is missing.');}
function protectedRecord():never {throw new HostedJournalError('protected_record','This quarterly goal operation requires native handling.');}
function invalid():never {throw new HostedJournalError('invalid_input','The quarterly goal request is invalid.');}
function associationCurrent(value:LinkFields,goals:GoalValues) {
  return value.link!=='goal'||goals.get(value.pillarID!)?.data.generation===value.goalGeneration;
}
function unclassified(status:'missing'|'stale',derivedAt:string|null=null):Attribution {
  return {status,link:null,pillarID:null,goalGeneration:null,derivedAt};
}

/** Quarterly values are intentionally distinct from the older focus metadata
 * Goal entity. Only versioned safe classifications are hosted; the native
 * title correction rules and local model inputs cannot be submitted here. */
export class AnchorHostedQuarterGoals {
  constructor(private readonly store:HostedStore<AnchorKind>) {}

  async *scan<K extends AnchorKind>(owner:Owner,kind:K):AsyncGenerator<QuarterValue<K>> {
    let after={kind:'',id:''};
    for(;;) {
      const page=await this.store.scanPage(owner,after,[kind]); if(!page.length)return;
      for(const record of page)if(record.payload!==null)yield {record,data:parsePayload({...record,kind})!};
      after={kind:page.at(-1)!.kind,id:page.at(-1)!.id};
    }
  }
  async goals(owner:Owner):Promise<GoalValues> {
    const values:GoalValues=new Map();
    for await(const value of this.scan(owner,'quarterGoal')) values.set(value.data.pillarID,value);
    return values;
  }
  async basis(owner:Owner,goals:GoalValues) {
    const rows=[...goals.values()].map(({record})=>`quarterGoal/${record.id}/${record.version}`);
    const preference=await this.store.read(owner,'quarterGoalPreference','automaticReview');
    if(preference?.payload!=null) rows.push(`quarterGoalPreference/automaticReview/${preference.version}`);
    for await(const {record} of this.scan(owner,'goal'))rows.push(`goal/${record.id}/${record.version}`);
    return sha256(rows.sort().join('\n'));
  }
  private async exact<K extends AnchorKind>(owner:Owner,kind:K,id:string,expected:string|null) {
    const record=await this.store.read(owner,kind,id);
    if((record?.version??null)!==expected) conflict();
    return {record,data:record?parsePayload({...record,kind}):null};
  }
  private write<K extends AnchorKind>(kind:K,id:string,data:Payload<K>|null,prior:Record|null,now:number) {
    const record={kind,id,payload:data===null?null:JSON.stringify(data)};
    anchorPolicy.validate(record);
    return newRecord(record,prior,now);
  }

  private async source(owner:Owner,kind:QuarterSource,id:string,priorities?:Map<string,Record>):Promise<Record|null> {
    if(kind==='threeThing') {
      if(priorities)return priorities.get(id)??null;
      for await(const value of this.scan(owner,'threeThing')) if(value.data.thingID===id)return value.record;
      return null;
    }
    const record=await this.store.read(owner,kind,id);
    return record?.payload!=null?record:null;
  }

  private validateName(goals:GoalValues,value:{pillarID:string;name:string|null;outcome:string}) {
    if(!validGoalDefinition(value))invalid();
    const name=normalizedGoalName(value.pillarID,value.name);
    for(const existing of goals.values()) {
      if(existing.data.pillarID!==value.pillarID&&normalizedGoalName(existing.data.pillarID,existing.data.name)===name) conflict();
    }
  }
  // Native clients convert explicit legacy assignments using item-level CAS
  // before moving/deleting a goal. Refuse to orphan any concurrent assignment.
  private async requireMigrated(owner:Owner,goal:Payload<'quarterGoal'>) {
    for await(const {data} of this.scan(owner,'quarterGoalAssignment')) {
      if(data.link==='goal'&&data.pillarID===goal.pillarID&&data.goalGeneration===goal.generation&&
        await this.source(owner,data.itemKind,data.itemID))protectedRecord();
    }
  }

  private validateLink(value:LinkFields,goals:GoalValues) {if(!associationCurrent(value,goals))missing();}

  async plan(owner:Owner,input:Action,now:number,native:boolean):Promise<RecordWrite<AnchorKind>[]> {
    const goals=await this.goals(owner);
    switch(input.action) {
      case 'save_quarter_goal': {
        const id=`${quarterID}/${input.pillarID}`,prior=await this.exact(owner,'quarterGoal',id,input.expectedVersion);
        this.validateName(goals,input);
        const group=input.group??groupOf(prior.data??input);
        if(!prior.data||groupOf(prior.data)!==group) {
          const peers=[...goals.values()].filter(row=>groupOf(row.data)===group);
          if(peers.length>=pillarLimit)conflict();
          if(prior.data)await this.requireMigrated(owner,prior.data);
        }
        const data={quarter:quarterID,group,pillarID:input.pillarID,name:input.name,outcome:input.outcome,
          commitment:input.commitment,generation:prior.data?.generation??crypto.randomUUID()} as const;
        return [this.write('quarterGoal',id,data,prior.record,now)];
      }
      case 'delete_quarter_goal': {
        const id=`${quarterID}/${input.pillarID}`,prior=await this.exact(owner,'quarterGoal',id,input.expectedVersion);
        if(!prior.data) missing();
        await this.requireMigrated(owner,prior.data);
        return [this.write('quarterGoal',id,null,prior.record,now)];
      }
      case 'import_quarter_goals': {
        if(goals.size) conflict();
        const names=new Set<string>(),writes:RecordWrite<AnchorKind>[]=[];
        for(const value of input.goals) {
          const group=groupOf(value);
          if(input.goals.filter(goal=>groupOf(goal)===group).length>pillarLimit)invalid();
          const name=normalizedGoalName(value.pillarID,value.name);
          if(names.has(name))conflict();
          names.add(name);
          const id=`${quarterID}/${value.pillarID}`,prior=await this.store.read(owner,'quarterGoal',id);
          if(prior?.payload!=null)conflict();
          writes.push(this.write('quarterGoal',id,{quarter:quarterID,...value,group,generation:crypto.randomUUID()},prior,now));
        }
        return writes;
      }
      case 'set_quarter_goal_assignment': {
        const item=await this.source(owner,input.itemKind,input.itemID);
        if(!item) missing();
        if(item.version!==input.expectedItemVersion)conflict();
        const prior=await this.exact(owner,'quarterGoalAssignment',input.itemID,input.expectedVersion);
        if(prior.data&&prior.data.itemKind!==input.itemKind)conflict();
        if(input.link==='automatic') {
          return prior.record?[this.write('quarterGoalAssignment',input.itemID,null,prior.record,now)]:[];
        }
        const data={itemKind:input.itemKind,itemID:input.itemID,link:input.link,pillarID:input.pillarID,goalGeneration:input.goalGeneration};
        this.validateLink(data,goals);
        return [this.write('quarterGoalAssignment',input.itemID,data,prior.record,now)];
      }
      case 'set_quarter_goal_review': {
        const prior=await this.exact(owner,'quarterGoalPreference','automaticReview',input.expectedVersion);
        return [this.write('quarterGoalPreference','automaticReview',{enabled:input.enabled},prior.record,now)];
      }
      case 'set_quarter_activity_attributions': {
        if(!native)protectedRecord();
        const basis=await this.basis(owner,goals),writes:RecordWrite<AnchorKind>[]=[];
        const priorities=new Map<string,Record>();
        if(input.items.some(value=>value.sourceKind==='threeThing')) {
          for await(const value of this.scan(owner,'threeThing'))priorities.set(value.data.thingID,value.record);
        }
        for(const value of input.items) {
          const source=await this.source(owner,value.sourceKind,value.sourceID,priorities);
          if(!source)missing();
          if(source.version!==value.sourceVersion||value.basisVersion!==basis)conflict();
          if(Date.parse(value.derivedAt)>now+60_000)invalid();
          this.validateLink(value,goals);
          const id=`${value.sourceKind}/${value.sourceID}`,prior=await this.exact(owner,'quarterActivityAttribution',id,value.expectedVersion);
          const {expectedVersion:_expected,...data}=value;
          writes.push(this.write('quarterActivityAttribution',id,data,prior.record,now));
        }
        return writes;
      }
    }
  }

  async assignmentCurrent(owner:Owner,record:Record,goals:GoalValues) {
    if(record.payload===null)return false;
    const data=parsePayload({...record,kind:'quarterGoalAssignment'})!;
    return associationCurrent(data,goals)&&Boolean(await this.source(owner,data.itemKind,data.itemID));
  }

  /** A typed read checks the exact current source and goal basis. A stored
   * stale label is never reported as an actual goal classification. */
  resolve(sourceKind:QuarterSource,sourceID:string,sourceVersion:string,goals:GoalValues,basis:string,
    assignments:Map<string,QuarterValue<'quarterGoalAssignment'>>,labels:Map<string,QuarterValue<'quarterActivityAttribution'>>) {
    const item=sourceKind==='threeThing'||sourceKind==='checklistItem';
    const assignment=item?assignments.get(sourceID):undefined;
    if(assignment&&assignment.data.itemKind===sourceKind&&associationCurrent(assignment.data,goals)) {
      const {link,pillarID,goalGeneration}=assignment.data;
      return {status:'explicit',link,pillarID,goalGeneration,derivedAt:null} satisfies Attribution;
    }
    const label=labels.get(`${sourceKind}/${sourceID}`)?.data;
    if(!label)return unclassified('missing');
    if(label.sourceVersion!==sourceVersion||label.basisVersion!==basis||!associationCurrent(label,goals)) return unclassified('stale',label.derivedAt);
    const {link,pillarID,goalGeneration,derivedAt}=label;
    return {status:'derived',link,pillarID,goalGeneration,derivedAt} satisfies Attribution;
  }
}
