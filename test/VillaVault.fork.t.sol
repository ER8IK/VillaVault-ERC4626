// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {VillaVault} from "../src/VillaVault.sol";
import {IMaplePool} from "../lib/pool-v2/contracts/interfaces/IMaplePool.sol";
import {IMaplePoolManager} from "../lib/pool-v2/contracts/interfaces/IMaplePoolManager.sol";
import {IMapleWithdrawalManager} from "../lib/withdrawal-manager-queue/contracts/interfaces/IMapleWithdrawalManager.sol";

/// @title  VillaVaultForkTest
/// @author Erik Lochashvili
/// @notice Mainnet fork tests — run against real Maple Syrup USDT pool state.
///         These tests confirm that VillaVault correctly integrates with the live
///         Maple protocol: real share pricing, real withdrawal queue mechanics.
///
/// @dev    Run with:
///           forge test --match-path test/VillaVault.fork.t.sol \
///                      --fork-url $MAINNET_RPC_URL -vvv
contract VillaVaultForkTest is Test {
    /*//////////////////////////////////////////////////////////////
                        MAINNET ADDRESSES
    //////////////////////////////////////////////////////////////*/

    address constant USDT        = 0xdAC17F958D2ee523a2206206994597C13D831ec7;
    address constant MAPLE_POOL  = 0x356B8d89c1e1239Cbbb9dE4815c39A1474d5BA7D;
    address constant FEE_RECIPIENT = 0xe9D4dD7646C604930C9843D49e5f6DBDF6AA523B;

    /// @dev Large USDT holder used to seed test accounts via deal().
    address constant USDT_WHALE  = 0x5754284f345afc66a98fbB0a0Afe71e0F007B949;

    /*//////////////////////////////////////////////////////////////
                        TEST STATE
    //////////////////////////////////////////////////////////////*/

    VillaVault   public vault;
    IMaplePool   public maplePool;
    IERC20       public usdt;

    address constant OWNER = address(0xFEE);
    address constant ALICE = address(0xA11ce);
    address constant BOB   = address(0xB0b);

    uint256 constant INITIAL_CAP = 10_000_000e6; // 10M USDT
    uint256 constant BPS         = 10_000;
    uint256 constant MGMT_FEE    = 100; // 1%

    /*//////////////////////////////////////////////////////////////
                            SETUP
    //////////////////////////////////////////////////////////////*/

    function setUp() public {
        // Resolve real Maple contracts.
        maplePool = IMaplePool(MAPLE_POOL);
        usdt      = IERC20(USDT);

        // Deploy VillaVault pointing at the real Maple pool.
        vm.prank(OWNER);
        vault = new VillaVault(
            USDT,
            MAPLE_POOL,
            FEE_RECIPIENT,
            INITIAL_CAP,
            OWNER
        );

        // Fund test users via deal (overrides ERC20 storage directly).
        deal(USDT, ALICE, 1_000_000e6);
        deal(USDT, BOB,   1_000_000e6);

        vm.prank(ALICE);
        usdt.approve(address(vault), type(uint256).max);

        vm.prank(BOB);
        usdt.approve(address(vault), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                    1. BASIC INTEGRATION — DEPOSIT
    //////////////////////////////////////////////////////////////*/

    /// @notice Verifies that a deposit mints Villa shares and sweeps USDT into Maple.
    function test_fork_deposit_sweepsToMaple() public {
        uint256 depositAmount = 10_000e6;
        uint256 expectedNet   = depositAmount * (BPS - MGMT_FEE) / BPS; // 9_900 USDT

        uint256 mapleSharesBefore = maplePool.balanceOf(address(vault));

        vm.prank(ALICE);
        uint256 shares = vault.deposit(depositAmount, ALICE);

        uint256 mapleSharesAfter = maplePool.balanceOf(address(vault));

        // Villa shares minted.
        assertGt(shares, 0, "no Villa shares minted");
        assertEq(vault.balanceOf(ALICE), shares, "Alice balance wrong");

        // Maple shares increased — USDT entered the pool.
        assertGt(mapleSharesAfter, mapleSharesBefore, "Maple shares did not increase");

        // Vault holds no residual USDT.
        assertEq(usdt.balanceOf(address(vault)), 0, "vault should hold no USDT");

        // Management fee sent.
        uint256 expectedFee = depositAmount * MGMT_FEE / BPS;
        assertEq(usdt.balanceOf(FEE_RECIPIENT), expectedFee, "fee not sent");

        console.log("Deposited:       %d USDT", depositAmount / 1e6);
        console.log("Villa minted:    %d", shares / 1e6);
        console.log("Maple shares:    %d", mapleSharesAfter / 1e6);
        console.log("Management fee:  %d USDT", expectedFee / 1e6);
    }

    /// @notice Verifies totalAssets() matches Maple's live convertToAssets() output.
    function test_fork_totalAssets_matchesMaple() public {
        vm.prank(ALICE);
        vault.deposit(100_000e6, ALICE);

        uint256 mapleShares = maplePool.balanceOf(address(vault));
        uint256 mapleValue  = maplePool.convertToAssets(mapleShares);

        // totalAssets should equal Maple value (vault holds no extra USDT).
        assertEq(vault.totalAssets(), mapleValue, "totalAssets mismatch");
    }

    /// @notice Verifies that the initial Villa share price is exactly 1 USDT.
    function test_fork_initialSharePrice_isOne() public {
        vm.prank(ALICE);
        vault.deposit(1_000e6, ALICE);

        uint256 shares = vault.balanceOf(ALICE);
        uint256 assets = vault.totalAssets();
        uint256 supply = vault.totalSupply();

        // Price per share = totalAssets / totalSupply (both in 1e6 units).
        uint256 pricePerShare = assets * 1e6 / supply;
        assertApproxEqAbs(pricePerShare, 1e6, 10, "initial price not 1 USDT");

        console.log("Initial price per share: %d (1e6 = 1 USDT)", pricePerShare);
    }

    /*//////////////////////////////////////////////////////////////
                2. YIELD ACCRUAL — SHARE PRICE GROWTH
    //////////////////////////////////////////////////////////////*/

    /// @notice Simulates yield by fast-forwarding time and verifies that
    ///         totalAssets() grows as Maple accrues interest.
    function test_fork_yield_totalAssetsGrowsOverTime() public {
        vm.prank(ALICE);
        vault.deposit(100_000e6, ALICE);

        uint256 assetsBefore = vault.totalAssets();
        uint256 sharePriceBefore = vault.highWaterMarkPerShare();

        // Fast-forward 90 days — Maple accrues yield from institutional loans.
        skip(90 days);

        uint256 assetsAfter = vault.totalAssets();

        // Maple should have accrued yield — totalAssets must increase.
        assertGt(assetsAfter, assetsBefore, "totalAssets did not grow after 90 days");

        uint256 yieldEarned = assetsAfter - assetsBefore;
        console.log("Assets before (USDT): %d", assetsBefore / 1e6);
        console.log("Assets after  (USDT): %d", assetsAfter / 1e6);
        console.log("Yield earned  (USDT): %d", yieldEarned / 1e6);
        console.log("APY approx:   %d bps", yieldEarned * 365 * BPS / (assetsBefore * 90));
    }

    /// @notice Verifies HWM is updated after yield accrues and a new deposit triggers
    ///         the performance fee check.
    function test_fork_performanceFee_hwmUpdatesAfterYield() public {
        // Alice deposits.
        vm.prank(ALICE);
        vault.deposit(100_000e6, ALICE);

        uint256 hwmBefore = vault.highWaterMarkPerShare();

        // Simulate 180 days of yield accrual.
        skip(180 days);

        // Bob's deposit triggers _collectPerformanceFee().
        vm.prank(BOB);
        vault.deposit(1_000e6, BOB);

        uint256 hwmAfter = vault.highWaterMarkPerShare();

        assertGt(hwmAfter, hwmBefore, "HWM did not increase after yield + deposit");

        console.log("HWM before: %d", hwmBefore);
        console.log("HWM after:  %d", hwmAfter);
    }

    /// @notice Verifies that performance fee is only charged on profit above HWM —
    ///         a second deposit with no new yield should not trigger another fee.
    function test_fork_performanceFee_notDoubleCharged() public {
        vm.prank(ALICE);
        vault.deposit(100_000e6, ALICE);

        skip(180 days);

        // First trigger — updates HWM.
        vm.prank(BOB);
        vault.deposit(1_000e6, BOB);

        uint256 hwmAfterFirst = vault.highWaterMarkPerShare();

        // Second deposit with no new yield — HWM should not change.
        vm.prank(BOB);
        vault.deposit(1_000e6, BOB);

        assertEq(vault.highWaterMarkPerShare(), hwmAfterFirst, "HWM changed without new profit");
    }

    /*//////////////////////////////////////////////////////////////
                3. ASYNC WITHDRAWAL — MAPLE QUEUE INTEGRATION
    //////////////////////////////////////////////////////////////*/

    /// @notice Verifies that requestWithdraw() burns Villa shares and places
    ///         a request into the real Maple WithdrawalManager.
    function test_fork_requestWithdraw_submitsToMapleQueue() public {
        vm.prank(ALICE);
        vault.deposit(10_000e6, ALICE);

        uint256 aliceShares = vault.balanceOf(ALICE);

        // Resolve real WithdrawalManager.
        address manager = maplePool.manager();
        address wm      = IMaplePoolManager(manager).withdrawalManager();
        IMapleWithdrawalManager wmQueue = IMapleWithdrawalManager(wm);

        uint256 lockedBefore = wmQueue.lockedShares(address(vault));

        vm.prank(ALICE);
        vault.requestWithdraw(aliceShares);

        uint256 lockedAfter = wmQueue.lockedShares(address(vault));

        // Villa shares burned.
        assertEq(vault.balanceOf(ALICE), 0, "Villa shares not burned");

        // Pending state tracked.
        assertGt(vault.pendingWithdrawalShares(ALICE), 0, "no pending Maple shares");

        // Maple's WithdrawalManager registered the request.
        assertGt(lockedAfter, lockedBefore, "Maple queue did not register request");

        console.log("Maple locked shares before: %d", lockedBefore);
        console.log("Maple locked shares after:  %d", lockedAfter);
    }

    /// @notice Verifies that previewRedeem() on the real WithdrawalManager
    ///         correctly prices the pending shares.
    function test_fork_previewRedeem_returnsExpectedAssets() public {
        uint256 depositAmount = 50_000e6;

        vm.prank(ALICE);
        vault.deposit(depositAmount, ALICE);

        uint256 aliceShares = vault.balanceOf(ALICE);

        vm.prank(ALICE);
        vault.requestWithdraw(aliceShares);

        uint256 pendingMaple = vault.pendingWithdrawalShares(ALICE);

        address manager = maplePool.manager();
        address wm      = IMaplePoolManager(manager).withdrawalManager();
        IMapleWithdrawalManager wmQueue = IMapleWithdrawalManager(wm);

        (uint256 redeemableShares, uint256 resultingAssets) =
            wmQueue.previewRedeem(address(vault), pendingMaple);

        console.log("Pending Maple shares:  %d", pendingMaple / 1e6);
        console.log("Redeemable shares:     %d", redeemableShares / 1e6);
        console.log("Resulting assets USDT: %d", resultingAssets / 1e6);

        // Assets should be within 1% of net deposit (yield may differ by small amount).
        uint256 expectedNet = depositAmount * (BPS - MGMT_FEE) / BPS;
        assertApproxEqRel(resultingAssets, expectedNet, 0.01e18, "assets too far from net");
    }

    /*//////////////////////////////////////////////////////////////
                    4. POOL CAP — INTEGRATION CHECK
    //////////////////////////////////////////////////////////////*/

    /// @notice Verifies that the pool cap is enforced against the real Maple pool state.
    function test_fork_poolCap_enforcedCorrectly() public {
        uint256 tightCap = 5_000e6; // 5_000 USDT cap
        vm.prank(OWNER);
        vault.setMaxPoolAmount(tightCap);

        // First deposit: 4_000 USDT gross → 3_960 net < cap ✓
        vm.prank(ALICE);
        vault.deposit(4_000e6, ALICE);

        // Second deposit would push net over cap.
        // 2_000 gross → 1_980 net; current = 3_960; 3_960 + 1_980 = 5_940 > 5_000 → revert
        vm.prank(BOB);
        vm.expectRevert(
            abi.encodeWithSelector(VillaVault.VillaVault__PoolCapExceeded.selector,
                uint256(2_000e6) * (BPS - MGMT_FEE) / BPS,
                tightCap - uint256(4_000e6) * (BPS - MGMT_FEE) / BPS
            )
        );
        vault.deposit(2_000e6, BOB);
    }

    /*//////////////////////////////////////////////////////////////
                    5. MULTIPLE USERS — PROPORTIONALITY
    //////////////////////////////////////////////////////////////*/

    /// @notice Verifies that two users depositing at the same time get proportional shares.
    function test_fork_multipleUsers_proportionalShares() public {
        vm.prank(ALICE);
        vault.deposit(10_000e6, ALICE);

        vm.prank(BOB);
        vault.deposit(30_000e6, BOB);

        uint256 aliceShares = vault.balanceOf(ALICE);
        uint256 bobShares   = vault.balanceOf(BOB);

        // Bob deposited 3x more → should have ~3x shares (both paid same fee rate).
        assertApproxEqRel(bobShares, aliceShares * 3, 0.001e18, "shares not proportional");

        console.log("Alice shares: %d", aliceShares / 1e6);
        console.log("Bob shares:   %d", bobShares / 1e6);
    }

    /// @notice Verifies that a user who deposits after yield accrual gets fewer shares
    ///         per USDT — correctly reflecting the higher share price.
    function test_fork_lateDepositor_fewerSharesPerUSDT() public {
        // Alice deposits at launch.
        vm.prank(ALICE);
        vault.deposit(10_000e6, ALICE);
        uint256 aliceShares = vault.balanceOf(ALICE);

        // Yield accrues.
        skip(180 days);

        // Bob deposits the same amount after yield.
        vm.prank(BOB);
        vault.deposit(10_000e6, BOB);
        uint256 bobShares = vault.balanceOf(BOB);

        // Bob should receive fewer shares (higher price per share after yield).
        assertLt(bobShares, aliceShares, "late depositor should get fewer shares");

        console.log("Alice shares (early):  %d", aliceShares / 1e6);
        console.log("Bob shares   (late):   %d", bobShares / 1e6);
        console.log("Price dilution: %d bps", (aliceShares - bobShares) * BPS / aliceShares);
    }
}
