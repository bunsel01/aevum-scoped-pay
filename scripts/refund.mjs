// Refund a paid invoice: the payee pulls the exact amount back to the payer.
// The payee must have approved ScopedPay for the invoice amount first.
//   INVOICE_ID=0x... node scripts/refund.mjs
import {
  publicClient, walletClient, scopedPayAddress, scopedPayAbi, erc20Abi,
  TUSD8_ADDRESS, txUrl, fmt,
} from "./lib.mjs";

const client = publicClient();
const payee = walletClient("PAYEE_KEY");
const scopedPay = scopedPayAddress();
const invoiceId = process.env.INVOICE_ID;
if (!invoiceId) throw new Error("INVOICE_ID is not set");

const payment = await client.readContract({
  address: scopedPay, abi: scopedPayAbi, functionName: "paymentOf", args: [invoiceId],
});
if (!payment[4]) throw new Error(`Invoice ${invoiceId} is not paid — nothing to refund`);
if (payment[5]) throw new Error(`Invoice ${invoiceId} was already refunded`);
if (payment[1].toLowerCase() !== payee.account.address.toLowerCase()) {
  throw new Error(`PAYEE_KEY (${payee.account.address}) is not the invoice payee (${payment[1]})`);
}
console.log(`Refunding invoice ${invoiceId}: ${fmt(payment[2])} back to ${payment[0]}`);

const allowance = await client.readContract({
  address: TUSD8_ADDRESS, abi: erc20Abi, functionName: "allowance",
  args: [payee.account.address, scopedPay],
});
if (allowance < payment[2]) {
  const approveCall = {
    account: payee.account, address: TUSD8_ADDRESS, abi: erc20Abi,
    functionName: "approve", args: [scopedPay, payment[2]],
  };
  await client.simulateContract(approveCall);
  const approveHash = await payee.writeContract({ ...approveCall, type: "legacy" });
  await client.waitForTransactionReceipt({ hash: approveHash });
  console.log(`Approved ${fmt(payment[2])} to ScopedPay (${txUrl(approveHash)})`);
}

const call = {
  account: payee.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "refundInvoice", args: [invoiceId],
};
await client.simulateContract(call);
const hash = await payee.writeContract({ ...call, type: "legacy" });
const receipt = await client.waitForTransactionReceipt({ hash });
console.log(`Refunded ${fmt(payment[2])} — status ${receipt.status} in block ${receipt.blockNumber} — ${txUrl(hash)}`);
