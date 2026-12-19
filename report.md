# Centrifuge Vault Development Kit: Security Review

| | |
|---|---|
| **Protocol** | Centrifuge: Vault Development Kit (VDK) |
| **Platform** | Sherlock (Audit Engine engagement) |
| **Review window** | November 2026 |
| **Official report** | TBD (results pending) |

---

## 1. Executive summary

Centrifuge tokenizes real-world assets. A pool is managed on one **hub** chain, which holds the balance sheet, the NAV and the share prices. It is distributed on **spoke** chains, where investors hold the pool's share tokens and enter and exit through vaults. Hub and spokes communicate over a cross-chain messaging layer; when they share a chain, messages are delivered locally.

The VDK is the vault layer on the spoke. Each `Vault` is immutable and serves one (pool, share class, asset) position. It implements ERC-4626, ERC-7540 (async requests), ERC-7575 and ERC-8161, with two lanes:

- **Async lane:** requests are pooled into buckets that the hub fills, and investors claim their pro-rata slice.
- **Instant lane:** trades execute at oracle prices on the spoke. A shortfall in the escrow is drawn from a liquidity route: a Basin credit line, or the pool's positions in other vaults for a fund of funds.

Product behaviour lives in pool-chosen plugins: a request policy, an instant policy, an oracle, a liquidity route, a settlement observer and the share token's role hook.

This review covered 19 files (2,690 nSLOC) during the November 2026 review window. It identified one issue:

| Severity | Count |
|---|---|
| Critical | 0 |
| High | 0 |
| Medium | 1 |
| Low | 0 |
| Informational | 0 |

The Medium issue (M-01) lets code controlled by another pool publish an inflated share price for a fund-of-funds pool during a multi-underlying instant redemption. The inflated price can then be realized against the pool's remaining holders.

Final severity: Medium.

---

## 2. Scope

| | |
|---|---|
| **Repository** | `centrifuge/protocol-internal` |
| **Language** | Solidity |
| **Chains** | EVM hub-and-spoke. The spoke half deploys only where the chain config sets `network.vaults`, which needs a raised contract-size limit (EIP-7954/EIP-7907 class). The hub half (`OrderBook`, `FeeRequestManager`) deploys on every chain. The VDK was not deployed on any chain at the time of the review. |

**Code availability.** The repository is private, and the audited commit is not reachable in the public `centrifuge/protocol` repository. `lib/` therefore holds a local copy of the snapshot for building the PoCs and is excluded from any published copy of this folder. See [lib/README.md](lib/README.md).

### Files in scope

| File | nSLOC |
|---|---:|
| `src/vaults/Vault.sol` | 920 |
| `src/vaults/libraries/BucketLib.sol` | 270 |
| `src/token/hooks/ShareTokenHook.sol` | 186 |
| `src/vaults/libraries/HorizonLib.sol` | 157 |
| `src/vaults/liquidity/VaultLiquidityRoute.sol` | 141 |
| `src/vaults/hub/OrderBook.sol` | 129 |
| `src/vaults/factories/VaultFactory.sol` | 104 |
| `src/vaults/liquidity/BasinLiquidityRoute.sol` | 103 |
| `src/vaults/hub/FeeRequestManager.sol` | 99 |
| `src/vaults/messaging/VaultRequestRouter.sol` | 95 |
| `src/vaults/libraries/RoleCheckLib.sol` | 83 |
| `src/vaults/messaging/libraries/RequestCallbackMessageLib.sol` | 78 |
| `src/vaults/libraries/VaultPricingLib.sol` | 76 |
| `src/vaults/policies/ReserveInstantPolicy.sol` | 72 |
| `src/vaults/oracles/SpokeOracle.sol` | 59 |
| `src/vaults/policies/RequestPolicies.sol` | 48 |
| `src/vaults/messaging/libraries/RequestMessageLib.sol` | 37 |
| `src/token/hooks/HookPolicies.sol` | 22 |
| `src/vaults/libraries/VaultRequestIdLib.sol` | 11 |
| **Total** | **2,690** |

### Out of scope

The following are out of scope and were treated as trusted to work as documented:

- `src/vaults/VaultRouter.sol`;
- the Centrifuge core (`src/core`: Hub, Spoke, Escrow, SnapshotQueue, Gateway, Envoy, holdings accounting);
- `StdHubPolicy` and the accounting managers (`NAVManager`, `SimplePriceManager`);
- `QueueManager` and the other `src/managers`;
- `src/misc` libraries, `GasService`, `src/deployment` and the deployment scripts;
- cross-chain messaging adapters and the Basin venue.

Also out of scope:

- issues already listed as known in the engagement documentation;
- MEV, front-running and sandwiching around price updates, fills and configuration;
- non-standard vault assets: the asset must be a plain ERC-20.

---

## 3. Severity classification

| Impact \ Likelihood | High | Medium | Low |
|---|---|---|---|
| **High** | Critical | High | Medium |
| **Medium** | High | Medium | Low |
| **Low** | Medium | Low | Low |

| Level | Definition |
|---|---|
| **Critical** | Direct, large loss of user or protocol funds, or permanent freezing, reachable by an untrusted actor with few or no preconditions. |
| **High** | Significant loss of funds or broken core functionality, reachable under realistic but non-trivial conditions. |
| **Medium** | Loss of funds or a broken guarantee that needs specific preconditions or states, or that is limited in size. Also a stated property or bound the code fails to enforce, with material impact. |
| **Low** | Minor loss, edge-case misbehaviour, or a deviation from spec with limited impact. |
| **Informational** | No direct security impact: code quality, documentation, or defence-in-depth suggestions. |

Severities in this report are as submitted to the contest. The platform's judging rules and the official results determine the final severity.

---

## 4. System overview

- A **pool** is defined on the hub. Its manager fills or cancels orders, publishes prices and configures plugins through `Hub.managerCall`, which reaches spoke contracts via the Envoy (`fromHub`).
- Every VDK **Vault** is a spoke manager of its pool. It never holds funds at rest: assets and parked shares sit in the pool's `Escrow`, and the vault moves them through `Spoke` calls (`noteDeposit`, `reserve`, `withdraw`, `issue`, `revoke`).
- **Async requests** are serialized by the singleton `VaultRequestRouter`, carried by the gateway to the hub, and booked in `OrderBook`. The reference manager `FeeRequestManager` wraps `OrderBook` with fees. One settlement callback per fill comes back and is applied to the vault as typed legs.
- **Instant trades** price from `SpokeOracle`, which carries hub-notified prices with age and skew bounds. They are sized and charged by the instant policy (`ReserveInstantPolicy`). A shortfall is drawn from the vault's `ILiquidityRoute`.
- **Share price** is a valuation computed on the hub from the pool's holdings. Spoke balance changes are queued in `SnapshotQueue` and submitted to the hub, for example by the permissionless `QueueManager.sync`. The manager then notifies the price to the spoke.

```mermaid
flowchart LR
    subgraph Spoke chain
        INV[Investor / controller]
        V[Vault<br/>ERC-4626/7540/7575/8161]
        RP[Request policy]
        IP[ReserveInstantPolicy]
        OR[SpokeOracle]
        LR[Liquidity route<br/>VaultLiquidityRoute / BasinLiquidityRoute]
        HK[ShareTokenHook<br/>role hook]
        SP[Spoke + Escrow + SnapshotQueue]
        VRR[VaultRequestRouter]
        QM[QueueManager.sync<br/>permissionless]
        ENV[Envoy]
        UV[Underlying vaults<br/>other pools]
        BV[Basin venue]
    end
    subgraph Hub chain
        HUB[Hub + holdings/NAV]
        OB[OrderBook]
        FRM[FeeRequestManager]
        PM[Pool hub manager]
    end

    INV -- "requestDeposit / requestRedeem<br/>instant deposit / redeem / claims" --> V
    V -- "onRequest" --> RP
    V -- "capacity / fee" --> IP
    V -- "prices + validity" --> OR
    V -- "onRoles" --> HK
    V -- "noteDeposit / reserve / withdraw / issue / revoke" --> SP
    V -- "provide (shortfall)" --> LR
    LR -- "release position, instant withdraw" --> UV
    LR -- "draw on credit line" --> BV
    V -- "request" --> VRR
    VRR -- "gateway message" --> OB
    PM -- "fill / cancel" --> OB
    PM -- "fill with fee" --> FRM --> OB
    OB -- "settlement callback" --> VRR
    VRR -- "approveDeposits / issueShares / revokeShares / fulfill*" --> V
    QM -- "submitQueued*" --> SP
    SP -- "queued deltas" --> HUB
    PM -- "notifySharePrice / notifyAssetPrice" --> HUB
    HUB -- "prices" --> OR
    PM -- "managerCall" --> HUB -- "fromHub config" --> ENV --> IP & LR & OR & HK
```

---

## 5. Areas reviewed

| Component | Files | Properties checked |
|---|---|---|
| Vault: async lane | `Vault.sol`, `BucketLib.sol`, `HorizonLib.sol` | The sum of contributors' folded and unfolded slices never exceeds a bucket's settled totals. Per-controller pending matches its contributions. The claimable ledger is backed by escrowed shares and redeem reservations. Claims round in the vault's favour. `settle` refuses over-settlement, unflushed, wrong-side and spent buckets. A fold that would overflow `uint128` is deferred, not saturated. Horizon eviction and gifted positions. |
| Vault: instant lane | `Vault.sol`, `VaultPricingLib.sol`, `ReserveInstantPolicy.sol` | Shares issued and burned match the value moved at oracle prices, with rounding in the vault's favour. Assets pulled equal assets accounted. A route draw is booked as delivered. Fees are strictly below 100%. Capacity and quotes match execution. The instant-or-claim lane choice cannot be switched by an untrusted party. |
| Escrow reservations | `Vault.sol` | Each unreserve matches a prior reserve. Payouts and refunds are paid only under this vault's redeem reason. There is no double release across cancels, fills and instant trades. |
| Role checks | `RoleCheckLib.sol`, `ShareTokenHook.sol`, `HookPolicies.sol` | Checks run before state changes, with figures matching the action. Every share and asset outflow passes the right role (Entry, Exit, Payout, Refund). Frozen accounts are refused. Membership follows each policy mask. |
| Request ids and transport | `VaultRequestIdLib.sol`, `VaultRequestRouter.sol`, `RequestMessageLib.sol`, `RequestCallbackMessageLib.sol` | A request id is bound to its vault, and a vault can only emit its own ids. Callbacks reach only the vault the registry records for (pool, share class, asset). Encoding and decoding are consistent. |
| Hub request managers | `OrderBook.sol`, `FeeRequestManager.sol` | Outstanding amounts cover fills and cancels, with `net <= amount` on cancels and non-zero output. Callbacks are locked to the gateway batch. Fees stay in bounds. Only in-policy calls pass `FeeRequestManager`. A manager can only act on its own pool. |
| Liquidity routes | `VaultLiquidityRoute.sol`, `BasinLiquidityRoute.sol` | A draw releases only the routing pool's holding. The underlying takes no more than was released, and residual shares are returned and noted. There is no double counting across vaults. A hostile underlying costs at most its position (**violated, see M-01**). The Basin receivable stays within its limit and credit, and the liability minted equals the amount drawn. |
| Oracle | `SpokeOracle.sol` | A price is valid only if set, unpaused, fresh within `maxAge` and within `maxSkew`. Pause and unpause authority. |
| Policies | `RequestPolicies.sol` | Bucket keys follow the batching rules. Windows and offsets behave as specified. |
| Deployment | `VaultFactory.sol` | The CREATE2 address commits to the position, plugins, horizon and variant. A vault the pool never links is inert. |
| Cross-pool isolation | All singletons | A pool's manager or components cannot move or lock another pool's funds or corrupt its state (**violated, see M-01**). |

---

## 6. Findings summary

| ID | Title | Severity | Status | Details |
|---|---|---|---|---|
| M-01 | Route draw is booked as cash before later underlyings release their shares, so code in another pool can publish an inflated share price and drain the routing pool's holders | Medium | Reported / pending official results | [findings/M-01-route-draw-booked-before-release](findings/M-01-route-draw-booked-before-release/README.md) |

---

## 7. Findings

### M-01: Route draw is booked as cash before later underlyings release their shares, so code in another pool can publish an inflated share price and drain the routing pool's holders

**Severity:** Medium 

- **Root cause:** `Vault._provideFromRoute` books the whole route draw as cash before `VaultLiquidityRoute.provide` releases the underlyings one by one. While a non-last underlying runs, the routing pool's books are overstated by the later takes.
- **Impact:** code of another pool running inside that window (for example a share-token hook two hops down the route graph) can call the permissionless `QueueManager.sync` and publish an inflated price. That price is then realized against the remaining holders. In the PoC:
  - an instant-lane sale returns +13.6% over fair value;
  - a routine fill over-pays a redemption by +22.7%, a 2.5% NAV-per-share loss for the remaining holders;
  - under a rate guard, the corrective sync is refused.
- **Fix:** each route books cash per take, together with the release that pays for it, and the vault no longer books the whole draw up front. See [fix.diff](findings/M-01-route-draw-booked-before-release/fix.diff).

Full detail, PoC and property test: [findings/M-01-route-draw-booked-before-release](findings/M-01-route-draw-booked-before-release/README.md).

---

## 8. Centralization and trust risks

These risks come from the documented trust model and are not findings.

| Role | What it can do | Worst case if compromised or malicious | Existing mitigations |
|---|---|---|---|
| **Root / protocol governance** | The only ward of every vault (`rely`/`deny`, `recoverTokens`). Controls core contracts through the guardian contracts. Can replace a pool's hub policy (`Hub.setPolicy`, break-glass). | Re-wires core contracts, replaces any pool's hub policy and removes its bounds, and recovers tokens from contracts it wards. Effectively full control of the protocol. | Granting Root ward access is timelocked (48 hours on mainnet; configurable up to 4 weeks). Vaults are immutable with no proxy. Vaults hold no funds at rest, so `recoverTokens` is not a drain path. |
| **Protocol / ops guardian** | Pauses cross-chain messaging on a chain immediately. Creates pools (`OpsGuardian.createPool`; pool onboarding is permissioned). | Halts fills, price updates and requests protocol-wide on a chain. Claims and the instant lane keep working until prices go stale. | Pause does not move funds. Claims keep working while paused. |
| **Pool hub manager** | Fills and cancels orders at prices and fees it chooses. Publishes share and asset prices. Sets instant terms, fees, routes, consent, limits, oracle pausers and the share-token hook. Links and unlinks vaults. Grants spoke-manager and Bridger roles. Moves pool assets. | Mis-prices fills or prices against its own investors. Freezes investors or swaps the hook to block claims. Moves pool assets. Through routes and hooks, can run code inside other pools' flows (see M-01). | Optional `StdHubPolicy`: time-locks out-of-policy calls (delay, expiry, escalation), bounds fill price deviation, fees, rebates and the share-price rate. Sentinels can veto pending authorizations. A manager is trusted only within its own pool. |
| **Spoke managers** (every vault, `QueueManager`, liquidity routes, others the pool names) | Move pool assets through the balance sheet on one chain (`noteDeposit`, `withdraw`, `deposit`, `issue`, `revoke`). | Move or mis-book the pool's spoke assets. | Granted only by the pool's hub manager. Vaults are immutable and their spoke calls are fixed by code. |
| **Hook managers** | Freeze and unfreeze investors and update members of a share token on the spoke immediately, outside the hub policy. | Freeze investors or block claims and transfers of that token. | Named per share token by the pool. Cannot move funds. |
| **Share-token wards** (added through the registrar) | Mint, burn and move the pool's share token with authorized transfers. | Mint unbacked shares or move investors' shares. | Added only by the pool's hub manager. Fully trusted by that pool. |
| **Oracle pausers** | Pause the pool's instant lane on one chain immediately. | Halt instant trading for the pool on that chain. Only the hub can unpause. | Cannot unpause or set prices. Naming a pauser waits out the hub policy's delay. |
| **Price / NAV updaters** (pool manager, `NAVManager`, `SimplePriceManager`, permissionless `QueueManager.sync`) | Compute and commit the pool's NAV and share price on the hub. `QueueManager.sync` is permissionless for pools that grant it the spoke-manager role. | A wrong committed price is traded against through the instant lane and used in fills (see M-01 for a non-privileged path to such a price). | `StdHubPolicy` share-price rate guard and `maxFulfillPriceDeviation`. `SpokeOracle` `maxAge` (canonical 1 day) and `maxSkew`. Oracle pause. |
| **Adapter manager / gateway manager** | Set or block the pool's message sessions and clear failed messages, so they can inject messages as if from the hub. | Forge hub messages for the pool: fills, prices and configuration. | Trusted by the pool and expected to be a multisig (not enforced in code). |
| **Messaging providers / relayers** | Deliver and verify cross-chain messages. | Delay or reorder delivery. Forgery requires compromising the adapter quorum. | Multiple adapters verify each message. Core guarantees exactly-once application. Failed messages are retryable. |
| **Basin liquidity provider** | Sets the credit per drawing vault on `BasinLiquidityRoute`. | Withdraws credit, which shrinks instant redemption capacity. | The line is the lower of the provider's credit and the pool's limit. Draws are booked as a liability. |
| **Sponsors** | Fund instant positions for controllers on vaults that allow them. | Put a controller's instant lane into claim mode on that side. | Per-vault allowlist set by the pool, empty by default. |

---

## 9. Disclaimer

This review was time-boxed and limited to the files and commit listed in the scope section. It is not a guarantee that the code is free of vulnerabilities, and finding no further issues does not mean none exist. Code changed after the audited commit, out-of-scope components, deployment configuration and off-chain operations were not reviewed. This report is not investment advice or an endorsement of the protocol.

Official report: TBD.
