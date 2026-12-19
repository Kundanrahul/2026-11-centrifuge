// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.28;

import {M01Setup} from "./PoC.t.sol";

/// @title  M-01 property: a route draw cannot be priced mid-draw
/// @notice Protocol property (SPECIFICATION.md, "A route draw is booked before the route runs"): while a
///         fund-of-funds vault draws liquidity from its routes, the routing pool's books balance at every external
///         call, so a permissionless `QueueManager.sync` fired by code the pool does not control publishes the pool's
///         true NAV per share.
///
///         Tested as: a non-privileged actor two hops down the route graph cannot move the routing pool's hub share
///         price more than 0.01% away from its NAV per share during an instant redemption, for any exit size
///         that spans both underlyings. The pool holds only cash and par-valued vault shares and charges no fees,
///         so its true NAV per share is exactly 1.0 before, during and after the draw.
///
///         Fails on the audited code (from +0.05% at a 1 USDC later take to +70% in the fuzzed range). Passes with fix.diff applied.
/// forge-config: default.isolate = true
/// forge-config: default.fuzz.runs = 64
contract M01_RouteDrawPriceProperty is M01Setup {
    uint256 constant MAX_DEVIATION = 1e14; // 0.01%, in 1e18 relative units

    /// @param exit Assets an honest investor withdraws instantly. Bounded so the draw needs both underlyings:
    ///        P holds 200 free cash and 300 in q1, so anything above 500 reaches u2.
    function testFuzz_NonPrivilegedSyncDuringRouteDrawPublishesTrueSharePrice(uint256 exit) public {
        exit = bound(exit, 501e6, 1900e6);

        _build();
        _invest(INVESTOR_A, 2000e6);
        _deployIntoUnderlyings();
        _syncAll();
        assertEq(_topPrice().raw(), 1e18, "par before the draw");

        _armR();
        skip(1);
        vm.prank(INVESTOR_A);
        topVault.withdraw(exit, INVESTOR_A);
        assertFalse(hostile.armed(), "the third-party sync fired inside the draw");

        assertApproxEqRel(
            _topPrice().raw(), 1e18, MAX_DEVIATION, "routing pool's share price moved by a sync from inside the draw"
        );
    }
}
