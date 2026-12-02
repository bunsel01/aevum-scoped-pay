// Pay an invoice gaslessly: the payer signs EIP-3009 off-chain, the relayer submits.
//   INVOICE_ID=0x... node scripts/pay-gasless.mjs
// The signature window is 10 minutes (validAfter = now - 60s, validBefore = now + 540s),
// inside ScopedPay's 1-hour cap. The nonce is bound to the invoice id, so the
// signature cannot be replayed against any other invoice.
import { parseSignature } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import {
  publicClient, walletClient, scopedPayAddress, scopedPayAbi, requiredKey,
  TUSD8_ADDRESS, tusd8Domain, receiveWithAuthorizationTypes, chain, txUrl, fmt,
} from "./lib.mjs";

const client = publicClient();
const relayer = walletClient("RELAYER_KEY");
const payer = privateKeyToAccount(requiredKey("PAYER_KEY"));
const scopedPay = scopedPayAddress();
const invoiceId = process.env.INVOICE_ID;
if (!invoiceId) throw new Error("INVOICE_ID is not set");

const invoice = await client.readContract({
  address: scopedPay, abi: scopedPayAbi, functionName: "invoiceOf", args: [invoiceId],
});
if (!invoice[3]) throw new Error(`Invoice ${invoiceId} does not exist`);
if (invoice[4]) throw new Error(`Invoice ${invoiceId} is already paid`);
const amount = invoice[1];
console.log(`Gasless payment for invoice ${invoiceId}: ${fmt(amount)} to ${invoice[0]}`);

// 1. Payer signs. The nonce ties the signature to this invoice.
const nonce = await client.readContract({
  address: scopedPay, abi: scopedPayAbi, functionName: "authorizationNonce", args: [invoiceId],
});
const now = BigInt(Math.floor(Date.now() / 1000));
const validAfter = now - 60n;
const validBefore = now + 540n;
const signature = await payer.signTypedData({
  domain: tusd8Domain(chain().id, TUSD8_ADDRESS),
  types: receiveWithAuthorizationTypes,
  primaryType: "ReceiveWithAuthorization",
  message: { from: payer.address, to: scopedPay, value: amount, validAfter, validBefore, nonce },
});
const { v, r, s, yParity } = parseSignature(signature);
console.log(`Payer ${payer.address} signed ${fmt(amount)} for invoice ${invoiceId}`);

// 2. Relayer submits. Simulate first so a bad signature fails here, not on chain.
const call = {
  account: relayer.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "payInvoiceWithAuthorization",
  args: [invoiceId, payer.address, validAfter, validBefore, v !== undefined ? Number(v) : 27 + (yParity ?? 0), r, s],
};
await client.simulateContract(call);
const hash = await relayer.writeContract({ ...call, type: "legacy" });
const receipt = await client.waitForTransactionReceipt({ hash });
console.log(`Relayer ${relayer.account.address} submitted: status ${receipt.status} in block ${receipt.blockNumber} — ${txUrl(hash)}`);
