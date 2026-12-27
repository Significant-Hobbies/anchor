import { z } from 'zod';

export const quarterID = '2027Q1';
export const quarterUUID = z.uuid().regex(/^[a-f0-9-]+$/u);
export const quarterPillar = z.union([z.enum(['pay','learning','fitness','relationships','personal']), quarterUUID]);
export const quarterLink = z.enum(['goal','pillar','unrelated','review']);
export const quarterSource = z.enum(['actualEntry','focusSession','planBlock','threeThing','checklistItem']);
export const quarterBasis = z.string().regex(/^[a-f0-9]{64}$/u);
export const quarterItem = z.enum(['threeThing','checklistItem']);
const day = z.iso.date();
const iso = z.iso.datetime({offset:true});
const goalName = z.string().max(240).nullable();
const goalText = z.string().max(10_000);

export const presetNames: Record<string,string> = {pay:'Pay',learning:'Learning',fitness:'Fitness',relationships:'Relationships',personal:'Personal life'};
export function normalizedGoalName(pillarID:string,name:string|null) {
  return (name ?? presetNames[pillarID] ?? '').toLowerCase().trim().split(/\s+/u).join(' ');
}
export const goalGroup = z.enum(['wealth','health','relationships','personalFulfillment']);
export const associationID=z.union([quarterPillar,goalGroup]);
const linkFields = {link:quarterLink,pillarID:associationID.nullable(),goalGeneration:quarterUUID.nullable()};
export const pillarLimit = 3;
export function groupOf(goal:{pillarID:string;group?:z.infer<typeof goalGroup>}) {
  if(goal.group)return goal.group;
  switch(goal.pillarID) {
    case 'pay': case 'learning': return 'wealth';
    case 'fitness': return 'health';
    case 'relationships': return 'relationships';
    default: return 'personalFulfillment';
  }
}
export function singleLineGoal(value:{name:string|null;outcome:string}) {
  return !/[\n-\r\u0085\u2028\u2029]/u.test((value.name??'')+value.outcome);
}
export const goalFields = {group:goalGroup.optional(),pillarID:quarterPillar,name:goalName,outcome:goalText,commitment:goalText};
export function validGoalDefinition(value:{pillarID:string;name:string|null;outcome:string}) {
  const name=normalizedGoalName(value.pillarID,value.name);
  return name.length>0 && !['needs review','no goal','untagged','automatic'].includes(name) && value.outcome.trim().length>0;
}
export function validLink(value:{link:string;pillarID:string|null;goalGeneration:string|null}) {
  if(value.link==='pillar')return goalGroup.safeParse(value.pillarID).success&&value.goalGeneration===null;
  if(value.link==='goal')return quarterPillar.safeParse(value.pillarID).success&&value.goalGeneration!==null;
  return value.pillarID===null&&value.goalGeneration===null;
}

/** These are the shared safe records only. Title-matching rules and private
 * checklist text never have a hosted record kind. */
export const quarterSchemas = {
  quarterGoal:z.strictObject({quarter:z.literal(quarterID),...goalFields,generation:quarterUUID}).refine(validGoalDefinition),
  quarterGoalAssignment:z.strictObject({itemKind:quarterItem,itemID:quarterUUID,...linkFields}).refine(validLink),
  quarterGoalPreference:z.strictObject({enabled:z.boolean()}),
  quarterActivityAttribution:z.strictObject({sourceKind:quarterSource,sourceID:quarterUUID,sourceVersion:quarterUUID.nullable(),
    basisVersion:quarterBasis.nullable(),...linkFields,derivedAt:iso}).refine(value=>validLink(value)&&((value.sourceVersion===null)===(value.basisVersion===null))),
  routineOccurrenceExclusion:z.strictObject({templateID:quarterUUID,day,removedBlockIDs:z.array(quarterUUID).max(500).refine(values=>new Set(values).size===values.length)}),
  planRemoval:z.strictObject({blockID:quarterUUID}),
} as const;

export type QuarterKind = keyof typeof quarterSchemas;
export function quarterKey(kind:QuarterKind,id:string):boolean {
  if(kind==='quarterGoal') {
    const [quarter,pillar,extra]=id.split('/');
    return extra===undefined&&quarter===quarterID&&quarterPillar.safeParse(pillar).success;
  }
  if(kind==='quarterGoalPreference')return id==='automaticReview';
  if(kind==='quarterActivityAttribution') {
    const [source,sourceID,extra]=id.split('/');
    return extra===undefined&&quarterSource.safeParse(source).success&&quarterUUID.safeParse(sourceID).success;
  }
  if(kind==='routineOccurrenceExclusion') {
    const [templateID,date,extra]=id.split('/');
    return extra===undefined&&quarterUUID.safeParse(templateID).success&&day.safeParse(date).success;
  }
  return quarterUUID.safeParse(id).success;
}

export function quarterIdentity(kind:QuarterKind,id:string,raw:unknown):boolean {
  switch(kind) {
    case 'quarterGoal':return id===`${quarterID}/${(raw as z.infer<typeof quarterSchemas.quarterGoal>).pillarID}`;
    case 'quarterGoalAssignment':return id===(raw as z.infer<typeof quarterSchemas.quarterGoalAssignment>).itemID;
    case 'quarterActivityAttribution': {
      const data=raw as z.infer<typeof quarterSchemas.quarterActivityAttribution>;
      return id===`${data.sourceKind}/${data.sourceID}`;
    }
    case 'routineOccurrenceExclusion': {
      const data=raw as z.infer<typeof quarterSchemas.routineOccurrenceExclusion>;
      return id===`${data.templateID}/${data.day}`;
    }
    case 'planRemoval':return id===(raw as z.infer<typeof quarterSchemas.planRemoval>).blockID;
    case 'quarterGoalPreference':return true;
  }
}
