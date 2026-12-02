// Scripted end-to-end demo of the whole ScopedPay story:
//   register payee -> create invoices -> grant capped session -> agent pays
//   gaslessly -> cap-exceeded attempt reverts -> owner revokes session ->
//   further payment reverts -> payee refunds -> audit trail printed.
// Every step lands a real transaction (on Aevum testnet or a local fork).
//
//   node scripts/demo.mjs
// Env: RPC_URL, SCOPEDPAY_ADDRESS, OWNER_KEY, AGENT_KEY, RELAYER_KEY, PAYEE_KEY.
// The agent needs tUSD8 + the relayer/owner need tQDAY for gas. On testnet
// that comes from the Discord faucet (1 tQDAY + 5 tUSD8 per address).
import { keccak256, parseSignature, parseUnits, toHex } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import {
  publicClient, walletClient, scopedPayAddress, scopedPayAbi, erc20Abi,
  TUSD8_ADDRESS, tusd8Domain, receiveWithAuthorizationTypes, chain,
  requiredKey, txUrl, fmt, getLogsChunked,
} from "./lib.mjs";
import { getAbiItem } from "viem";

const client = publicClient();
const scopedPay = scopedPayAddress();
const owner = walletClient("OWNER_KEY");
const agent = privateKeyToAccount(requiredKey("AGENT_KEY"));
const relayer = walletClient("RELAYER_KEY");
const payee = privateKeyToAccount(requiredKey("PAYEE_KEY"));
const now = () => BigInt(Math.floor(Date.now() / 1000));

async function send(signer, call, label) {
  await client.simulateContract(call);
  const hash = await signer.writeContract({ ...call, type: "legacy" });
  const receipt = await client.waitForTransactionReceipt({ hash });
  console.log(`  ${label}: status ${receipt.status} block ${receipt.blockNumber} — ${txUrl(hash)}`);
  return receipt;
}

async function expectRevert(fn, label) {
  try {
    await fn();
    console.log(`  !! ${label}: expected a revert but the call SUCCEEDED`);
  } catch (e) {
    const msg = (e?.shortMessage ?? e?.message ?? String(e)).split("\n")[0];
    console.log(`  ${label}: reverted as expected — ${msg}`);
  }
}

console.log("== ScopedPay demo ==");
console.log(`contract ${scopedPay} on chain ${chain().id}`);
console.log(`owner ${owner.account.address}  agent ${agent.address}  relayer ${relayer.account.address}  payee ${payee.address}\n`);

// 1. Register the payee.
console.log("1. Register payee \"Acme Store\"");
await send(owner, {
  account: owner.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "registerPayee", args: ["Acme Store", payee.address],
}, "PayeeRegistered");

// 2. Create two invoices: 0.50 (payable) and 3.00 (over the per-tx cap).
const invoiceSmall = keccak256(toHex(`demo-small-${Date.now()}`));
const invoiceBig = keccak256(toHex(`demo-big-${Date.now()}`));
console.log("\n2. Create invoices (0.50 and 3.00 tUSD8)");
await send(owner, {
  account: owner.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "createInvoice", args: [invoiceSmall, payee.address, parseUnits("0.5", 6), now() + 3600n],
}, `InvoiceCreated ${invoiceSmall.slice(0, 18)}… 0.50`);
await send(owner, {
  account: owner.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "createInvoice", args: [invoiceBig, payee.address, parseUnits("3", 6), now() + 3600n],
}, `InvoiceCreated ${invoiceBig.slice(0, 18)}… 3.00`);

// 3. Grant the agent a session: per-tx 2.00, total 5.00, 1 hour.
console.log("\n3. Grant session: per-tx 2.00, total 5.00, 1h");
await send(owner, {
  account: owner.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "grantSession", args: [agent.address, parseUnits("2", 6), parseUnits("5", 6), now() + 3600n],
}, "SessionGranted");

// 4. Agent pays the 0.50 invoice gaslessly (sign + relayer submits).
console.log("\n4. Agent pays 0.50 gaslessly (EIP-3009 + relayer)");
const nonce = await client.readContract({
  address: scopedPay, abi: scopedPayAbi, functionName: "authorizationNonce", args: [invoiceSmall],
});
const validAfter = now() - 60n;
const validBefore = now() + 540n;
const sig = await agent.signTypedData({
  domain: tusd8Domain(chain().id, TUSD8_ADDRESS),
  types: receiveWithAuthorizationTypes,
  primaryType: "ReceiveWithAuthorization",
  message: { from: agent.address, to: scopedPay, value: parseUnits("0.5", 6), validAfter, validBefore, nonce },
});
const { v, r, s, yParity } = parseSignature(sig);
await send(relayer, {
  account: relayer.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "payInvoiceWithAuthorization",
  args: [invoiceSmall, agent.address, validAfter, validBefore, v !== undefined ? Number(v) : 27 + (yParity ?? 0), r, s],
}, "InvoicePaid 0.50");

// 5. Cap-exceeded attempt: the 3.00 invoice is over the 2.00 per-tx cap.
console.log("\n5. Cap-exceeded attempt: agent tries the 3.00 invoice (per-tx cap 2.00)");
await expectRevert(async () => {
  const nonceBig = await client.readContract({
    address: scopedPay, abi: scopedPayAbi, functionName: "authorizationNonce", args: [invoiceBig],
  });
  const va = now() - 60n;
  const vb = now() + 540n;
  const sigBig = await agent.signTypedData({
    domain: tusd8Domain(chain().id, TUSD8_ADDRESS),
    types: receiveWithAuthorizationTypes,
    primaryType: "ReceiveWithAuthorization",
    message: { from: agent.address, to: scopedPay, value: parseUnits("3", 6), validAfter: va, validBefore: vb, nonce: nonceBig },
  });
  const p = parseSignature(sigBig);
  await client.simulateContract({
    account: relayer.account, address: scopedPay, abi: scopedPayAbi,
    functionName: "payInvoiceWithAuthorization",
    args: [invoiceBig, agent.address, va, vb, p.v !== undefined ? Number(p.v) : 27 + (p.yParity ?? 0), p.r, p.s],
  });
}, "PerTxCapExceeded");

// 6. Owner revokes the session instantly.
console.log("\n6. Owner revokes the session");
await send(owner, {
  account: owner.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "revokeSession", args: [agent.address],
}, "SessionRevoked");

// 7. Further payment reverts (session inactive) — direct allowance path.
console.log("\n7. Blocked payment: agent tries the 0.50 invoice again after revocation");
await expectRevert(async () => {
  await client.simulateContract({
    account: agent, address: scopedPay, abi: scopedPayAbi,
    functionName: "payInvoice", args: [invoiceSmall],
  });
}, "SessionInactive (invoice is also already paid)");

// 8. Payee refunds the 0.50 invoice to the agent.
console.log("\n8. Payee refunds the 0.50 invoice");
const payeeWallet = walletClient("PAYEE_KEY");
const allowance = await client.readContract({
  address: TUSD8_ADDRESS, abi: erc20Abi, functionName: "allowance",
  args: [payee.address, scopedPay],
});
if (allowance < parseUnits("0.5", 6)) {
  await send(payeeWallet, {
    account: payeeWallet.account, address: TUSD8_ADDRESS, abi: erc20Abi,
    functionName: "approve", args: [scopedPay, parseUnits("0.5", 6)],
  }, "Approve refund");
}
await send(payeeWallet, {
  account: payeeWallet.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "refundInvoice", args: [invoiceSmall],
}, "InvoiceRefunded 0.50");

// 9. Audit trail.
console.log("\n9. Audit trail");
const head = await client.getBlockNumber();
const fromBlock = head > 5000n ? head - 5000n : 0n;
const paid = await getLogsChunked(client, {
  address: scopedPay,
  event: getAbiItem({ abi: scopedPayAbi, name: "InvoicePaid" }),
  fromBlock, toBlock: head,
});
for (const log of paid) {
  console.log(`  [paid] invoice ${log.args.invoiceId} ${fmt(log.args.amount ?? 0n)} payer ${log.args.payer} session #${log.args.sessionId} — ${txUrl(log.transactionHash)}`);
}
console.log(`\nDemo complete. ${paid.length} payment(s) in the trail above.`);
