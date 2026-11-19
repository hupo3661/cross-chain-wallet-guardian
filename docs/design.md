# Wallet Sentinel — Design

A cross-chain wallet guard for the **Reactive Omni Buildathon** (track: *Set It and Forget It*).

A user's vault on an origin chain (Base Sepolia) never moves funds on its own. Every
withdrawal is a *request* that is independently checked by a Reactive contract on the
Reactive Lasna testnet against three user-defined rules — per-transaction limit,
recipient whitelist, and daily cumulative limit. Compliant requests are approved via a
Reactive callback and executed; violating requests trigger a callback that **freezes
the vault and refunds the blocked amount to the user's pre-set safe address**.

The design follows the current **Omni** programming model throughout: `react()` is
guarded by `onlySystem`, and callbacks are requested exclusively through the system
contract's `requestCallbackV_1_0`. The legacy patterns (`vmOnly`, emitting `Callback`
events) are not used anywhere.

---

## 1. Contracts and responsibilities

| Contract | Chain | File | Responsibility |
|---|---|---|---|
| `Vault` | Origin chain (Base Sepolia) | `contracts/src/Vault.sol` | Custodies one ERC-20 asset. Owns the canonical policy config (limits, whitelist, safe address). Creates withdrawal requests, reserves funds, and — only on Guardian instruction — executes or freezes/refunds. |
| `WalletSentinel` | Reactive Lasna | `contracts/src/WalletSentinel.sol` | The reactive guard. Subscribes to Vault events, mirrors the policy config, adjudicates every withdrawal request inside `react()`, and requests the approve/block callback via `requestCallbackV_1_0`. |
| `Guardian` | Origin chain (Base Sepolia) | `contracts/src/Guardian.sol` | Callback landing pad. Authenticates that a callback really originates from WalletSentinel (Omni injected-sender convention) and forwards the verdict to the Vault. It is the only address the Vault accepts instructions from. |

Supporting test doubles (not part of the submission): `contracts/test/mocks/MockToken.sol`
(a mintable ERC-20) and `contracts/test/mocks/SentinelMockSystem.sol` (a system-contract
stand-in that records callback requests and delivers them in-process, so the full loop
can be tested locally in Foundry).

### Policy split (deliberate)

The Vault enforces only **structural invariants**: caller is the owner, vault is not
frozen, recipient is non-zero, amount is positive, and unreserved balance covers the
request. All **policy checks** (limits, whitelist, daily cap) live in `WalletSentinel.react()`.
This is the point of the product — the reactive layer does real work — and it keeps the
on-chain evidence meaningful: an executed withdrawal proves an independent network
checked it.

## 2. Event flow

```
Origin chain (Base Sepolia)                Reactive Lasna                     Origin chain
───────────────────────────                ──────────────                     ────────────
Vault.requestWithdrawal(to, amount)
  └─ emit WithdrawalRequested(id, to, amount, day)
        ─────────────────────────────────►  WalletSentinel.react(log)
                                              checks, in order:
                                                1. amount > singleLimit ?
                                                2. to not whitelisted ?
                                                3. dailyApproved[day] + amount > dailyLimit ?
                                              emit WithdrawalApproved / ViolationDetected
                                              SYSTEM.requestCallbackV_1_0(config)
        ◄─────────────────────────────────  callback delivered by Reactive network
                                                                             Guardian.approveWithdrawal(sentinel, id)
                                                                               └─ Vault.executeWithdrawal(id) → funds to recipient
                                                                             — or —
                                                                             Guardian.blockWithdrawal(sentinel, id, reason)
                                                                               └─ Vault.freezeAndRefund(id, reason)
                                                                                    → vault frozen, amount refunded to safe address
```

### Subscribed events (all emitted by `Vault`)

| Event | topic1 | topic2 | `data` | Purpose |
|---|---|---|---|---|
| `WithdrawalRequested(uint256,address,uint256,uint256)` | withdrawal id | recipient | `abi.encode(amount, day)` | Triggers adjudication of one withdrawal request. |
| `WhitelistUpdated(address,bool)` | account | — | `abi.encode(allowed)` | Keeps the Sentinel's whitelist mirror in sync. |
| `LimitsUpdated(uint256,uint256)` | — | — | `abi.encode(singleLimit, dailyLimit)` | Keeps the Sentinel's limit mirrors in sync. |

The `day` value (UTC day number, `block.timestamp / 1 days`) is computed on the origin
chain and carried inside the event, so daily-limit accounting never depends on
cross-chain clock agreement. All timing uses timestamps, never block numbers.

### Config mirroring

The Vault is the source of truth for policy. WalletSentinel receives the initial limits
and whitelist in its constructor and then stays in sync purely by consuming
`WhitelistUpdated` / `LimitsUpdated` events — there is no admin backdoor that changes
Sentinel policy without a corresponding Vault event.

## 3. Callback flow

1. `WalletSentinel._checkWithdrawal` builds the payload with
   `abi.encodeWithSignature("approveWithdrawal(address,uint256)", address(0), id)` or
   `abi.encodeWithSignature("blockWithdrawal(address,uint256,uint8)", address(0), id, reason)`.
   The first argument is a deliberate `address(0)` placeholder: per the Omni callback
   convention, the callback proxy **injects the reactive contract's own address** there
   on delivery.
2. The callback is requested via
   `SYSTEM.requestCallbackV_1_0(CallbackConfiguration_V_1_0{ chainId: originChainId, recipient: guardian, gasLimit, payload })`
   with per-verdict gas limits (block > approve, because a block includes an ERC-20
   refund transfer).
3. On the origin chain, `Guardian` (built on the official `AbstractCallback`) guards
   both entry points with `onlyCallbackSender(injectedSender)`, which reverts unless
   the injected sender equals WalletSentinel's address. Only then does it call into the
   Vault, which in turn only accepts calls from `Guardian`.

Reason codes shared by all three contracts: `0 = none`, `1 = single limit exceeded`,
`2 = recipient not whitelisted`, `3 = daily limit exceeded`. Checks run in that fixed
order; the first violation hit is the recorded reason. Only *approved* amounts consume
daily quota — a blocked attempt does not reduce what the user can still legitimately
withdraw that day.

## 4. Withdrawal lifecycle

```
requestWithdrawal ─► Pending ──approve callback──► Executed   (funds → recipient)
                       │
                       └──block callback──► Rejected          (funds → safe address,
                                                                 vault frozen)
Frozen vault: new requests revert. The owner unfreezes manually with Vault.unfreeze()
after reviewing the on-chain alert — unfreezing is intentionally a human action.
```

While a request is `Pending`, its amount is tracked in `Vault.reserved`, and the
request-time balance check uses `balance - reserved`, so concurrent pending requests
cannot over-commit the vault. If the Sentinel never reacts (network downtime, unpaid
reactive debt), the request simply stays `Pending` and **no funds move** — the failure
mode is fail-closed.

## 5. Evidence map (for the demo and the judges)

A complete loop leaves three independently verifiable transactions:

1. **Origin event tx** — `Vault.WithdrawalRequested` on the origin chain.
2. **Reaction tx** — `WalletSentinel.WithdrawalApproved` / `ViolationDetected` on Lasna.
   Both events index the origin transaction hash (`originTxHash`), so the reaction can
   be tied back to the exact request that caused it.
3. **Callback tx** — `Guardian.WithdrawalApproved` / `WithdrawalBlocked` plus
   `Vault.WithdrawalExecuted` / `Vault.WithdrawalBlocked` + `VaultFrozen` on the origin
   chain.

## 6. Security considerations

- **Callback spoofing** — the highest-risk surface. Mitigated by the Omni injected-sender
  check (`onlyCallbackSender`) on every Guardian entry point, plus the Vault accepting
  execution instructions from the Guardian address only. Two independent checks must
  both fail for a forged verdict to move funds.
- **Reaction spoofing** — `react()` is `onlySystem`; the Sentinel additionally ignores
  any log whose `chainId` or emitting contract does not match the configured vault.
- **Reentrancy** — all Vault fund-moving entry points are `nonReentrant`-guarded and
  follow checks-effects-interactions (state and accounting are updated before the
  ERC-20 transfer; events are emitted before the external call and disappear if it
  reverts).
- **Over-commitment** — the `reserved` ledger prevents pending requests from jointly
  exceeding the vault balance.
- **Fail-closed defaults** — no approval, no movement. A frozen vault rejects new
  requests. Unfreezing requires the owner's key and is a deliberate, on-chain action.
- **Debt / liveness (operational)** — a Reactive contract that falls into debt stops
  being called *silently*. Before any demo, the deployment checklist requires funding
  the Sentinel and verifying `debt == 0`; because of the fail-closed design, an outage
  delays withdrawals but can never misroute funds.
- **Gas discipline in `react()`** — adjudication is O(1) storage reads/writes, far
  below the 900k reaction gas cap. No loops over user-controlled data (the constructor's
  initial-whitelist loop runs once at deployment, not in `react()`).
- **Known limitations** — (a) Policy mirrors are eventually consistent: a Vault config
  change applies to Sentinel decisions only after its event is delivered; requests
  created in the gap are judged under the previous config. (b) One asset per vault.
  (c) The daily window is a UTC calendar day, not a rolling 24 h window. All three are
  acceptable for the testnet product scope and are documented rather than hidden.

## 7. Deployment wiring order

```
1. Deploy Vault(asset, safeAddress, singleLimit, dailyLimit)          (origin chain)
2. Deploy WalletSentinel(originChainId, vault, address(0), limits, initialWhitelist)  (Lasna)
3. Deploy Guardian(callbackProxy, sentinelAddress, vault)             (origin chain)
4. Vault.setGuardian(guardian);  WalletSentinel.setGuardian(guardian)
5. Fund WalletSentinel on Lasna; verify debt(sentinel) == 0
6. Owner deposits into Vault; set whitelist/limits on Vault (events sync the Sentinel)
```

## 8. Local testing

Foundry tests simulate the whole loop in one EVM context: the mock system contract is
etched to `0x8888888888888888888888888888888888888888`, real Vault events are converted
to `LogRecord`s and fed to `react()`, and the mock delivers requested callbacks exactly
the way the callback proxy does (including sender injection). Covered paths: compliant
approval end-to-end, single-limit block, non-whitelist block, daily-limit block,
freeze → unfreeze → resume, config-mirror sync (limits and whitelist removal),
non-system `react()` rejection, foreign log filtering, callback-request recording with
delivery disabled, and Vault/Guardian unit-level authorization. Latest run:
**21/21 passing, zero compiler/lint warnings** — see `docs/test-output-2026-11-19.txt`.
