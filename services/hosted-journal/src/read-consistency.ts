import { HostedJournalError, type HostedPrincipal, type HostedStore, type Owner, type ReplicaAuthorization } from 'significant-hobbies-hub/hosted-journal';
import type { AnchorKind } from './policy';

/** Retry only a pure read invalidated by a concurrent committed journal
 * change. Keep its authenticated owner, epoch, lifecycle and both grant
 * revisions pinned. Every attempt obtains a fresh snapshot and independently
 * rechecks the original authorization before accessing any record. */
export async function readCurrent<T>(store:HostedStore<AnchorKind>,principal:HostedPrincipal,
  authorize:ReplicaAuthorization,read:(owner:Owner)=>Promise<T>):Promise<T> {
  let owner=await store.authority(principal);
  await authorize(owner);
  for(let attempt=0;attempt<3;attempt++) {
    try {
      const result=await read(owner);
      await store.assertUnchanged(owner);
      return result;
    } catch(error) {
      if(!(error instanceof HostedJournalError)||error.code!=='conflict'||attempt===2)throw error;
      const next=await store.authority(principal);
      await authorize(next);
      if(next.owner_id!==owner.owner_id||next.epoch!==owner.epoch||next.state!==owner.state||
        next.consent_revision!==owner.consent_revision||next.native_revision!==owner.native_revision||
        next.mcp_allowed!==owner.mcp_allowed||next.native_allowed!==owner.native_allowed||next.sequence<=owner.sequence)throw error;
      owner=next;
    }
  }
  throw new HostedJournalError('conflict','The journal changed during this request. Try again.');
}
