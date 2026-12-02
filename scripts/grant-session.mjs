// Grant a scoped payment session to an agent (or any payer).
//   AGENT=0x... PER_TX_CAP=2 TOTAL_CAP=5 EXPIRY_SECS=3600 node scripts/grant-session.mjs
import { parseUnits } from "viem";
import {
  publicClient, walletClient, scopedPayAddress, scopedPayAbi, txUrl,
} from "./lib.mjs";

const client = publicClient();
const owner = walletClient("OWNER_KEY");
const scopedPay = scopedPayAddress();

const agent = process.env.AGENT;
if (!agent) throw new Error("AGENT is not set (the agent address to grant a session to)");
const perTxCap = parseUnits(process.env.PER_TX_CAP ?? "2", 6);
const totalCap = parseUnits(process.env.TOTAL_CAP ?? "5", 6);
const expiry = BigInt(Math.floor(Date.now() / 1000) + Number(process.env.EXPIRY_SECS ?? 3600));

const call = {
  account: owner.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "grantSession", args: [agent, perTxCap, totalCap, expiry],
};
await client.simulateContract(call);
const hash = await owner.writeContract({ ...call, type: "legacy" });
const receipt = await client.waitForTransactionReceipt({ hash });
const session = await client.readContract({
  address: scopedPay, abi: scopedPayAbi, functionName: "sessionOf", args: [agent],
});
console.log(`Session #${session[0]} granted to ${agent}: per-tx ${perTxCap / 1_000_000n} tUSD8, total ${totalCap / 1_000_000n} tUSD8, expires ${new Date(Number(expiry) * 1000).toISOString()}`);
console.log(`status ${receipt.status} in block ${receipt.blockNumber} — ${txUrl(hash)}`);
