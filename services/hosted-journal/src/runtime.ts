import { z } from 'zod';
import { HostedJournalError, JournalCipher, authorityResult, type HostedPrincipal,
  type Owner, type ReplicaAuthorization } from 'significant-hobbies-hub/hosted-journal';
import { AnchorHostedJournal } from './journal';
import { kinds, parsePayload } from './policy';
import { verifyAnchorGrant, type TestJwks } from './auth0';
import { quarterReadNames } from './quarter-review';
import { calendarNames, calendarStatus, calendarClaim, calendarApply, calendarRemove, calendarRelease } from './calendar';

export type AnchorHostedBindings = {
  HOSTED_JOURNAL_DB?: D1Database;
  HOSTED_JOURNAL_KEYS?: string;
  HOSTED_JOURNAL_MODE?: string;
  HOSTED_JOURNAL_QUALIFICATION_SUBJECT?: string;
  HOSTED_JOURNAL_QUALIFICATION_APPLE_PIN?: string;
  AUTH0_ISSUER?: string;
  AUTH0_MCP_AUDIENCE?: string;
};
const key = z.string().regex(/^[a-f0-9]{64}$/u);
const revision=z.number().int().safe().min(1);
const epoch=z.uuid();
const ownerSchema=z.strictObject({issuer:z.string(),subject:z.string().regex(/^google-oauth2\|[A-Za-z0-9._-]{3,256}$/u), appleOwnerFingerprint:key});
const keyId=z.string().regex(/^[A-Za-z0-9_-]{1,50}$/u);
const keyRing=z.strictObject({current:keyId,keys:z.record(keyId,z.string().regex(/^[A-Za-z0-9_-]{43}$/u))});
const grant=z.strictObject({deviceId:key,nativeRevision:revision,epoch});
const nativeRecord={kind:z.enum(kinds),id:z.string().min(1).max(128),payload:z.string().max(100_000).nullable()};
const stage=z.strictObject({grant,epoch,requestId:z.uuid(),records:z.array(z.strictObject({...nativeRecord,sourceModifiedAt:z.number().int().safe()})).min(1).max(20)});
const activate=z.strictObject({grant,epoch,count:z.number().int().min(1).max(20_000),digest:key});
const commit=z.strictObject({grant,epoch,requestId:z.uuid(),mutations:z.array(z.strictObject({...nativeRecord,expectedVersion:z.uuid().nullable()})).min(1).max(20)});
const changes=z.strictObject({grant,epoch,cursor:z.number().int().safe().nonnegative(),limit:z.number().int().min(1).max(20)});
const semantic=z.strictObject({grant,epoch,name:z.enum(['anchor_hosted_execute','anchor_hosted_timer_command','anchor_hosted_timer_status','anchor_hosted_list_records','anchor_hosted_get_planner_day',...quarterReadNames,...calendarNames]),arguments:z.record(z.string(),z.unknown())});
const terminal=z.strictObject({grant,epoch,confirm:z.literal(true)});
const authorizeMcp=z.strictObject({grant,epoch,expectedConsentRevision:revision,confirm:z.literal(true)});
const erase=z.strictObject({grant,epoch,confirm:z.literal(true),sequence:z.number().int().safe().nonnegative(),count:z.number().int().min(0).max(20_000),digest:key});
const bearer=z.string().min(1).max(16_384);
const tool=z.strictObject({epoch,consentRevision:revision,authorization:bearer,name:z.enum([
  'anchor_hosted_get_record','anchor_hosted_list_records','anchor_hosted_execute','anchor_hosted_timer_status','anchor_hosted_timer_command','anchor_hosted_get_planner_day','anchor_hosted_get_analytics',
  ...quarterReadNames,
]),arguments:z.record(z.string(),z.unknown())});
const messages: Record<string,string> = {
  invalid_input:'Invalid hosted Anchor request.',invalid_record:'The record does not match the approved Anchor schema.',
  unavailable:'Hosted Anchor service is unavailable.',account_mismatch:'Verify the linked account.',not_found:'The hosted record or authority was not found.',
  conflict:'The hosted Anchor journal changed. Read its current state before retrying.',consent_changed:'The hosted Anchor grant changed.',
  insufficient_scope:'The operation requires write access.',protected_record:'The selected record requires native handling.',
  reference_missing:'The selected record is missing.',device_limit:'Revoke an unused native replica first.',
  too_many_records:'The journal exceeds the supported record limit.',execution_unconfirmed:'Retry the exact same request to confirm its outcome.',
};

function parse<T>(schema:z.ZodType<T>,raw:unknown):T {
  const input=schema.safeParse(raw);
  if (!input.success) throw new HostedJournalError('invalid_input',messages.invalid_input!);
  return input.data;
}

async function cipher(raw:string) {
  const config=keyRing.parse(JSON.parse(raw));
  const entries=Object.entries(config.keys);
  if(!entries.length||entries.length>10||!Object.hasOwn(config.keys,config.current))throw new Error('Invalid hosted keyring');
  const keys=await Promise.all(entries.map(async([id,value])=>{
    const bytes=Uint8Array.from(atob(value.replaceAll('-','+').replaceAll('_','/')+'='),character=>character.charCodeAt(0));
    if(bytes.length!==32)throw new Error('Invalid hosted key');
    return [id,await crypto.subtle.importKey('raw',bytes,'AES-GCM',false,['encrypt','decrypt'])] as const;
  }));
  return new JournalCipher(config.current,new Map(keys));
}

/** Private binding only. The companion verifies the signed per-device
 * request or scoped MCP grant, sets its durable legacy-writer fence before
 * preparation and passes the exact verified principal. This runtime adds an
 * independent qualification pin, owner/epoch checks and typed authorization. */
export class AnchorHostedRuntime {
  private service?:Promise<AnchorHostedJournal>;
  constructor(private readonly env:AnchorHostedBindings,private readonly testKeys?:TestJwks) {}

  private allowed(principal:HostedPrincipal,control:boolean) {
    const parsed=ownerSchema.safeParse(principal);
    return parsed.success&&(control||this.env.HOSTED_JOURNAL_MODE==='qualification')&&
      parsed.data.issuer===this.env.AUTH0_ISSUER&&parsed.data.subject===this.env.HOSTED_JOURNAL_QUALIFICATION_SUBJECT&&
      parsed.data.appleOwnerFingerprint===this.env.HOSTED_JOURNAL_QUALIFICATION_APPLE_PIN&&Boolean(this.env.HOSTED_JOURNAL_DB&&this.env.HOSTED_JOURNAL_KEYS&&this.env.AUTH0_MCP_AUDIENCE);
  }
  private async journal() {
    if (!this.env.HOSTED_JOURNAL_DB||!this.env.HOSTED_JOURNAL_KEYS) throw new HostedJournalError('unavailable',messages.unavailable!);
    return this.service??=(async()=>new AnchorHostedJournal(this.env.HOSTED_JOURNAL_DB!,await cipher(this.env.HOSTED_JOURNAL_KEYS!)))();
  }
  private async run<T>(principal:HostedPrincipal,control:boolean,action:(journal:AnchorHostedJournal)=>Promise<T>) {
    if (!this.allowed(principal,control)) return {ok:false as const,error:{code:'unavailable',message:messages.unavailable!}};
    try {return {ok:true as const,data:await action(await this.journal())};}
    catch(error) {
      const code=error instanceof HostedJournalError&&Object.hasOwn(messages,error.code)?error.code:'unavailable';
      return {ok:false as const,error:{code,message:messages[code]!}};
    }
  }
  private authorization(journal:AnchorHostedJournal,proof:z.infer<typeof grant>,requestedEpoch:string) {
    if(proof.epoch!==requestedEpoch)throw new HostedJournalError('consent_changed',messages.consent_changed!);
    return journal.grants.authorize(proof.deviceId,proof.epoch,proof.nativeRevision);
  }
  private fence(owner:Owner,requestedEpoch:string) {
    if(owner.epoch!==requestedEpoch)throw new HostedJournalError('conflict',messages.conflict!);
  }
  prepare(principal:HostedPrincipal,input:unknown) {
    return this.run(principal,false,journal=>journal.grants.prepare(principal,input,()=>{}));
  }
  authority(principal:HostedPrincipal,input:unknown={}) {
    return this.run(principal,true,async journal=>{
      const {deviceId}=parse(z.strictObject({deviceId:key.optional()}),input);
      return deviceId?journal.grants.status(principal,deviceId,()=>{}):journal.authority(principal,()=>{});
    });
  }
  changeReplica(principal:HostedPrincipal,input:unknown) {
    // A revoke can remain available while the owner pauses hosted writes.
    // New and replacement identities require the owner qualification switch.
    const control=typeof input==='object'&&input!==null&&'operation' in input&&input.operation==='revoke';
    return this.run(principal,control,journal=>journal.grants.change(principal,input,()=>{}));
  }
  stage(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,false,journal=>{
      const {grant:proof,...input}=parse(stage,raw);
      for(const record of input.records)if(record.kind==='quarterActivityAttribution'&&record.payload!==null&&
        parsePayload({...record,kind:'quarterActivityAttribution'})!.sourceVersion!==null) {
        throw new HostedJournalError('invalid_record',messages.invalid_record!);
      }
      return journal.replica.stage(principal,input,this.authorization(journal,proof,input.epoch));
    });
  }
  activate(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,false,journal=>{
      const {grant:proof,...input}=parse(activate,raw);
      return journal.replica.activate(principal,input,this.authorization(journal,proof,input.epoch));
    });
  }
  nativeCommit(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,false,journal=>{
      const {grant:proof,...input}=parse(commit,raw);
      return journal.replica.commit(principal,input,this.authorization(journal,proof,input.epoch));
    });
  }
  changes(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,false,async journal=>{
      const {grant:proof,...input}=parse(changes,raw);
      const authorize=this.authorization(journal,proof,input.epoch);
      await journal.timer.status(principal,input.epoch,authorize);
      return journal.replica.changes(principal,input,authorize);
    });
  }
  nativeSemantic(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,false,async journal=>{
      const input=parse(semantic,raw),authorize=this.authorization(journal,input.grant,input.epoch);
      if(Object.hasOwn(input.arguments,'epoch'))throw new HostedJournalError('invalid_input',messages.invalid_input!);
      const args={...input.arguments,epoch:input.epoch};
      if(input.name==='anchor_hosted_timer_status') {
        if(Object.keys(input.arguments).length)throw new HostedJournalError('invalid_input',messages.invalid_input!);
        return journal.timer.status(principal,input.epoch,authorize);
      }
      if(input.name==='anchor_hosted_list_records') {
        // Watch only needs safe legacy focus goal choices, never a new
        // generic native read/export endpoint for all record kinds.
        if(input.arguments.kind!=='goal')throw new HostedJournalError('invalid_input',messages.invalid_input!);
        return journal.list(principal,args,authorize);
      }
      if(input.name==='anchor_hosted_calendar_status')return journal.calendar.status(principal,parse(calendarStatus,args),input.grant.deviceId,authorize);
      if(input.name==='anchor_hosted_calendar_claim')return journal.calendar.claim(principal,parse(calendarClaim,args),input.grant.deviceId,authorize);
      if(input.name==='anchor_hosted_calendar_resolve')return journal.calendar.apply(principal,parse(calendarApply,args),input.grant.deviceId,authorize,true);
      if(input.name==='anchor_hosted_calendar_apply')return journal.calendar.apply(principal,parse(calendarApply,args),input.grant.deviceId,authorize);
      if(input.name==='anchor_hosted_calendar_release')return journal.calendar.release(principal,parse(calendarRelease,args),input.grant.deviceId,authorize);
      if(input.name==='anchor_hosted_calendar_remove')return journal.calendar.remove(principal,parse(calendarRemove,args),authorize);
      if(input.name==='anchor_hosted_get_planner_day') return journal.getPlannerDay(principal,args,authorize);
      if(input.name!=='anchor_hosted_execute'&&input.name!=='anchor_hosted_timer_command')return journal.getQuarter(principal,input.name,args,authorize);
      return input.name==='anchor_hosted_timer_command'?journal.timer.execute(principal,args,authorize):journal.execute(principal,args,authorize,true);
    });
  }
  abort(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,true,async journal=>{
      const input=parse(terminal,raw),owner=await journal.store.authority(principal);
      this.fence(owner,input.epoch);
      if(owner.state==='cancelled'){await journal.store.assertUnchanged(owner);return authorityResult(owner);}
      if(owner.state!=='staging')throw new HostedJournalError('conflict',messages.conflict!);
      await this.authorization(journal,input.grant,input.epoch)(owner);
      await journal.store.abort(owner);
      return authorityResult(await journal.store.authority(principal));
    });
  }
  erase(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,true,async journal=>{
      const input=parse(erase,raw),owner=await journal.store.authority(principal);
      this.fence(owner,input.epoch);
      if(owner.state!=='frozen')await this.authorization(journal,input.grant,input.epoch)(owner);
      return journal.store.eraseActive(owner,{sequence:input.sequence,count:input.count,digest:input.digest});
    });
  }
  authorizeMcp(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,false,async journal=>{
      const input=parse(authorizeMcp,raw),owner=await journal.store.authority(principal);
      await this.authorization(journal,input.grant,input.epoch)(owner);
      return journal.store.grantMcp(owner,input.expectedConsentRevision);
    });
  }
  revokeMcp(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,true,async journal=>{
      const input=parse(z.strictObject({epoch,expectedConsentRevision:revision,authorization:bearer}),raw);
      if(!(await verifyAnchorGrant(principal,input.authorization,this.env,this.testKeys))?.write)throw new HostedJournalError('insufficient_scope',messages.insufficient_scope!);
      const owner=await journal.store.authority(principal);
      this.fence(owner,input.epoch);
      if(owner.mcp_allowed===0){
        if(owner.consent_revision!==input.expectedConsentRevision+1)throw new HostedJournalError('conflict',messages.conflict!);
        await journal.store.assertUnchanged(owner);return authorityResult(owner);
      }
      if(owner.consent_revision!==input.expectedConsentRevision)throw new HostedJournalError('conflict',messages.conflict!);
      await journal.store.revoke(owner,'mcp');
      return authorityResult(await journal.store.authority(principal));
    });
  }
  revokeReplicaMcp(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,true,async journal=>{
      const input=parse(z.strictObject({authorization:bearer,epoch,requestId:key,deviceId:key,expectedNativeRevision:revision}),raw);
      if(!(await verifyAnchorGrant(principal,input.authorization,this.env,this.testKeys))?.write)throw new HostedJournalError('insufficient_scope',messages.insufficient_scope!);
      const {authorization:_authorization,...change}=input;
      return journal.grants.change(principal,{...change,operation:'revoke'},()=>{});
    });
  }
  tool(principal:HostedPrincipal,raw:unknown) {
    return this.run(principal,false,async journal=>{
      const input=parse(tool,raw);
      const grant=await verifyAnchorGrant(principal,input.authorization,this.env,this.testKeys);
      if(!grant||((input.name==='anchor_hosted_execute'||input.name==='anchor_hosted_timer_command')&&!grant.write))throw new HostedJournalError('insufficient_scope',messages.insufficient_scope!);
      const authorize:ReplicaAuthorization=owner=>{
        this.fence(owner,input.epoch);
        if(owner.state!=='active'||owner.mcp_allowed!==1||owner.consent_revision!==input.consentRevision)throw new HostedJournalError('consent_changed',messages.consent_changed!);
      };
      if(Object.hasOwn(input.arguments,'epoch'))throw new HostedJournalError('invalid_input',messages.invalid_input!);
      const args={...input.arguments,epoch:input.epoch};
      switch(input.name){
        case 'anchor_hosted_get_record':return journal.get(principal,args,authorize);
        case 'anchor_hosted_list_records':return journal.list(principal,args,authorize);
        case 'anchor_hosted_get_planner_day':return journal.getPlannerDay(principal,args,authorize);
        case 'anchor_hosted_get_analytics':return journal.getAnalytics(principal,args,authorize);
        case 'anchor_hosted_get_quarter_goal_review':case 'anchor_hosted_list_quarter_review_items':case 'anchor_hosted_get_category_drift':
          return journal.getQuarter(principal,input.name,args,authorize);
        case 'anchor_hosted_execute':return journal.execute(principal,args,authorize);
        case 'anchor_hosted_timer_status':
          if(Object.keys(input.arguments).length)throw new HostedJournalError('invalid_input',messages.invalid_input!);
          return journal.timer.status(principal,input.epoch,authorize);
        case 'anchor_hosted_timer_command':return journal.timer.execute(principal,args,authorize);
      }
    });
  }
}
