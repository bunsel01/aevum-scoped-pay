# ScopedPay — session-scoped tUSD8 payments for agents & merchants on Aevum

> Aevum Builder Challenge #1 (DoraHacks) — Track: **Invoice Payments** (+ Native AI Assistants, Confirmation of Payee).
> Status: **Phase 1 — built & tested locally.** Not yet deployed to Aevum testnet (Phase 2).

## The problem

A merchant wants to let an AI agent pay its invoices in stablecoin — but handing an
agent a funded wallet is a blank cheque: a compromised key, a prompt injection, or a
runaway loop can drain it. Existing checkout examples make it worse: anyone can pay
any order for any amount.

**ScopedPay** gives the agent a *scoped, capped, expiring, instantly revocable*
payment session instead of money:

- **Invoices are exact-amount, one-time, deadline-bound.** An invoice can only ever
  settle for its exact amount, to its fixed payee, once, before its deadline.
  (Unguessable ids: `keccak256(merchant, orderRef, nonce)`.)
- **Sessions are least-privilege credentials.** Per-transaction cap, total cap,
  expiry — all enforced on-chain, not in the UI. A compromised agent key cannot pay
  anything else, anywhere else.
- **Instant revocation** by the owner, or by the agent itself (`selfRevoke()`).
  Pause blocks settlements but never blocks revocation.
- **Gasless payments** via EIP-3009: the payer signs, a relayer submits. The signed
  nonce is bound to the invoice id, so a signature cannot be replayed against any
  other invoice. The signature window is capped at 1 hour.
- **No custody, no admin fund movement.** Money flows payer → payee directly (the
  gasless path passes through the contract only inside one transaction). There is no
  sweep function. **Refunds** pull the exact amount back from the payee to the
  original payer, on-chain.
- **Full audit trail:** every step emits an event; `scripts/audit-trail.mjs` prints
  the whole history with explorer links (reads are chunked to ≤1,000 blocks,
  Aevum's `eth_getLogs` limit).

## Architecture

```mermaid
flowchart LR
    Owner["Owner / merchant\n(admin)"] -->|registerPayee| Registry["Payee registry\n(name → address)"]
    Owner -->|createInvoice| Inv["Invoice\n(exact amount, deadline)"]
    Owner -->|grantSession| Sess["Session\n(per-tx cap, total cap, expiry)"]
    Owner -->|revokeSession / pause| Sess
    Agent["Agent / payer"] -->|payInvoice\n(allowance)| Pay["ScopedPay"]
    Agent -->|sign EIP-3009| Relay["Relayer"]
    Relay -->|payInvoiceWithAuthorization| Pay
    Pay -->|transferFrom| Payee["Payee"]
    Payee -->|refundInvoice| Agent
```

| Component | Path |
|---|---|
| Contract | `src/ScopedPay.sol` (Solidity 0.8.24, Shanghai EVM, OpenZeppelin 5.1.0) |
| Unit tests | `test/ScopedPay.t.sol` (37 tests, local `MockUSD8`) |
| Fork tests | `test/fork/AevumFork.t.sol` (3 tests, real tUSD8 on Aevum) |
| Deploy script | `script/Deploy.s.sol` |
| CLI scripts | `scripts/*.mjs` (viem, Node 22+) |

## Testnet addresses

| Item | Value |
|---|---|
| ScopedPay contract | [`0xF454C064D1e91132F43e3eFA1F1767B7a36251F4`](https://explorer-test.qday.info/address/0xF454C064D1e91132F43e3eFA1F1767B7a36251F4) |
| Deploy tx | [`0x4d924770fdc5da0f13fb3ffd183642f2237972a702d7da1062b921905cc3fbd4`](https://explorer-test.qday.info/tx/0x4d924770fdc5da0f13fb3ffd183642f2237972a702d7da1062b921905cc3fbd4) |
| Deployed commit | `bb41452` |
| tUSD8 | [`0x456569838f1d43009A91ebA4263147Afd7233483`](https://explorer-test.qday.info/address/0x456569838f1d43009A91ebA4263147Afd7233483) |
| Explorer | https://explorer-test.qday.info |
| Chain | Aevum testnet, chain id 44005, Shanghai EVM, gas token tQDAY |

## Quickstart (local fork)

```bash
# 1. Dependencies
forge install            # forge-std + OpenZeppelin 5.1.0 (pinned, Shanghai-safe)

# 2. Build + test (unit + fork against real tUSD8)
forge build
forge test

# 3. Local Aevum fork (Shanghai — plain anvil defaults to Cancun, which reverts on Aevum)
anvil --fork-url https://rpc-test.qday.info --hardfork shanghai --port 8545

# 4. Deploy to the fork (anvil account #0 key, printed by anvil on startup — local only)
PRIVATE_KEY=<anvil account 0 key> \
  forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast --legacy

# 5. CLI scripts (Node 22+)
cd scripts && npm install
cp .env.example .env   # fill in SCOPEDPAY_ADDRESS + test-only keys
node demo.mjs          # full story: payee -> invoice -> session -> gasless pay
                       # -> cap revert -> revoke -> blocked pay -> refund -> audit
```

Individual scripts: `create-invoice`, `grant-session`, `pay`, `pay-gasless`,
`revoke-session`, `refund`, `audit-trail` — see `scripts/package.json` and each
file's header comment. All transactions are **legacy (type-0)**, as Aevum requires.

## Environment variables

| Variable | Description |
|---|---|
| `RPC_URL` | Aevum RPC (default `https://rpc-test.qday.info`) or local fork |
| `CHAIN_ID` | `44005` (Aevum testnet) |
| `SCOPEDPAY_ADDRESS` | Deployed ScopedPay address |
| `OWNER_KEY` | Merchant admin key (test wallet only) |
| `AGENT_KEY` / `PAYER_KEY` | Agent/payer key — needs tUSD8 |
| `RELAYER_KEY` | Relayer key — needs tQDAY for gas |
| `PAYEE_KEY` | Payee key — needs tUSD8 allowance to refund |

## Security model

- **Checks-effects-interactions** everywhere; `ReentrancyGuard` on every
  fund-moving path; state is updated before any external token call.
- **Exact-amount & payee binding:** the invoice fixes both; settlement cannot
  overpay, underpay, or redirect.
- **Signature replay protection:** EIP-3009 nonce = `keccak256(contract, invoiceId)`;
  the token enforces one-time use, value, and window. Contract caps the window at
  1 hour — sign with `validAfter ≈ now`, never `0` on a live chain.
- **Caps enforced on-chain** (per-tx, total, expiry) — a malicious relayer or UI
  cannot bypass them.
- **Pause** blocks settlements/refunds, never revocation or reads.
- **No upgradeability, no admin fund movement, no hidden mint.**
- OpenZeppelin pinned to **5.1.0** (storage-based `ReentrancyGuard`; the
  `*Transient` variants need Cancun and are not used). `evm_version = "shanghai"`.

## Known limitations & mainnet roadmap

- Explorer contract verification is not working yet (organizer-endorsed fallback:
  contract address + exact deployed commit in this README and the submission).
- EIP-2612 `permit` variant is a stretch goal, not yet implemented.
- No frontend yet — the CLI scripts are the demo surface ("a simple interface or
  script" satisfies the brief).
- Mainnet roadmap: same contract on QDay mainnet, permit-based UX, multi-merchant
  registry, optional x402 facilitator integration.

## Credits

- Based on the **Aevum Starter Kit** (MIT, © PQA Labs) — patterns only (Checkout's
  invoice-bound EIP-3009 nonce, chunked log reading, gasless relay flow). All
  ScopedPay code is authored from scratch for this challenge.
- OpenZeppelin Contracts 5.1.0 (MIT), forge-std (MIT). See `NOTICE`.

## License

MIT — see `LICENSE`.
