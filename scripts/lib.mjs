// Shared helpers for the ScopedPay CLI scripts.
// Env (see .env.example): RPC_URL, SCOPEDPAY_ADDRESS, OWNER_KEY, AGENT_KEY,
// RELAYER_KEY, PAYER_KEY. Never commit real keys — test wallets only.
import { createPublicClient, createWalletClient, http, parseAbi } from "viem";
import { privateKeyToAccount } from "viem/accounts";

export const AEVUM_CHAIN_ID = 44005;
export const TUSD8_ADDRESS = "0x456569838f1d43009A91ebA4263147Afd7233483";
export const EXPLORER = "https://explorer-test.qday.info";

export const scopedPayAbi = parseAbi([
  "function token() view returns (address)",
  "function owner() view returns (address)",
  "function relayer() view returns (address)",
  "function registerPayee(string name, address payee)",
  "function payeeOf(bytes32 nameHash) view returns (address)",
  "function resolvePayee(string name) view returns (address)",
  "function createInvoice(bytes32 invoiceId, address payee, uint256 amount, uint64 deadline)",
  "function revokeInvoice(bytes32 invoiceId)",
  "function grantSession(address agent, uint256 perTxCap, uint256 totalCap, uint64 expiry)",
  "function revokeSession(address agent)",
  "function selfRevoke()",
  "function payInvoice(bytes32 invoiceId)",
  "function payInvoiceWithAuthorization(bytes32 invoiceId, address from, uint256 validAfter, uint256 validBefore, uint8 v, bytes32 r, bytes32 s)",
  "function authorizationNonce(bytes32 invoiceId) view returns (bytes32)",
  "function refundInvoice(bytes32 invoiceId)",
  "function setRelayer(address relayer)",
  "function pause()",
  "function unpause()",
  "function invoiceOf(bytes32 invoiceId) view returns ((address payee, uint256 amount, uint64 deadline, bool exists, bool paid, bool refunded, bool revoked, address payer, uint64 paidAt))",
  "function paymentOf(bytes32 invoiceId) view returns ((address payer, address payee, uint256 amount, uint64 paidAt, bool paid, bool refunded))",
  "function sessionOf(address agent) view returns ((uint256 id, uint256 perTxCap, uint256 totalCap, uint256 spent, uint64 expiry, bool active))",
  "event PayeeRegistered(bytes32 indexed nameHash, string name, address indexed payee)",
  "event InvoiceCreated(bytes32 indexed invoiceId, address indexed payee, uint256 amount, uint64 deadline)",
  "event InvoiceRevoked(bytes32 indexed invoiceId)",
  "event SessionGranted(address indexed agent, uint256 indexed sessionId, uint256 perTxCap, uint256 totalCap, uint64 expiry)",
  "event SessionRevoked(address indexed agent, uint256 indexed sessionId)",
  "event InvoicePaid(bytes32 indexed invoiceId, address indexed payer, address indexed payee, uint256 amount, uint256 sessionId)",
  "event InvoiceRefunded(bytes32 indexed invoiceId, address indexed payer, address indexed payee, uint256 amount)",
  "event RelayerSet(address indexed relayer)",
  "error ZeroAddress()",
  "error ZeroAmount()",
  "error InvoiceAlreadyExists(bytes32 invoiceId)",
  "error InvoiceNotFound(bytes32 invoiceId)",
  "error InvoiceAlreadyPaid(bytes32 invoiceId)",
  "error InvoiceIsRevoked(bytes32 invoiceId)",
  "error InvoiceExpired(bytes32 invoiceId)",
  "error InvoiceNotPaid(bytes32 invoiceId)",
  "error InvoiceAlreadyRefunded(bytes32 invoiceId)",
  "error SessionInactive(address agent)",
  "error SessionExpired(address agent)",
  "error PerTxCapExceeded(uint256 amount, uint256 perTxCap)",
  "error TotalCapExceeded(uint256 spentAfter, uint256 totalCap)",
  "error AuthorizationWindowTooLong(uint256 windowSeconds)",
  "error OnlyRelayer(address caller)",
]);

export const erc20Abi = parseAbi([
  "function name() view returns (string)",
  "function symbol() view returns (string)",
  "function decimals() view returns (uint8)",
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address owner, address spender) view returns (uint256)",
  "function approve(address spender, uint256 amount) returns (bool)",
  "function transfer(address to, uint256 amount) returns (bool)",
  "event Transfer(address indexed from, address indexed to, uint256 value)",
]);

export const receiveWithAuthorizationTypes = {
  ReceiveWithAuthorization: [
    { name: "from", type: "address" },
    { name: "to", type: "address" },
    { name: "value", type: "uint256" },
    { name: "validAfter", type: "uint256" },
    { name: "validBefore", type: "uint256" },
    { name: "nonce", type: "bytes32" },
  ],
};

export function tusd8Domain(chainId, verifyingContract) {
  return { name: "tUSD8", version: "2", chainId, verifyingContract };
}

export function chain() {
  return {
    id: Number(process.env.CHAIN_ID ?? AEVUM_CHAIN_ID),
    name: "Aevum Testnet",
    nativeCurrency: { name: "tQDAY", symbol: "tQDAY", decimals: 18 },
    rpcUrls: { default: { http: [rpcUrl()] } },
  };
}

export function rpcUrl() {
  return process.env.RPC_URL ?? "https://rpc-test.qday.info";
}

export function scopedPayAddress() {
  const addr = process.env.SCOPEDPAY_ADDRESS;
  if (!addr) throw new Error("SCOPEDPAY_ADDRESS is not set (see .env.example)");
  return addr;
}

export function requiredKey(name) {
  const key = process.env[name];
  if (!key) throw new Error(`${name} is not set (see .env.example)`);
  return key.startsWith("0x") ? key : `0x${key}`;
}

export function publicClient() {
  return createPublicClient({ chain: chain(), transport: http(rpcUrl()) });
}

export function walletClient(keyName) {
  const account = privateKeyToAccount(requiredKey(keyName));
  return createWalletClient({ account, chain: chain(), transport: http(rpcUrl()) });
}

export function txUrl(hash) {
  return chain().id === AEVUM_CHAIN_ID ? `${EXPLORER}/tx/${hash}` : `tx ${hash}`;
}

export function fmt(amount, decimals = 6) {
  return `${(Number(amount) / 10 ** decimals).toFixed(decimals === 6 ? 2 : 6)} tUSD8`;
}

/** Aevum's eth_getLogs rejects ranges over 1,000 blocks — chunk them. */
export async function getLogsChunked(client, { address, event, args, fromBlock, toBlock, step = 1000n }) {
  const end = toBlock ?? (await client.getBlockNumber());
  const out = [];
  for (let start = fromBlock; start <= end; start += step) {
    const stop = start + step - 1n > end ? end : start + step - 1n;
    const logs = await client.getLogs({ address, event, args, fromBlock: start, toBlock: stop });
    out.push(...logs);
  }
  return out;
}
