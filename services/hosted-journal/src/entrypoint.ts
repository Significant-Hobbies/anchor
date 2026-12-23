import { WorkerEntrypoint } from 'cloudflare:workers';
import { type HostedPrincipal } from 'significant-hobbies-hub/hosted-journal';
import { AnchorHostedRuntime, type AnchorHostedBindings } from './runtime';

/** Only the private companion service binding can call these methods. */
export class AnchorHostedJournalEntrypoint extends WorkerEntrypoint<AnchorHostedBindings> {
  #runtime?: AnchorHostedRuntime;
  #service(){return this.#runtime??=new AnchorHostedRuntime(this.env);}
  prepare(principal:HostedPrincipal,input:unknown){return this.#service().prepare(principal,input);}
  authority(principal:HostedPrincipal,input:unknown={}){return this.#service().authority(principal,input);}
  changeReplica(principal:HostedPrincipal,input:unknown){return this.#service().changeReplica(principal,input);}
  stage(principal:HostedPrincipal,input:unknown){return this.#service().stage(principal,input);}
  activate(principal:HostedPrincipal,input:unknown){return this.#service().activate(principal,input);}
  nativeCommit(principal:HostedPrincipal,input:unknown){return this.#service().nativeCommit(principal,input);}
  changes(principal:HostedPrincipal,input:unknown){return this.#service().changes(principal,input);}
  nativeSemantic(principal:HostedPrincipal,input:unknown){return this.#service().nativeSemantic(principal,input);}
  abort(principal:HostedPrincipal,input:unknown){return this.#service().abort(principal,input);}
  erase(principal:HostedPrincipal,input:unknown){return this.#service().erase(principal,input);}
  authorizeMcp(principal:HostedPrincipal,input:unknown){return this.#service().authorizeMcp(principal,input);}
  revokeMcp(principal:HostedPrincipal,input:unknown){return this.#service().revokeMcp(principal,input);}
  revokeReplicaMcp(principal:HostedPrincipal,input:unknown){return this.#service().revokeReplicaMcp(principal,input);}
  tool(principal:HostedPrincipal,input:unknown){return this.#service().tool(principal,input);}
}
export default {fetch(){return new Response(null,{status:404,headers:{'Cache-Control':'no-store'}});}};
