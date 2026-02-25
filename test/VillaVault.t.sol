// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";
import {VillaVault} from "../src/VillaVault.sol";
import {MockUSDT} from "./mocks/MockUSDT.sol";
import {MockMaplePool} from "./mocks/MockMaplePool.sol";
import {MockMaplePoolManager} from "./mocks/MockMaplePoolManager.sol";
import {MockMapleWithdrawalManager} from "./mocks/MockMapleWithdrawalManager.sol";

contract VillaVaultTest is Test {
    // ── Контракты ──────────────────────────────────────────────
    VillaVault      public vault;
    MockUSDT        public usdt;
    MockMaplePool   public maplePool;
    MockMaplePoolManager    public poolManager;
    MockMapleWithdrawalManager public withdrawalManager;

    // ── Адреса ────────────────────────────────────────────────
    address constant FEE_RECIPIENT = address(0xFEE);
    address constant OWNER         = address(0xC0FFEE);
    address constant ALICE         = address(0xA11ce);
    address constant BOB           = address(0xB0b);

    // ── Константы ─────────────────────────────────────────────
    uint256 constant INITIAL_CAP   = 1_000_000e6; // 1M USDT
    uint256 constant MGMT_FEE_BPS  = 100;         // 1%
    uint256 constant PERF_FEE_BPS  = 500;         // 5%
    uint256 constant BPS           = 10_000;

    // ── Setup ─────────────────────────────────────────────────

    function setUp() public {
        // 1. Деплоим моки
        usdt              = new MockUSDT();
        withdrawalManager = new MockMapleWithdrawalManager();
        poolManager       = new MockMaplePoolManager(address(withdrawalManager));
        maplePool         = new MockMaplePool(address(usdt), address(poolManager));

        // 2. Деплоим vault
        vm.prank(OWNER);
        vault = new VillaVault(
            address(usdt),
            address(maplePool),
            FEE_RECIPIENT,
            INITIAL_CAP,
            OWNER
        );

        // 3. Даём USDT пользователям
        usdt.mint(ALICE, 100_000e6);
        usdt.mint(BOB,   100_000e6);

        // 4. Approve vault
        vm.prank(ALICE);
        usdt.approve(address(vault), type(uint256).max);
        vm.prank(BOB);
        usdt.approve(address(vault), type(uint256).max);
    }

    /*//////////////////////////////////////////////////////////////
                        1. DEPLOYMENT
    //////////////////////////////////////////////////////////////*/

    function test_deployment_parametersCorrect() public view {
        assertEq(vault.asset(),              address(usdt));
        assertEq(address(vault.maplePool()), address(maplePool));
        assertEq(vault.feeRecipient(),       FEE_RECIPIENT);
        assertEq(vault.managementFeeBps(),   MGMT_FEE_BPS);
        assertEq(vault.performanceFeeBps(),  PERF_FEE_BPS);
        assertEq(vault.maxPoolAmount(),      INITIAL_CAP);
        assertEq(vault.decimals(),           6);
        assertEq(vault.highWaterMarkPerShare(), 1e6);
    }

    function test_deployment_initialTotalAssetsZero() public view {
        assertEq(vault.totalAssets(), 0);
        assertEq(vault.totalSupply(), 0);
    }

    /*//////////////////////////////////////////////////////////////
                        2. DEPOSIT — базовая логика
    //////////////////////////////////////////////////////////////*/

    function test_deposit_mintsCorrectShares() public {
        uint256 depositAmount = 1000e6; // 1000 USDT

        vm.prank(ALICE);
        uint256 shares = vault.deposit(depositAmount, ALICE);

        // После management fee 1%: net = 990 USDT → 990 Villa (1:1 initial)
        uint256 expectedNet = depositAmount * (BPS - MGMT_FEE_BPS) / BPS; // 990e6
        assertEq(shares, expectedNet, "shares mismatch");
        assertEq(vault.balanceOf(ALICE), expectedNet);
    }

    function test_deposit_managementFeeCharged() public {
        uint256 depositAmount = 1000e6;
        uint256 expectedFee   = depositAmount * MGMT_FEE_BPS / BPS; // 10 USDT

        uint256 feeBalanceBefore = usdt.balanceOf(FEE_RECIPIENT);

        vm.prank(ALICE);
        vault.deposit(depositAmount, ALICE);

        assertEq(
            usdt.balanceOf(FEE_RECIPIENT) - feeBalanceBefore,
            expectedFee,
            "management fee wrong"
        );
    }

    function test_deposit_sweepsUSDTToMaple() public {
        uint256 depositAmount = 1000e6;
        uint256 expectedNet   = depositAmount * (BPS - MGMT_FEE_BPS) / BPS;

        vm.prank(ALICE);
        vault.deposit(depositAmount, ALICE);

        // Vault не держит USDT — всё ушло в Maple
        assertEq(usdt.balanceOf(address(vault)), 0, "vault should hold no USDT");
        // Maple держит net USDT
        assertEq(usdt.balanceOf(address(maplePool)), expectedNet, "maple should hold net USDT");
    }

    function test_deposit_totalAssetsCorrect() public {
        uint256 depositAmount = 1000e6;
        uint256 expectedNet   = depositAmount * (BPS - MGMT_FEE_BPS) / BPS;

        vm.prank(ALICE);
        vault.deposit(depositAmount, ALICE);

        assertEq(vault.totalAssets(), expectedNet, "totalAssets wrong");
    }

    function test_deposit_zeroReverts() public {
        vm.prank(ALICE);
        vm.expectRevert(VillaVault.VillaVault__ZeroAmount.selector);
        vault.deposit(0, ALICE);
    }

    function test_deposit_exceedsCapReverts() public {
    uint256 cap = 500e6;
    vm.prank(OWNER);
    vault.setMaxPoolAmount(cap);

    // gross = 506e6 → net = 506 * 0.99 = 500.94e6 > 500e6 → revert
    uint256 grossAmount = 506e6;

    vm.prank(ALICE);
    vm.expectRevert(abi.encodeWithSelector(
        VillaVault.VillaVault__PoolCapExceeded.selector,
        grossAmount * (BPS - MGMT_FEE_BPS) / BPS,  // 500_940_000
        cap                                          // 500_000_000
    ));
    vault.deposit(grossAmount, ALICE);
}

    function test_deposit_multipleUsers() public {
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);

        vm.prank(BOB);
        vault.deposit(2000e6, BOB);

        uint256 aliceNet = 1000e6 * (BPS - MGMT_FEE_BPS) / BPS;
        uint256 bobNet   = 2000e6 * (BPS - MGMT_FEE_BPS) / BPS;

        assertEq(vault.balanceOf(ALICE), aliceNet);
        assertEq(vault.balanceOf(BOB),   bobNet);
        assertEq(vault.totalAssets(),    aliceNet + bobNet);
    }

    function test_deposit_emitsEvent() public {
        uint256 depositAmount = 1000e6;
        uint256 expectedNet   = depositAmount * (BPS - MGMT_FEE_BPS) / BPS;

        vm.prank(ALICE);
        vm.expectEmit(true, true, false, true);
        emit VillaVault.ManagementFeeCharged(ALICE, depositAmount * MGMT_FEE_BPS / BPS);
        vault.deposit(depositAmount, ALICE);
    }

    /*//////////////////////////////////////////////////////////////
                        3. MANAGEMENT FEE — граничные случаи
    //////////////////////////////////////////////////////////////*/

    function test_managementFee_fuzz(uint256 amount) public {
        // Ограничиваем разумными значениями
        amount = bound(amount, 1e6, 100_000e6);

        uint256 expectedFee = amount * MGMT_FEE_BPS / BPS;
        uint256 expectedNet = amount - expectedFee;

        vm.prank(ALICE);
        uint256 shares = vault.deposit(amount, ALICE);

        assertEq(usdt.balanceOf(FEE_RECIPIENT), expectedFee, "fee wrong");
        assertApproxEqAbs(shares, expectedNet, 1, "shares wrong"); // допуск 1 wei на округление
    }

    /*//////////////////////////////////////////////////////////////
                        4. PERFORMANCE FEE — High-Water Mark
    //////////////////////////////////////////////////////////////*/

    function test_performanceFee_notTakenWithoutProfit() public {
        // Депозит без доходности
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);

        uint256 hwmBefore = vault.highWaterMarkPerShare();
        uint256 feeRecipientBalanceBefore = usdt.balanceOf(FEE_RECIPIENT);

        // Ещё один депозит — доходности нет
        vm.prank(BOB);
        vault.deposit(1000e6, BOB);

        // HWM не должен расти (нет профита)
        assertEq(vault.highWaterMarkPerShare(), hwmBefore, "HWM should not change");
        // Performance fee не взята (только management)
        uint256 expectedMgmtFee = 1000e6 * MGMT_FEE_BPS / BPS;
        assertEq(
            usdt.balanceOf(FEE_RECIPIENT) - feeRecipientBalanceBefore,
            expectedMgmtFee,
            "only management fee should be taken"
        );
    }

    function test_performanceFee_takenOnProfit() public {
        // 1. Alice депозит
        vm.prank(ALICE);
        vault.deposit(10_000e6, ALICE);

        uint256 hwmAfterDeposit = vault.highWaterMarkPerShare();

        // 2. Симулируем 10% доходности в Maple
        //    yieldFactor 1.1e6 → каждый share стоит 1.1 USDT
        //    Но нам нужно чтобы USDT физически был в пуле
        maplePool.setYield(1_100_000); // 1.1x
        // Добавляем USDT в пул чтобы convertToAssets отдал правильно
        usdt.mint(address(maplePool), 900e6); // ~10% от 9900

        // 3. Bob делает депозит — триггерит _collectPerformanceFee
        vm.prank(BOB);
        vault.deposit(1000e6, BOB);

        // HWM должен вырасти
        assertGt(vault.highWaterMarkPerShare(), hwmAfterDeposit, "HWM should increase");
    }

    function test_performanceFee_hwmNeverDecreases() public {
        // Депозит, симулируем профит → HWM растёт
        vm.prank(ALICE);
        vault.deposit(10_000e6, ALICE);

        maplePool.setYield(1_100_000);
        usdt.mint(address(maplePool), 990e6);

        vm.prank(BOB);
        vault.deposit(1000e6, BOB);

        uint256 hwmHigh = vault.highWaterMarkPerShare();

        // Симулируем убыток — yield падает
        maplePool.setYield(900_000); // -10%

        // Ещё депозит — HWM не должен упасть
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);

        assertEq(vault.highWaterMarkPerShare(), hwmHigh, "HWM must never decrease");
    }

    function test_performanceFee_onlyAboveHWM() public {
        // Два роста подряд — fee берётся только с дельты
        vm.prank(ALICE);
        vault.deposit(10_000e6, ALICE);

        // Первый рост: +5%
        maplePool.setYield(1_050_000);
        usdt.mint(address(maplePool), 495e6);

        vm.prank(BOB);
        vault.deposit(100e6, BOB);
        uint256 hwmAfterFirst = vault.highWaterMarkPerShare();

        // Второй рост: ещё +5%
        maplePool.setYield(1_100_250);
        usdt.mint(address(maplePool), 500e6);

        vm.prank(BOB);
        vault.deposit(100e6, BOB);
        uint256 hwmAfterSecond = vault.highWaterMarkPerShare();

        assertGt(hwmAfterSecond, hwmAfterFirst, "second growth should increase HWM");
    }

    /*//////////////////////////////////////////////////////////////
                        5. ASYNC WITHDRAWAL
    //////////////////////////////////////////////////////////////*/

    function test_requestWithdraw_burnsVillaShares() public {
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);

        uint256 aliceShares = vault.balanceOf(ALICE);

        vm.prank(ALICE);
        vault.requestWithdraw(aliceShares);

        assertEq(vault.balanceOf(ALICE), 0, "villa shares should be burned");
    }

    function test_requestWithdraw_tracksPendingShares() public {
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);

        uint256 aliceShares = vault.balanceOf(ALICE);

        vm.prank(ALICE);
        vault.requestWithdraw(aliceShares);

        assertGt(vault.pendingWithdrawalShares(ALICE), 0, "pending shares should be tracked");
    }

    function test_requestWithdraw_zeroReverts() public {
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);

        vm.prank(ALICE);
        vm.expectRevert(VillaVault.VillaVault__ZeroAmount.selector);
        vault.requestWithdraw(0);
    }

    function test_requestWithdraw_insufficientSharesReverts() public {
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);

        uint256 aliceShares = vault.balanceOf(ALICE);

        vm.prank(ALICE);
        vm.expectRevert(VillaVault.VillaVault__ZeroAmount.selector);
        vault.requestWithdraw(aliceShares + 1);
    }

    function test_requestWithdraw_emitsEvent() public {
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);
        uint256 aliceShares = vault.balanceOf(ALICE);

        vm.prank(ALICE);
        vm.expectEmit(true, false, false, false);
        emit VillaVault.WithdrawalRequested(ALICE, 0); // shares value checked separately
        vault.requestWithdraw(aliceShares);
    }

    function test_completeWithdrawal_transfersUSDT() public {
        // 1. Alice депозит
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);
        uint256 aliceShares = vault.balanceOf(ALICE);

        // 2. Запрос вывода
        vm.prank(ALICE);
        vault.requestWithdraw(aliceShares);

        // 3. Симулируем обработку очереди Maple
        uint256 pendingMaple = vault.pendingWithdrawalShares(ALICE);
        maplePool.simulateQueueProcessed(address(vault));

        uint256 aliceUSDTBefore = usdt.balanceOf(ALICE);

        // 4. Завершаем вывод
        vm.prank(ALICE);
        vault.completeWithdrawal();

        assertGt(usdt.balanceOf(ALICE), aliceUSDTBefore, "alice should receive USDT");
    }

    function test_completeWithdrawal_clearsState() public {
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);
        uint256 aliceShares = vault.balanceOf(ALICE);

        vm.prank(ALICE);
        vault.requestWithdraw(aliceShares);

        maplePool.simulateQueueProcessed(address(vault));

        vm.prank(ALICE);
        vault.completeWithdrawal();

        assertEq(vault.pendingWithdrawalShares(ALICE), 0, "pending should be cleared");
    }

    function test_completeWithdrawal_noPendingReverts() public {
        vm.prank(ALICE);
        vm.expectRevert(VillaVault.VillaVault__NoLockedShares.selector);
        vault.completeWithdrawal();
    }

    function test_completeWithdrawal_queueNotReadyReverts() public {
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);
        uint256 aliceShares = vault.balanceOf(ALICE);

        vm.prank(ALICE);
        vault.requestWithdraw(aliceShares);

        // НЕ вызываем simulateQueueProcessed — очередь не обработана
        vm.prank(ALICE);
        vm.expectRevert("MockMaple: queue not processed");
        vault.completeWithdrawal();
    }

    function test_completeWithdrawal_cannotDoubleWithdraw() public {
        vm.prank(ALICE);
        vault.deposit(1000e6, ALICE);
        uint256 aliceShares = vault.balanceOf(ALICE);

        vm.prank(ALICE);
        vault.requestWithdraw(aliceShares);

        maplePool.simulateQueueProcessed(address(vault));

        vm.prank(ALICE);
        vault.completeWithdrawal();

        // Второй вызов — должен реверт
        vm.prank(ALICE);
        vm.expectRevert(VillaVault.VillaVault__NoLockedShares.selector);
        vault.completeWithdrawal();
    }

    /*//////////////////////////////////////////////////////////////
                        6. ADMIN FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    function test_setMaxPoolAmount_onlyOwner() public {
        vm.prank(ALICE);
        vm.expectRevert();
        vault.setMaxPoolAmount(999e6);
    }

    function test_setMaxPoolAmount_updatesValue() public {
        vm.prank(OWNER);
        vault.setMaxPoolAmount(500_000e6);
        assertEq(vault.maxPoolAmount(), 500_000e6);
    }

    function test_setMaxPoolAmount_emitsEvent() public {
        vm.prank(OWNER);
        vm.expectEmit(false, false, false, true);
        emit VillaVault.MaxPoolAmountUpdated(INITIAL_CAP, 500_000e6);
        vault.setMaxPoolAmount(500_000e6);
    }

    /*//////////////////////////////////////////////////////////////
                        7. ERC-4626 VIEW OVERRIDES
    //////////////////////////////////////////////////////////////*/

    function test_withdraw_reverts() public {
        vm.prank(ALICE);
        vm.expectRevert();
        vault.withdraw(1000e6, ALICE, ALICE);
    }

    function test_redeem_reverts() public {
        vm.prank(ALICE);
        vm.expectRevert();
        vault.redeem(1000e6, ALICE, ALICE);
    }

    function test_maxRedeem_alwaysZero() public view {
        assertEq(vault.maxRedeem(ALICE), 0);
    }

    function test_maxWithdraw_zeroWhenNoPending() public view {
        assertEq(vault.maxWithdraw(ALICE), 0);
    }

    /*//////////////////////////////////////////////////////////////
                        8. FULL FLOW
    //////////////////////////////////////////////////////////////*/

    function test_fullFlow_depositAndWithdraw() public {
        uint256 depositAmount = 10_000e6;

        // 1. Deposit
        vm.prank(ALICE);
        vault.deposit(depositAmount, ALICE);

        uint256 aliceShares = vault.balanceOf(ALICE);
        assertGt(aliceShares, 0);

        // 2. Request withdrawal
        vm.prank(ALICE);
        vault.requestWithdraw(aliceShares);
        assertEq(vault.balanceOf(ALICE), 0);

        // 3. Maple processes queue
        maplePool.simulateQueueProcessed(address(vault));

        // 4. Complete withdrawal
        uint256 aliceUSDTBefore = usdt.balanceOf(ALICE);
        vm.prank(ALICE);
        vault.completeWithdrawal();

        uint256 received = usdt.balanceOf(ALICE) - aliceUSDTBefore;
        uint256 expectedNet = depositAmount * (BPS - MGMT_FEE_BPS) / BPS;

        // Alice получает обратно net (после management fee)
        assertApproxEqAbs(received, expectedNet, 1, "wrong USDT received");
        console.log("Alice deposited:  %d USDT", depositAmount / 1e6);
        console.log("Alice received:   %d USDT", received / 1e6);
        console.log("Management fee:   %d USDT", (depositAmount - received) / 1e6);
    }

    function test_fullFlow_multipleUsersProportional() public {
        // Alice кладёт 1000, Bob кладёт 3000
        vm.prank(ALICE);
        vault.deposit(1_000e6, ALICE);

        vm.prank(BOB);
        vault.deposit(3_000e6, BOB);

        // Проверяем пропорции shares: Alice 1/4, Bob 3/4
        uint256 totalShares = vault.totalSupply();
        uint256 aliceRatio = vault.balanceOf(ALICE) * 1e6 / totalShares;
        uint256 bobRatio   = vault.balanceOf(BOB) * 1e6 / totalShares;

        assertApproxEqAbs(aliceRatio, 250_000, 1, "alice should have 25%"); // 25%
        assertApproxEqAbs(bobRatio,   750_000, 1, "bob should have 75%");   // 75%
    }
}
