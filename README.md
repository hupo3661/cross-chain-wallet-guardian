# Cross-Chain Wallet Guardian (Wallet Sentinel)

Reactive Omni Buildathon · Track: **Set It and Forget It**

A Reactive Network-powered security layer that enforces single-transaction limits,
daily limits, and recipient whitelists on a Base Sepolia vault — set the rules once,
and every withdrawal is checked automatically, with no manual intervention.

## How it works

1. The owner sets rules on the `Vault` (Base Sepolia): single-transaction limit
   1,000 tokens, daily limit 2,500 tokens, recipient whitelist.
2. `WalletSentinel`, a Reactive contract on Reactive Lasna, subscribes to the
   Vault's `WithdrawalRequested` events and checks each request in `react()`.
3. Compliant -> callback to `Guardian` (Base Sepolia) executes the withdrawal.
   Violation -> callback freezes the vault and refunds the amount to the safe address.

## Deployed contracts (testnets only, deployed 2026-12-03)

| Contract | Chain | Address |
|---|---|---|
| Vault | Base Sepolia | `0xca902f059f15E5Ac07c772Bdd0E06b15320c8993` |
| Guardian | Base Sepolia | `0x8964c732730a1e5840ED489DFAe04400Dd21ce04` |
| MockToken (demo asset) | Base Sepolia | `0x5E63c53507ff9938Da796d374D16beaa3bFaD959` |
| WalletSentinel | Reactive Lasna | `0x5E63c53507ff9938Da796d374D16beaa3bFaD959` |

## Closed-loop evidence (2026-12-03)

Full details in [docs/evidence-2026-12-03.md](docs/evidence-2026-12-03.md).

**Scenario A — compliant 500-token withdrawal approved**

| Stage | Tx |
|---|---|
| Origin request (Base Sepolia) | `0xbba5fd71ad7c5f79c4d3de9b6678742e616643c7411142224d83ff82ae66d827` |
| Reactive reaction (Lasna) | `0x8dfe6edcfd2265c0c42481db44ab9b44089fc720e05e0fd5990a3ee211c12d4c` |
| Callback execution (Base Sepolia) | `0x881b2d83535f55f85907031d681f46a8d19e18afa7abe94e6b5de7ae6f3268a0` |

**Scenario B — over-limit 1,500-token withdrawal blocked, vault frozen, refunded**

| Stage | Tx |
|---|---|
| Origin request (Base Sepolia) | `0x2d0316c5fc4f89cefc8f8dd5c32a00ff7398252dbdd2fc502260d83b04a1a9d7` |
| Reactive reaction (Lasna) | `0x0996c89c387ff5ca4f18a7ef09cdb1173bd1b054cc7b3e07cd1c04692aef5a46` |
| Callback execution (Base Sepolia) | `0x05ed3d961c76610ca4d6d3de0d7a949de74e44bc67ee3a8c4902e8adde774de6` |

Owner unfreeze after Scenario B: `0x851df0cc38ec328ab5c5678d46bde1d039a123e84cdf92e25020725e7475ec9c`

## Tests

Foundry test suite: 22/22 passing (`forge test` in `contracts/`), including a
Guardian callback authorization fix (`onlyServiceProvider` + `onlyCallbackSender`)
added before deployment.

## Layout

- `contracts/` — Foundry project (src, script, test)
- `frontend/` — static demo page listing contracts and closed-loop hashes
- `docs/` — design doc, deployment RUNBOOK, closed-loop evidence

Demo video: see DoraHacks submission.
