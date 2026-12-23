import { z } from 'zod';
import { HostedJournalError, authorityResult, type HostedPrincipal, type HostedStore,
  type Owner, type ReplicaAuthorization } from 'significant-hobbies-hub/hosted-journal';
import type { AnchorKind } from './policy';

const key = z.string().regex(/^[0-9a-f]{64}$/u);
const version = z.number().int().safe().min(1);
const base = {epoch:z.uuid(),requestId:key,deviceId:key,expectedNativeRevision:version};
const change = z.discriminatedUnion('operation',[
  z.strictObject({...base,operation:z.literal('add')}),
  z.strictObject({...base,operation:z.literal('revoke')}),
  z.strictObject({...base,operation:z.literal('replace'),replacedDeviceId:key}),
]);
type Change = z.infer<typeof change>;
type Grant = {state:'active'|'revoked'};
type Receipt = {operation:Change['operation'];device_id:string;replaced_device_id:string|null;expected_native_revision:number;native_revision:number};
const authorizedState = (owner:Owner) => owner.state==='staging'||owner.state==='active';
function conflict(): never { throw new HostedJournalError('conflict','The native replica membership changed. Read its current status.'); }
function revoked(): never { throw new HostedJournalError('consent_changed','The native replica grant is no longer current.'); }

/** A companion only calls this boundary after fresh exact Apple proof and
 * explicit membership consent. It never takes a caller-supplied owner ID. */
export class AnchorReplicaGrants {
  constructor(private readonly db:D1Database, private readonly store:HostedStore<AnchorKind>) {}

  private grant(owner:Owner,deviceId:string) {
    return this.db.prepare('SELECT state FROM anchor_replica_grants WHERE owner_id=? AND epoch=? AND device_id=?')
      .bind(owner.owner_id,owner.epoch,deviceId).first<Grant>();
  }

  private receipt(owner:Owner,requestId:string) {
    return this.db.prepare('SELECT operation, device_id, replaced_device_id, expected_native_revision, native_revision FROM anchor_replica_receipts WHERE owner_id=? AND epoch=? AND request_id=?')
      .bind(owner.owner_id,owner.epoch,requestId).first<Receipt>();
  }

  private result(receipt:Receipt,input:Change) {
    if (receipt.operation!==input.operation||receipt.device_id!==input.deviceId||
        receipt.replaced_device_id!==(input.operation==='replace'?input.replacedDeviceId:null)||receipt.expected_native_revision!==input.expectedNativeRevision) conflict();
    return {operation:receipt.operation,deviceId:receipt.device_id,replacedDeviceId:receipt.replaced_device_id,nativeRevision:receipt.native_revision};
  }

  authorize(deviceId:string,epoch:string,nativeRevision:number):ReplicaAuthorization {
    if (!key.safeParse(deviceId).success||!version.safeParse(nativeRevision).success) revoked();
    return async owner=> {
      if (owner.epoch!==epoch||!authorizedState(owner)||!owner.native_allowed||owner.native_revision!==nativeRevision||
          (await this.grant(owner,deviceId))?.state!=='active') revoked();
    };
  }

  /** An interrupted first-grant insert is recoverable by the original
   * migration ID. No replication request is authorized until the grant exists. */
  async prepare(principal:HostedPrincipal,raw:unknown,authorizeFreshProof:()=>void|Promise<void>) {
    const parsed=z.strictObject({migrationId:key,deviceId:key}).safeParse(raw);
    if (!parsed.success) throw new HostedJournalError('invalid_input','Invalid native migration enrollment.');
    await authorizeFreshProof();
    const {migrationId,deviceId}=parsed.data;
    const owner=await this.store.prepare(principal,migrationId);
    const receipt=await this.receipt(owner,migrationId);
    if (receipt) {
      if (receipt.operation!=='add'||receipt.device_id!==deviceId||receipt.replaced_device_id!==null) conflict();
      return this.status(principal,deviceId,authorizeFreshProof);
    }
    if (owner.state!=='staging') conflict();
    const count=await this.db.prepare('SELECT COUNT(*) AS total FROM anchor_replica_grants WHERE owner_id=? AND epoch=?')
      .bind(owner.owner_id,owner.epoch).first<{total:number}>();
    if (count?.total) conflict();
    await this.change(principal,{operation:'add',epoch:owner.epoch,requestId:migrationId,deviceId,expectedNativeRevision:owner.native_revision},authorizeFreshProof);
    return this.status(principal,deviceId,authorizeFreshProof);
  }

  async status(principal:HostedPrincipal,deviceId:string,authorize:ReplicaAuthorization) {
    if (!key.safeParse(deviceId).success) revoked();
    const owner=await this.store.authority(principal); await authorize(owner);
    const grant=await this.grant(owner,deviceId);
    await this.store.assertUnchanged(owner);
    return {...authorityResult(owner),nativeAllowed:authorizedState(owner)&&owner.native_allowed===1&&grant?.state==='active'};
  }

  async change(principal:HostedPrincipal,raw:unknown,authorizeFreshProof:ReplicaAuthorization) {
    const parsed=change.safeParse(raw);
    if (!parsed.success) throw new HostedJournalError('invalid_input','Invalid native replica operation.');
    const input=parsed.data;
    const owner=await this.store.authority(principal);
    if (owner.epoch!==input.epoch||!authorizedState(owner)) conflict();
    await authorizeFreshProof(owner);
    const priorReceipt=await this.receipt(owner,input.requestId);
    if (priorReceipt) { await this.store.assertUnchanged(owner);return this.result(priorReceipt,input); }
    if (owner.native_revision!==input.expectedNativeRevision) conflict();
    const current=await this.grant(owner,input.deviceId);
    if (input.operation==='revoke' ? current?.state!=='active' : current!==null) conflict();
    if (input.operation==='replace'&&(input.replacedDeviceId===input.deviceId||(await this.grant(owner,input.replacedDeviceId))?.state!=='active')) conflict();
    const count=await this.db.prepare("SELECT COUNT(*) AS total FROM anchor_replica_grants WHERE owner_id=? AND epoch=? AND state='active'")
      .bind(owner.owner_id,owner.epoch).first<{total:number}>();
    if (input.operation==='add'&&(count?.total??0)>=8) throw new HostedJournalError('device_limit','Revoke an unused native replica first.');
    const nextRevision=owner.native_revision+1;
    // This NOT NULL subquery makes stale owner/consent/epoch/revision a hard
    // transaction failure, including simultaneous additions on other devices.
    const guard='owner_id=? AND epoch=? AND state=? AND consent_revision=? AND native_revision=?';
    const guardArgs=[owner.owner_id,owner.epoch,owner.state,owner.consent_revision,owner.native_revision] as const;
    const statements=[this.db.prepare(`INSERT INTO anchor_replica_receipts(owner_id,epoch,request_id,operation,device_id,replaced_device_id,expected_native_revision,native_revision)
      VALUES((SELECT owner_id FROM hosted_authorities WHERE ${guard}),?,?,?,?,?,?,?)`)
      .bind(...guardArgs,owner.epoch,input.requestId,input.operation,input.deviceId,input.operation==='replace'?input.replacedDeviceId:null,owner.native_revision,nextRevision)];
    if (input.operation==='replace'||input.operation==='revoke') {
      statements.push(this.db.prepare("UPDATE anchor_replica_grants SET state='revoked' WHERE owner_id=? AND epoch=? AND device_id=? AND state='active'")
        .bind(owner.owner_id,owner.epoch,input.operation==='replace'?input.replacedDeviceId:input.deviceId));
    }
    if (input.operation==='replace'||input.operation==='add') {
      statements.push(this.db.prepare("INSERT INTO anchor_replica_grants(owner_id,epoch,device_id,state) VALUES(?,?,?,'active')")
        .bind(owner.owner_id,owner.epoch,input.deviceId));
    }
    statements.push(this.db.prepare(`UPDATE hosted_authorities SET native_revision=native_revision+1,
      native_allowed=CASE WHEN EXISTS(SELECT 1 FROM anchor_replica_grants WHERE owner_id=? AND epoch=? AND state='active') THEN 1 ELSE 0 END
      WHERE ${guard}`).bind(owner.owner_id,owner.epoch,...guardArgs));
    try { await this.db.batch(statements); }
    catch {
      const latest=await this.store.authority(principal);
      if (latest.epoch!==input.epoch||!authorizedState(latest)) conflict();
      await authorizeFreshProof(latest);
      const replay=await this.receipt(latest,input.requestId);
      if (!replay) conflict();
      await this.store.assertUnchanged(latest);
      return this.result(replay,input);
    }
    return {operation:input.operation,deviceId:input.deviceId,replacedDeviceId:input.operation==='replace'?input.replacedDeviceId:null,nativeRevision:nextRevision};
  }
}
