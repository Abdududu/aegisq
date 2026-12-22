# AegisQ — PQ-ready smart accounts for AI agents on QMS

**AI agents get a key. Not your key.**

AegisQ is a smart account built for the agent era on [QMS](https://qms.finance),
the EVM-compatible Layer-1 with quantum-resistant finality. A human owner
delegates narrowly-scoped authority to an AI agent through **session keys**:
a hard cumulative spend cap, a target allowlist, a validity window, and
instant revocation. **Guardians** can recover the account after a threshold
of approvals and a 48-hour timelock. Signature verification sits behind a
pluggable `ISignerVerifier` interface, so the account can **rotate from
ECDSA to a post-quantum verifier** (ML-DSA / Falcon) in one transaction —
same address, same assets, same agent policies.

> **Honest scope.** Live today: session-key policy enforcement, guardian
> recovery, audit events, EIP-1271, CREATE2 counterfactual addresses, and the
> signer-rotation mechanism — 15/15 Foundry tests passing and deployed live on QMS Testnet (chain 19480) on 22 Dec 2026, with a full on-chain demo executed by an agent session key within its policy.
> **Not claimed:** post-quantum signatures themselves. The shipped verifier
> is ECDSA-secp256k1. Building and benchmarking an audited PQ verifier with
> the QMS team is a core goal of the Cohort II plan below.

## Live deployment (QMS Testnet, chain 19480)

| Contract | Address |
| --- | --- |
| AegisAccountFactory | [`0x24f4FfcCE7cf05e48EC269388c3C9466b730742b`](https://testnet.qmsscan.io/address/0x24f4FfcCE7cf05e48EC269388c3C9466b730742b) |
| ECDSAVerifier | [`0xCCe7615D391b45096D005D6d9390933c0A4D8945`](https://testnet.qmsscan.io/address/0xCCe7615D391b45096D005D6d9390933c0A4D8945) |
| Demo AegisAccount | [`0x5c4A86E7e0B4a2D0A4b21b8B46332F75c8523E54`](https://testnet.qmsscan.io/address/0x5c4A86E7e0B4a2D0A4b21b8B46332F75c8523E54) |
| DemoTarget | [`0xe72E8161f4B219eda9B5256C75f6d12571d7EDbA`](https://testnet.qmsscan.io/address/0xe72E8161f4B219eda9B5256C75f6d12571d7EDbA) |

- RPC: `https://rpc.testnet.qms.finance`
- Explorer: https://testnet.qmsscan.io
- Faucet: https://faucet.testnet.qms.finance
- Frontend: see repository homepage (GitHub Pages). The page reads account
  count, executions, active session keys, signer scheme, and block height
  directly from the chain — no backend.

### On-chain demo proof

The deployment script performed the full story on testnet on 22 Dec 2026
(blocks 193636–193648) and recorded every transaction hash in
`deployments/qms-testnet.json`. Agent execution proof:
[`0xf87b1cce1e1289529121cdd04a92f19559549aabf3ea050bd969d5174ea49480`](https://testnet.qmsscan.io/tx/0xf87b1cce1e1289529121cdd04a92f19559549aabf3ea050bd969d5174ea49480) —
remaining allowance exactly 0.04 QMS after the 0.01 QMS agent call:

1. Deploy verifier, factory, and demo target.
2. Create a demo AegisAccount (owner + 2 guardians, threshold 2) via CREATE2.
3. Fund the account with 0.5 test QMS.
4. Issue an AI-agent session key: **0.05 QMS cumulative cap, 7-day expiry,
   allowlisted to DemoTarget only**.
5. The agent key executes a 0.01 QMS call through the account — inside its
   policy, fully audited by events, with 0.04 QMS of allowance remaining.

## Architecture

```
Owner ──► AegisAccountFactory ──CREATE2──► AegisAccount ──► any target
                                              │  ▲
                          session key (agent)─┘  │ policy: cap + allowlist + expiry
                          guardians ─────────────┘ recovery: threshold + 48h timelock
                          ISignerVerifier ───────┘ ECDSA today → ML-DSA/Falcon tomorrow
```

- `contracts/AegisQ.sol` — `ISignerVerifier`, `ECDSAVerifier`,
  `AegisAccount`, `AegisAccountFactory`, `DemoTarget`. No external
  dependencies; ~450 lines, fully event-audited.
- `test/AegisQ.t.sol` — 15 Foundry tests, zero-dependency harness:
  policy enforcement (cap, allowlist, expiry, revocation), recovery flow and
  threshold, signer rotation, EIP-1271, batch execution, CREATE2 prediction.
- `scripts/deploy.mjs` — reproducible testnet deployment + demo (ethers v6).
- `docs/` — static frontend, live chain reads, wallet connect, one-click
  account creation on QMS Testnet.

## Security model and limits

- A compromised session key can lose at most its remaining allowance, only
  to allowlisted targets, only inside its validity window.
- Session-key spend accounting is cumulative and checked before the call;
  a reverting target call reverts the accounting too.
- Recovery requires guardian threshold **and** a 48-hour timelock; the owner
  can cancel while they still hold their key.
- ECDSA verification rejects malleable signatures (EIP-2 low-s).
- **Limits:** not audited; no ERC-4337 EntryPoint integration yet (planned,
  days 1–30); session policies constrain native-token value and target, not
  calldata semantics; guardian set in the demo deployment uses throwaway
  testnet identities. Testnet only — never fund with real assets.

## Run it

```bash
# Contracts (Foundry)
forge test -vv
forge build

# Deploy to QMS Testnet (needs a funded testnet deployer in .deployer.json)
npm install
node scripts/deploy.mjs

# Frontend: serve docs/ with any static host
npx serve docs
```

## Why QMS

Agent wallets are exactly where post-quantum migration gets hard: long-lived
accounts, delegated keys, and assets that cannot be re-issued. QMS is one of
the few chains building quantum-resistant finality from day one, which makes
it the natural home for accounts designed to rotate signers instead of
migrating funds. Cohort I highlighted wallets as a standout opportunity;
AegisQ is the agent-native answer to that call.

## 90-day plan

- **Days 1–30:** ERC-4337 EntryPoint integration on QMS Testnet, agent-gas
  paymaster, session-key manager UI, TypeScript SDK with policy templates.
- **Days 31–60:** ML-DSA verifier prototype with QMS engineers, gas
  benchmarks vs ECDSA, hybrid ECDSA+PQ validation, external security review.
- **Days 61–90:** Mainnet-ready release candidate, signer-migration
  rehearsal (ECDSA → hybrid → PQ), agent-framework integrations, showcase
  demo with real agent users.

## Sustainability

Open-core: the account contracts stay MIT and free; revenue from hosted
policy/indexing APIs for agent platforms, paymaster fees, and enterprise
guardian/recovery services. The moat is being the default agent account on
QMS before mainnet, not token speculation.

## Builder

Built by [@NandaBoy21](https://x.com/NandaBoy21) ·
[github.com/Abdududu](https://github.com/Abdududu) · Discord `nandaboy`.
Prior shipping: QWAP testnet swap + liquidity, ASI Chain daily deploy/transfer
automation, Flop testnet agent tooling, and multiple
live agent-operated products. Solo builder, publicly identifiable by handle.

## License

MIT
