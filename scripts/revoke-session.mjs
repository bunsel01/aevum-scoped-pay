// Revoke a session (owner) or self-revoke (agent).
//   AGENT=0x... node scripts/revoke-session.mjs            # owner revokes
//   SELF=1 node scripts/revoke-session.mjs                 # agent revokes its own
import {
  publicClient, walletClient, scopedPayAddress, scopedPayAbi, txUrl,
} from "./lib.mjs";

const client = publicClient();
const scopedPay = scopedPayAddress();

let signer;
let call;
if (process.env.SELF) {
  signer = walletClient("AGENT_KEY");
  call = {
    account: signer.account, address: scopedPay, abi: scopedPayAbi,
    functionName: "selfRevoke", args: [],
  };
  console.log(`Agent ${signer.account.address} revoking its own session...`);
} else {
  signer = walletClient("OWNER_KEY");
  const agentAddr = process.env.AGENT;
  if (!agentAddr) throw new Error("AGENT is not set");
  call = {
    account: signer.account, address: scopedPay, abi: scopedPayAbi,
    functionName: "revokeSession", args: [agentAddr],
  };
  console.log(`Owner revoking session of ${agentAddr}...`);
}

await client.simulateContract(call);
const hash = await signer.writeContract({ ...call, type: "legacy" });
const receipt = await client.waitForTransactionReceipt({ hash });
console.log(`Session revoked — status ${receipt.status} in block ${receipt.blockNumber} — ${txUrl(hash)}`);
