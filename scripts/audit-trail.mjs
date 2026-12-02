// Print the full on-chain audit trail for a ScopedPay contract.
// Aevum's eth_getLogs rejects ranges over 1,000 blocks — reads are chunked.
//   FROM_BLOCK=2970000 node scripts/audit-trail.mjs
//   ADDRESS=0x... node scripts/audit-trail.mjs        # only this payer/agent
import { getAbiItem, isAddress } from "viem";
import {
  publicClient, scopedPayAddress, scopedPayAbi, getLogsChunked, txUrl, fmt,
} from "./lib.mjs";

const client = publicClient();
const scopedPay = scopedPayAddress();
const filter = process.env.ADDRESS && isAddress(process.env.ADDRESS) ? process.env.ADDRESS : undefined;

const head = await client.getBlockNumber();
const fromBlock = process.env.FROM_BLOCK ? BigInt(process.env.FROM_BLOCK) : head > 5000n ? head - 5000n : 0n;
console.log(`ScopedPay ${scopedPay} — audit trail, blocks ${fromBlock}..${head}${filter ? ` (address ${filter})` : ""}\n`);

const paid = await getLogsChunked(client, {
  address: scopedPay,
  event: getAbiItem({ abi: scopedPayAbi, name: "InvoicePaid" }),
  args: filter ? { payer: filter } : undefined,
  fromBlock, toBlock: head,
});
for (const log of paid) {
  console.log(`[paid]     block ${log.blockNumber}  invoice ${log.args.invoiceId}  payer ${log.args.payer} -> payee ${log.args.payee}  ${fmt(log.args.amount ?? 0n)}  session #${log.args.sessionId}  ${txUrl(log.transactionHash)}`);
}

const refunded = await getLogsChunked(client, {
  address: scopedPay,
  event: getAbiItem({ abi: scopedPayAbi, name: "InvoiceRefunded" }),
  args: filter ? { payer: filter } : undefined,
  fromBlock, toBlock: head,
});
for (const log of refunded) {
  console.log(`[refunded] block ${log.blockNumber}  invoice ${log.args.invoiceId}  payee ${log.args.payee} -> payer ${log.args.payer}  ${fmt(log.args.amount ?? 0n)}  ${txUrl(log.transactionHash)}`);
}

const granted = await getLogsChunked(client, {
  address: scopedPay,
  event: getAbiItem({ abi: scopedPayAbi, name: "SessionGranted" }),
  args: filter ? { agent: filter } : undefined,
  fromBlock, toBlock: head,
});
for (const log of granted) {
  console.log(`[session+] block ${log.blockNumber}  session #${log.args.sessionId} agent ${log.args.agent}  per-tx ${fmt(log.args.perTxCap ?? 0n)} total ${fmt(log.args.totalCap ?? 0n)} expiry ${new Date(Number(log.args.expiry ?? 0n) * 1000).toISOString()}  ${txUrl(log.transactionHash)}`);
}

const revoked = await getLogsChunked(client, {
  address: scopedPay,
  event: getAbiItem({ abi: scopedPayAbi, name: "SessionRevoked" }),
  args: filter ? { agent: filter } : undefined,
  fromBlock, toBlock: head,
});
for (const log of revoked) {
  console.log(`[session-] block ${log.blockNumber}  session #${log.args.sessionId} agent ${log.args.agent} revoked  ${txUrl(log.transactionHash)}`);
}

console.log(`\n${paid.length} payment(s), ${refunded.length} refund(s), ${granted.length} session grant(s), ${revoked.length} revocation(s) between blocks ${fromBlock} and ${head}.`);
