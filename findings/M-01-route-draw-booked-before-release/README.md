# M-01: Route draw is booked as cash before later underlyings release their shares, so code in another pool can publish an inflated share price and drain the routing pool's holders

| | |
|---|---|
| **ID** | M-01 |
| **Severity (as submitted)** | Medium |
| **Status** | Accepted |
| **Contracts** | `Vault`, `VaultLiquidityRoute` (fix also touches `BasinLiquidityRoute` and the `ILiquidityRoute` natspec) |


## Affected code

Line numbers are at the audited commit.

| Location | What it does |
|---|---|
| `src/vaults/Vault.sol:1199-1211` (`_executeInstantRedeem`) | Computes the escrow shortfall `routed` and calls `_provideFromRoute(routed)` |
| `src/vaults/Vault.sol:1354-1361` (`_provideFromRoute`) | Line 1355 books the **whole** draw as cash (`spoke.noteDeposit(..., assets)`); line 1357 then calls `liquidityRoute.provide` |
| `src/vaults/liquidity/VaultLiquidityRoute.sol:75-93` (`provide`) | Walks the routes in order, releasing and redeeming one underlying at a time |
| `src/vaults/liquidity/VaultLiquidityRoute.sol:159-200` (`_redeem`) | Line 174 releases this underlying's position (`spoke.withdraw`); line 177 calls the underlying (`IAsyncVault(underlying).withdraw`), which is code the routing pool does not control |
| `src/vaults/policies/interfaces/IVaultPlugins.sol:229-232` (`ILiquidityRoute.provide` natspec) | States the vault books the draw before calling the route |
| `src/managers/spoke/QueueManager.sol:55-86` (`sync`, out of scope, unchanged) | The permissionless entry point used to publish the price from inside the window |

## Root cause

`Vault._provideFromRoute` books the entire route draw as cash before the route runs:

```solidity
function _provideFromRoute(uint128 assets) internal {
    spoke.noteDeposit(poolId, scId, asset, 0, assets);          // whole draw booked as cash up front
    uint256 balance = IERC20Metadata(asset).balanceOf(address(this));
    liquidityRoute.provide(address(this), assets);
    ...
}
```

`VaultLiquidityRoute.provide` then releases and redeems each underlying in turn:

```solidity
for (uint256 i; i < underlying.length && remaining > 0; i++) {
    (uint256 capacity, uint128 held, address shareToken) = _capacity(vault, details, escrow, underlying[i]);
    uint128 take = MathLib.min(remaining, capacity).toUint128();
    if (take == 0) continue;
    _redeem(vault, details, underlying[i], shareToken, take, held);   // spoke.withdraw(shares), then underlying.withdraw(...)
    remaining -= take;
}
```

Booking up front only balances when a single underlying funds the whole draw. With two or more, every non-last underlying runs while the routing pool's queued books hold the full cash note but only the positions released so far. The pool is overstated by the sum of the later takes.

Code controlled by another pool runs inside that window: the underlying's share-token hook, its instant policy, or a vault two hops away when the underlying is itself a fund of funds. That code can call the permissionless `QueueManager.sync` and publish the inflated price as the routing pool's hub share price.

The code and spec state the opposite guarantee:

- the spec row "A route draw is booked before the route runs" (marked `y`);
- the `_provideFromRoute` natspec;
- the `VaultLiquidityRoute` natspec, which says a misbehaving underlying "costs at most the position in it".

Here the mispricing equals the *later* takes, not the misbehaving underlying's position.

## Impact

**Who loses:** every holder of the routing pool P. The loss goes to an attacker who holds P shares and controls a pool reachable in P's route graph. P never has to list, consent to or be able to veto that pool.

**What is lost, from the PoC.** P has 2,000 shares at par 1.0 and routes [q1, u2]. q1 belongs to an honest fund of funds Q, which routes into r1 of the attacker's pool R.

| Realization path | Published price | Attacker receives | Fair value | Excess |
|---|---|---|---|---|
| Instant-lane sale after a routine in-policy `notifySharePrice` (no manager fill) | 1.1364 | 227.27 USDC for 200 shares | 200.00 | +27.27 USDC (+13.6%) |
| `FeeRequestManager.fulfill` of a pending redeem in the window | 1.2273 | 122.73 USDC for 100 shares | 100.00 | +22.73 USDC (+22.7%) |

In the fill case, the remaining holders' NAV per share drops from 1.000000 to 0.974747, a loss of 2.5% per episode.

**Persistence:**

- With on-chain accounting and a share-price rate guard on P's `StdHubPolicy`, the inflated move (1.0904) passes the guard, and the corrective sync an hour later reverts with `HubRegistry.Unauthorized`. The wrong price stands until someone grants an authorization through the policy.
- With `QueueManager.minDelay` set, the attacker can set `lastSync` and block corrective syncs for the whole delay.
- `maxFulfillPriceDeviation` is measured against the inflated price, so honest fills at the true price fall out of policy.

**Scale:** the price error is (sum of later takes) / supply per episode, as in the two-hop test: 500 / 2,000 gives 1.25. The extractable value scales with that error and with the attacker's position.

## Likelihood and preconditions

- P runs the documented fund-of-funds setup: a vault using `VaultLiquidityRoute` with two or more routes, and an instant lane (`ReserveInstantPolicy`).
- P grants `QueueManager` the spoke-manager role, as documented for pools with permissionless or sync deposits, and uses on-chain NAV automation (`NAVManager` and `SimplePriceManager`).
- The attacker controls a pool whose code runs during a non-last underlying's leg, either directly (a listed underlying's own pool) or two hops away (a vault reached by a listed fund-of-funds underlying). Per the engagement's trust model, a pool manager is trusted only within its own pool, and a component of one pool that harms another pool is in scope.
- Any instant redemption from P must exceed P's free escrow cash plus the first underlying's take. Any investor triggers this in normal use, and the attacker can trigger it too.
- Realization needs a routine in-policy `notifySharePrice`, or a fill, after the inflation. No trusted party acts maliciously or out of order.
- The hook can be honest when P sets its routes and be swapped later through the normal share-token path.

## Attack path

1. P routes [A, B]. A belongs to another pool and is itself a fund of funds whose route reaches a vault of the attacker's pool R. In the direct variant, A's own pool is the attacker.
2. The attacker buys P shares at the fair price.
3. R swaps its share-token hook for a contract whose `onRoles` calls `QueueManager.sync(P, sc, [asset, A-share])` once.
4. Any investor, or the attacker, instant-redeems from P for more than P's free cash plus A's take, so the draw spans A and B.
5. During A's leg, R's vault runs inside P's window. The hook fires the sync, and P's hub price is published inflated by B's pending take.
6. A routine in-policy `notifySharePrice` pushes the price to the spoke. The attacker sells P shares through the instant lane above fair value, or a pending redeem of the attacker is filled at the inflated price.
7. Optional: under a rate guard or `QueueManager.minDelay`, corrective syncs revert and the attacker repeats step 6.

The attack also works when hub and spoke are on different chains: the hostile hook pays for the `QueueManager.sync` messages itself.

## Proof of concept

[`PoC.t.sol`](PoC.t.sol) builds on the protocol's `EndToEndFlows` integration base. Run from the audit folder root:

```bash
FOUNDRY_PROFILE=ir forge build     # once: the deployer loads OnchainPM bytecode from out-ir/
forge test --match-path 'findings/M-01-route-draw-booked-before-release/PoC.t.sol' -vv
```

Expected: 4/4 PASS on the audited code.

| Test | Shows |
|---|---|
| `testTwoHopInflationPNeverChoseAttacker` | R's hook publishes P's hub price at 1.25e18 (par 1e18); P never listed or consented to R; an honest re-sync restores 1e18 |
| `testInstantLaneRealizationAfterInPolicyNotify` | Committed price 1.1364e18; attacker receives 227.27 USDC for 200 shares |
| `testRealizedLossThroughFeeRequestManagerFulfill` | Price 1.2273e18 in the window; 122.73 USDC for 100 shares; remaining holders' NAV/share 1.000000 to 0.974747 |
| `testRateGuardLocksInflatedPrice` | Inflated move 1.0904e18 passes the rate guard; the corrective sync reverts `HubRegistry.Unauthorized` |

The test contracts carry `/// forge-config: default.isolate = true`, so each top-level call runs as its own transaction, as on a real chain. Without it, `QueueManager`'s per-transaction (transient-storage) duplicate filter would carry over from the setup's syncs into the attack.

### Property test

[`Invariant.t.sol`](Invariant.t.sol) tests the property the bug breaks: *a non-privileged actor cannot move the routing pool's hub share price more than 0.01% away from its NAV per share during a route draw.* It fuzzes the exit size over every draw that spans both underlyings.

```bash
forge test --match-path 'findings/M-01-route-draw-booked-before-release/Invariant.t.sol'
```

- Audited code: **FAIL**. The smallest input (a 1 USDC take from u2) already moves the price by +0.05%, and the range reaches +70%.
- With `fix.diff` applied: **PASS** (64 runs).

## Recommended fix

Book the cash per take, inside the route, together with the release that pays for it, instead of booking the whole draw in the vault before the route runs. See [`fix.diff`](fix.diff), against the audited commit. Apply it from `lib/centrifuge-protocol` with `git -c core.autocrlf=false apply ../../findings/M-01-route-draw-booked-before-release/fix.diff`. Setting `core.autocrlf=false` stops Windows from rewriting line endings; revert with the same command plus `-R`.

With the patch applied:

- the property test passes;
- the four PoC tests fail at their inflation assertions, because the published price stays at 1.0e18 and the redemptions still complete;
- the protocol's own route and vault suites pass (201/201): `test/vaults/*LiquidityRoute*`, `LiquidityRouteIntegration`, `CrossPoolIsolation`, `Vault`, `VaultInvariants`, `test/integration/FundOfFunds*` and `Basin*`.

- `Vault._provideFromRoute`: drop the up-front `spoke.noteDeposit`.
- `VaultLiquidityRoute._redeem`: `spoke.noteDeposit(take)` immediately before `spoke.withdraw` releases that underlying's shares. `Spoke.withdraw` queues the release before transferring, so both the share-token transfer hook and the underlying's `withdraw` see this take's cash and this take's release, and nothing of later takes.
- `BasinLiquidityRoute.provide`: book the cash next to the liability it already books, before calling the venue.
- `ILiquidityRoute.provide` natspec: the route, not the vault, books what it provides.
- Tests:
  - `test/vaults/BasinLiquidityRoute.t.sol`: the mocked spoke also accepts `noteDeposit`.
  - `test/vaults/LiquidityRouteIntegration.t.sol`: `testTheDrawIsBookedBeforeTheRouteRuns`, which pinned the old up-front booking, becomes `testTheVaultLeavesBookingTheDrawToTheRoute`.

A route-only alternative is not enough: releasing every position first and then redeeming leaves the window open during the release pass. Each release transfers an underlying's share token, which calls that token's hook while later positions are still unreleased. A transient "draw in progress" flag that makes `QueueManager.sync` or `Spoke.submitQueuedAssets` revert would also close the window, but it changes out-of-scope core contracts.

Third-party `ILiquidityRoute` implementations must adopt the new booking rule.
