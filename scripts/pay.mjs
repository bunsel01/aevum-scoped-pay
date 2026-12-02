// Pay an invoice directly with a tUSD8 allowance (payer pays gas).
//   INVOICE_ID=0x... node scripts/pay.mjs
import {
  publicClient, walletClient, scopedPayAddress, scopedPayAbi, erc20Abi,
  TUSD8_ADDRESS, txUrl, fmt,
} from "./lib.mjs";

const client = publicClient();
const payer = walletClient("PAYER_KEY");
const scopedPay = scopedPayAddress();
const invoiceId = process.env.INVOICE_ID;
if (!invoiceId) throw new Error("INVOICE_ID is not set");

const invoice = await client.readContract({
  address: scopedPay, abi: scopedPayAbi, functionName: "invoiceOf", args: [invoiceId],
});
if (!invoice[3]) throw new Error(`Invoice ${invoiceId} does not exist`);
if (invoice[4]) throw new Error(`Invoice ${invoiceId} is already paid`);
console.log(`Paying invoice ${invoiceId}: ${fmt(invoice[1])} to ${invoice[0]} (deadline ${new Date(Number(invoice[2]) * 1000).toISOString()})`);

// Approve first if the allowance is short.
const allowance = await client.readContract({
  address: TUSD8_ADDRESS, abi: erc20Abi, functionName: "allowance",
  args: [payer.account.address, scopedPay],
});
if (allowance < invoice[1]) {
  const approveCall = {
    account: payer.account, address: TUSD8_ADDRESS, abi: erc20Abi,
    functionName: "approve", args: [scopedPay, invoice[1]],
  };
  await client.simulateContract(approveCall);
  const approveHash = await payer.writeContract({ ...approveCall, type: "legacy" });
  await client.waitForTransactionReceipt({ hash: approveHash });
  console.log(`Approved ${fmt(invoice[1])} to ScopedPay (${txUrl(approveHash)})`);
}

const call = {
  account: payer.account, address: scopedPay, abi: scopedPayAbi,
  functionName: "payInvoice", args: [invoiceId],
};
await client.simulateContract(call);
const hash = await payer.writeContract({ ...call, type: "legacy" });
const receipt = await client.waitForTransactionReceipt({ hash });
console.log(`Paid ${fmt(invoice[1])} — status ${receipt.status} in block ${receipt.blockNumber} — ${txUrl(hash)}`);
