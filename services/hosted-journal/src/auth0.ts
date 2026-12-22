import { verifyWithJwks } from 'hono/jwt';
import type { HostedPrincipal } from 'significant-hobbies-hub/hosted-journal';

export type TestJwks = Parameters<typeof verifyWithJwks>[1]['keys'];
const audience='https://mcp.significanthobbies.com/anchor/mcp';
const issuerPattern=/^https:\/\/[A-Za-z0-9.-]+\.auth0\.com\/$/u;

/** Match the existing Anchor delegated audience and explicit scope grant.
 * Provider permissions alone never confer delegated read or write access. */
export async function verifyAnchorGrant(principal:HostedPrincipal,authorization:string,
  env:{AUTH0_ISSUER?:string;AUTH0_MCP_AUDIENCE?:string},testKeys?:TestJwks) {
  if(!env.AUTH0_ISSUER||!issuerPattern.test(env.AUTH0_ISSUER)||principal.issuer!==env.AUTH0_ISSUER||env.AUTH0_MCP_AUDIENCE!==audience) return null;
  const token=/^Bearer ([A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$/u.exec(authorization)?.[1];
  if(!token)return null;
  try {
    const payload=await verifyWithJwks(token,{
      ...(testKeys?{keys:testKeys}:{jwks_uri:new URL('.well-known/jwks.json',env.AUTH0_ISSUER).href}),
      allowedAlgorithms:['RS256'],verification:{iss:env.AUTH0_ISSUER,aud:audience},
    },{cf:{cacheEverything:true,cacheTtl:3600}});
    if(payload.sub!==principal.subject||typeof payload.iat!=='number'||typeof payload.exp!=='number'||
       payload.exp<=payload.iat||payload.exp-payload.iat>3600||typeof payload.scope!=='string')return null;
    const scopes=new Set(payload.scope.split(/\s+/u));
    if(!scopes.has('anchor.read'))return null;
    return {write:scopes.has('anchor.icloud.write')};
  } catch { return null; }
}
