# Centrifuge VDK: Threat model

Scope and commit: see [report.md](report.md) (`centrifuge/protocol-internal` @ `df05a1109ddeda145b310ca7ebf28e527f2cca7e`).

## 1. Assets

| Asset | Where it sits | What moves it |
|---|---|---|
| **Vault assets** (plain ERC-20, e.g. USDC) | The pool's `Escrow` on the spoke, under three states: reserved for a pending request, in the hub-accounted holding (counted in NAV), or earmarked for a redemption payout (`REASON_REDEEM`). The vault holds none at rest. | Vault through `Spoke.noteDeposit` / `reserve` / `unreserve` / `withdraw` / `withdrawReserved`; spoke managers through `Spoke.withdraw` / `deposit`. |
| **Share tokens** | Investors' wallets. Shares parked for pending redeems and claimable deposit shares sit in the `Escrow`. | Vault (`issue`, `revoke`, `withdrawShares`) and share-token transfers subject to the role hook. |
| **Pending requests** | Buckets and contributions in the vault (`BucketLib`), mirrored by orders in `OrderBook` on the hub. | `requestDeposit` / `requestRedeem`, the manager's fills and cancels, ERC-8161 transfers. |
| **Claimable ledger** | Per-controller `InvestmentState` in the vault, backed by escrowed shares and redeem reservations. | Folds (settlement, own claim, `foldRequest`) and claims. |
| **Pool positions in other vaults** (fund of funds) | Underlying vault shares held in the routing pool's `Escrow`. | `VaultLiquidityRoute.provide` (releases and redeems them on an instant exit); the pool's spoke managers. |
| **Basin credit and liabilities** | Venue liquidity; liability `AccountingToken`s in the pool's escrow. | `BasinLiquidityRoute.provide` / `repay`. |
| **Committed share and asset prices** | Hub (`ShareClassManager`), notified to `SpokeRegistry` and read through `SpokeOracle`. | Pool manager and NAV automation (`NAVManager`, `SimplePriceManager`), fed by queued spoke deltas submitted through `QueueManager.sync` or the manager. |

## 2. Actors

| Actor | Powers | Trust assumption | Worst case | Mitigation |
|---|---|---|---|---|
| **Investor / controller / operator** | Request, claim, trade instantly, transfer pending requests (where the policy allows), name operators. | Untrusted. | Extract value through rounding, lane switching or ordering; grief other investors. | Rounding favours the vault; lane is decided by the controller's own state; role checks before state changes; `nonReentrant` entrypoints. |
| **Attacker: manager of another pool** | Configures its own pool's hook, policies, routes and consents; holds shares of the victim pool. | Trusted only within its own pool; untrusted toward other pools (engagement trust model). | Runs code inside another pool's flows (hooks, nested routes) and corrupts that pool's price (**M-01**). | Consent by name for direct routes; staticcall-with-gas-cap for quotes; checked share deltas on draws. None covered the nested-route path in M-01. |
| **Keeper / anyone** | `flushRequest`, `foldRequest`, `QueueManager.sync` (for pools that grant it), gateway `retry`. | Untrusted; gas only. | Trigger state transitions at adversarial times; with M-01, publish a mid-draw price. | Permissionless calls are meant to be order-independent; `QueueManager.minDelay` (optional). |
| **Pool hub manager** | Fills and cancels at chosen prices and fees, publishes prices, sets plugins, routes, hooks, roles; moves pool assets. | Trusted within its pool. | Mis-prices or drains its own pool; through components, reaches other pools (cross-pool is in scope). | `StdHubPolicy` (time-locks, price-deviation, fee, rebate and rate bounds); sentinels; registry-bound `fromHub` targets. |
| **Admins: Root, protocol/ops guardian** | Root is the ward of every vault and core; replaces hub policies; the guardian pauses messaging and creates pools. | Fully trusted. | Protocol-wide control; halt messaging. | 48-hour Root timelock (mainnet); immutable vaults; vaults hold no funds at rest. |
| **Price / NAV updaters** (`NAVManager`, `SimplePriceManager`, the manager, `QueueManager`) | Compute and commit NAV and share price from queued holdings. | Trusted to compute correctly from the books they are given. | A correct computation over wrong books publishes a wrong price (**M-01**). | Rate guard and fill-deviation bounds in `StdHubPolicy`; `SpokeOracle` `maxAge` / `maxSkew`; oracle pause. |
| **Cross-chain messengers** (adapters, gateway, relayers) | Deliver and verify hub/spoke messages; `repay`/`retry`. | Trusted for delivery; exactly-once application inherited from core. | Delay or withhold fills and prices; a compromised adapter quorum forges messages. | Multi-adapter verification; guardian pause; retry of failed messages. |
| **Adapter / gateway manager** | Set or block the pool's sessions; clear failed messages. | Trusted by the pool (expected multisig). | Inject messages as if from the hub. | Pool's choice of holder; not enforced in code. |
| **Integrated external protocols**: underlying vaults (other pools), Basin venue, integrators | Underlyings answer quotes and run their own instant exit; Basin lends; integrators call standard interfaces. | Underlyings: hostile for reads, consented by name. Basin: trusted for solvency, out of scope. | Underlying misreports or re-enters; Basin withdraws credit; integrators mis-handle dual-mode semantics. | `QUOTE_GAS` staticcalls; `ExcessShares` / `ExcessSharesTaken`; delivery measured on the vault's balance; documented conformance deviations. |
| **Sponsors, hook managers, oracle pausers, share-token wards** | Fund positions; freeze members; pause the instant lane; mint/burn/move shares. | Trusted by the pool that names them. | Block an investor's lane or claims; mint unbacked shares (wards). | Named only by the pool's hub manager; per-vault and per-token scope. |

## 3. Trust boundaries and external dependencies

- **Pool ↔ pool.** Singletons (`VaultLiquidityRoute`, `ReserveInstantPolicy`, `SpokeOracle`, `OrderBook`, `FeeRequestManager`, `VaultRequestRouter`, `ShareTokenHook`) are shared by every pool. The registry, not caller-supplied addresses, decides which pool a call is for. A fund of funds deliberately crosses this boundary: it calls into other pools' vaults, which can call further pools' vaults. **M-01 lives on this boundary.**
- **Spoke ↔ hub.** Spoke balance changes are queued (`SnapshotQueue`) and submitted to the hub. The hub prices the pool from the submitted books. Anything that can trigger a submission while the spoke books are transiently unbalanced can publish a wrong price.
- **Price / NAV sources.** Hub-computed share price (NAV automation or manager input) and hub-notified asset prices, delivered to `SpokeOracle`. The instant lane trusts them within `maxAge` and `maxSkew`. Async claims ignore them and use the stored ledger.
- **Cross-chain messaging.** The gateway plus the pool's adapter set. Exactly-once application and retry come from core. When hub and spoke share a chain, nothing crosses the gateway.
- **Tokens.**
  - The vault asset must be a plain ERC-20 (no fee-on-transfer, rebasing, hooks, pausing or blocklists). Other tokens over-note the holding and are excluded by onboarding.
  - Share tokens are Centrifuge `ShareToken`s whose transfers call a pool-chosen hook. The hook is untrusted code from the perspective of every other pool whose flows move that token. That includes a fund of funds releasing its position, which calls the underlying's hook (**relevant to the M-01 fix**).
- **Basin.** A third-party venue. Its solvency and terms are out of scope; the route measures delivery and books a liability.

## 4. Economic attack analysis: M-01

### Setup (from the PoC)

| Parameter | Value |
|---|---|
| Victim pool P | Fund of funds with routes `[q1, u2]`. q1 is an honest fund of funds (pool Q) that routes into r1 of the attacker's pool R. |
| Asset and price | USDC, all positions valued at par 1.0. No instant fees. |
| P supply | 2,000 shares (two-hop test); 2,200 shares (realization tests: 2,000 honest + 200 attacker) |
| P's positions | q1: 300 USDC; u2: 1,500 USDC; the rest is free cash in the escrow |
| Trigger | An honest investor's instant withdraw that spans both underlyings |
| Attacker capital | 200 USDC of P shares bought at par before the trigger |
| Attacker setup | Controls pool R, two hops down P's route graph. Swaps R's share-token hook for one that calls `QueueManager.sync(P, …)` from `onRoles`. |

### Cost versus profit

| Item | Instant-lane sale (`testInstantLaneRealizationAfterInPolicyNotify`) | Fill over-payment (`testRealizedLossThroughFeeRequestManagerFulfill`) |
|---|---|---|
| Published price | 1.1364 (later take 300 / supply 2,200) | 1.2273 (later take 500 / supply 2,200) |
| Capital at risk | 200 USDC of P shares; recovered in full | 200 USDC of P shares (100 redeemed, 100 still held) |
| Fees | 0 (`ReserveInstantPolicy` configured with 0 bps) | 0 (no fee configured on the fill) |
| Cross-chain message fee (hub and spoke on different chains) | About 1.05e6 wei per `QueueManager.sync`, paid by the hostile hook | Same |
| Flash loan | Not used and not useful: shares must be held before the draw, and realization needs a later manager `notifySharePrice` or fill in another transaction | Same |
| **Attacker receives** | 227.27 USDC for 200 shares | 122.73 USDC for 100 shares |
| **Attacker profit** | **+27.27 USDC (+13.6% on the position)** | **+22.73 USDC (+22.7% on the redeemed shares)** |
| **Victims' loss** | 27.27 USDC, borne by the remaining 2,000 shares | 22.73 USDC; remaining holders' NAV per share 1.000000 → 0.974747 (−2.5%) |

Assumptions:

- Par prices and identity valuation.
- The honest exit happens in the attacker's window.
- The pool manager performs a routine in-policy `notifySharePrice` or fill afterwards.
- The attacker's own exit has instant capacity (escrow cash plus route capacity).
- No `minDelay` or rate guard interferes. Under a rate guard (`testRateGuardLocksInflatedPrice`) the inflated price (1.0904) passes and the corrective sync is refused, which extends the window rather than shrinking it.

### How profit scales

Per episode, the price error is (sum of later takes T) / (supply S). The attacker's profit from selling a shares at the inflated price is about a × T / S, and the remaining holders lose the same amount.

The first row is the PoC. The other rows are modelled with the same formula and assume par prices, zero fees, and enough instant capacity for the attacker's exit. They are not run on-chain.

| Pool supply S (par 1.0) | Later take T in the draw | Price error T/S | Attacker shares sold a | Attacker profit ≈ a·T/S (USDC) | Remaining holders' loss (USDC) |
|---:|---:|---:|---:|---:|---:|
| 2,200 (PoC) | 300 | 13.64% | 200 | 27.27 | 27.27 |
| 1,000,000 | 50,000 | 5% | 50,000 | 2,500 | 2,500 |
| 1,000,000 | 200,000 | 20% | 100,000 | 20,000 | 20,000 |
| 10,000,000 | 500,000 | 5% | 500,000 | 25,000 | 25,000 |
| 10,000,000 | 2,000,000 | 20% | 1,000,000 | 200,000 | 200,000 |

Real figures depend on how large P's later routes are relative to supply. They also depend on the instant capacity available for the attacker's exit, and on whether a rate guard.
## 5. Operational risks

- **Upgrades.** Vaults are immutable with no proxy; a fix ships as a new `variant`, so already-deployed vaults keep a bug until the pool migrates to a new vault. In particular, M-01's fix changes `Vault` and both routes, so existing fund-of-funds vaults must be redeployed and re-linked. Core is upgradeable through Root's timelock.
- **Pausing.** The guardian pauses messaging per chain (claims and the instant lane keep working until prices go stale); oracle pausers pause a pool's instant lane on one chain; only the hub unpauses. There is no vault-level pause for async claims, by design.
- **Key management.** Root (timelocked), the pool hub manager, adapter and gateway managers, hook managers and share-token wards are single points of failure for their scope; the docs expect multisigs but the code does not enforce them.
- **Stale or wrong prices.** The instant lane trades at the last notified price until `maxAge` (1 day on the canonical oracle) unless a pauser acts. A wrong committed price, from manager error or from M-01, is traded against immediately once notified. A rate guard can lock a wrong price in place (M-01, persistence).
- **Liquidity.** A Basin line or underlying vault that withdraws capacity shrinks instant redemptions; over-reservation clears only on the next draw.

## 6. Mapping the finding to the threat model

| Finding | Threat / broken assumption | Boundary | Actors |
|---|---|---|---|
| **M-01** | Broken assumption: "a route draw is booked before the route runs, so a permissionless sync from inside the route sees both the cash and the holding". This holds for one underlying, but with several the cash for later takes is booked before their holdings are released. Also broken: "a misbehaving underlying costs at most the position in it". | Pool ↔ pool (fund-of-funds routing, including nested routes the victim never chose) and spoke ↔ hub (a queued-delta submission while the books are unbalanced). | The attacker (manager of another pool, possibly two hops away) uses the permissionless `QueueManager.sync`. Realized through the honest pool manager's routine `notifySharePrice` or fill. Victims are the routing pool's remaining holders. |
