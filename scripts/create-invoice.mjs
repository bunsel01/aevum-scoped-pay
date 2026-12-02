// Register a payee name and create an exact-amount invoice.
//   PAYEE_NAME="Acme Store" PAYEE=0x... AMOUNT=1.5 node scripts/create-invoice.mjs
//   INVOICE_ID=0x... overrides the random id (keccak256 of name+amount+time).
import { keccak256, parseUnits, toHex } from "viem";
import {
  publicClient, walletClient, scopedPayAddress, scopedPayAbi, txUrl, fmt,
} from "./lib.mjs";

const client = publicClient();
const owner = walletClient("OWNER_KEY");
const scopedPay = scopedPayAddress();

const name = process.env.PAYEE_NAME ?? "Acme Store";
const payee = process.env.PAYEE;
if (!payee) throw new Error("PAYEE is not set (the merchant address to pay)");
const amount = parseUnits(process.env.AMOUNT ?? "1", 6);
const deadline = BigInt(Math.floor(Date.now() / 1000) + Number(process.env.DEADLINE_SECS ?? 86400));
const invoiceId = process.env.INVOICE_ID
  ? process.env.INVOICE_ID
  : keccak256(toHex(`${name}|${amount}|${Date.now()}|${Math.random()}`));

// 1. Register (or confirm) the payee name — Confirmation of Payee.
const registered = await client.readContract({
  address: scopedPay, abi: scopedPayAbi, functionName: "resolvePayee", args: [name],
});
if (registered.toLowerCase() !== payee.toLowerCase()) {
  const call = {
    account: owner.account, address: scopedPay, abi: scopedPayAbi,
    functionName: "registerPayee", args: [name, payee],
  };
  await client.simulateContract(call);
  const hash = await owner.writeContract({ ...call, type: "legacy" });
  await client.waitForTransactionReceipt({ hash });
  console.log(`Payee "${name}" -> ${payee}  (${txUrl(hash)})`);
} else {
  console.log(`Payee "${name}" already registered -> ${payee}`);
}

// 2. Create the invoice: exact amount, one-time, deadline-bound.
const call = {
  account: owner.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "createInvoice", args: [invoiceId, payee, amount, deadline],
};
await client.simulateContract(call);
const hash = await owner.writeContract({ ...call, type: "legacy" });
const receipt = await client.waitForTransactionReceipt({ hash });
console.log(`Invoice ${invoiceId} created: ${fmt(amount)} to ${payee}, deadline ${new Date(Number(deadline) * 1000).toISOString()}`);
console.log(`status ${receipt.status} in block ${receipt.blockNumber} — ${txUrl(hash)}`);
console.log(`INVOICE_ID=${invoiceId}`);
