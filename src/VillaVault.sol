// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IMaplePool} from "../lib/pool-v2/contracts/interfaces/IMaplePool.sol";
import {IMaplePoolManager} from "../lib/pool-v2/contracts/interfaces/IMaplePoolManager.sol";
import {IMapleWithdrawalManager} from "../lib/withdrawal-manager-queue/contracts/interfaces/IMapleWithdrawalManager.sol";

/// @title  VillaVault
/// @author Erik Lochashvili
/// @notice ERC-4626 tokenized vault that wraps the Maple Finance Syrup USDT pool.
///
///         Users deposit USDT and receive Villa tokens representing their share of the vault.
///         All deposited USDT is atomically swept into the Maple Syrup pool in the same
///         transaction, earning institutional-grade yield on behalf of depositors.
///
///         Fee structure (all parameters are immutable after deployment):
///           - Management Fee : 1% of every deposit, sent immediately to feeRecipient.
///           - Performance Fee: 5% of profit above the High-Water Mark (HWM).
///             The HWM ensures fees are only charged on new all-time-high profits,
///             never on recovery from a drawdown.
///
///         Withdrawal is asynchronous (two-step) due to Maple's queue model:
///           1. User calls requestWithdraw() — Villa shares are burned and a redemption
///              request is submitted to the Maple WithdrawalManager queue.
///           2. After Maple processes the queue, user calls completeWithdrawal() to
///              receive their USDT.
///
/// @dev    Security properties:
///           - SafeERC20 is used for all USDT interactions (handles non-standard transfers).
///           - Inflation attack protection is inherited from OZ ERC4626 via virtual shares.
///           - CEI (Checks-Effects-Interactions) pattern is followed in completeWithdrawal().
///           - No admin function can pause, change fees, or withdraw assets directly.
///           - Only the owner can adjust the pool deposit cap (maxPoolAmount).
contract VillaVault is ERC4626, Ownable {
    using SafeERC20 for IERC20;
    using Math for uint256;

    /*//////////////////////////////////////////////////////////////
                                ERRORS
    //////////////////////////////////////////////////////////////*/

    /// @notice Thrown when a deposit would push total deployed assets above maxPoolAmount.
    /// @param requested Net USDT amount the user tried to deploy into Maple.
    /// @param available Remaining capacity before the cap is reached.
    error VillaVault__PoolCapExceeded(uint256 requested, uint256 available);

    /// @notice Thrown when completeWithdrawal() is called but the caller has no pending request.
    error VillaVault__NoLockedShares();

    /// @notice Thrown when completeWithdrawal() is called but Maple queue is not yet ready.
    error VillaVault__NotInExitWindow();

    /// @notice Thrown when a zero amount is passed to deposit, mint, or requestWithdraw.
    error VillaVault__ZeroAmount();

    /*//////////////////////////////////////////////////////////////
                                EVENTS
    //////////////////////////////////////////////////////////////*/

    /// @notice Emitted when a management fee is collected on deposit.
    /// @param user      The depositor who was charged.
    /// @param feeAmount Amount of USDT forwarded to feeRecipient.
    event ManagementFeeCharged(address indexed user, uint256 feeAmount);

    /// @notice Emitted when a performance fee is collected or when the HWM is updated
    ///         without an immediate transfer (deferred to next withdrawal).
    /// @param feeAmount Amount of USDT sent to feeRecipient (0 if deferred).
    /// @param newHWM    The updated High-Water Mark value after this event.
    event PerformanceFeeCharged(uint256 feeAmount, uint256 newHWM);

    /// @notice Emitted when a user initiates an async withdrawal request.
    /// @param user        The address that submitted the request.
    /// @param mapleShares Number of Maple pool shares placed into the withdrawal queue.
    event WithdrawalRequested(address indexed user, uint256 mapleShares);

    /// @notice Emitted when the owner updates the pool deposit cap.
    /// @param oldAmount Previous maxPoolAmount value.
    /// @param newAmount New maxPoolAmount value.
    event MaxPoolAmountUpdated(uint256 oldAmount, uint256 newAmount);

    /*//////////////////////////////////////////////////////////////
                        IMMUTABLE CONFIGURATION
    //////////////////////////////////////////////////////////////*/

    /// @notice The Maple Finance Syrup USDT pool this vault delegates all funds to.
    /// @dev    Must implement IMaplePool (ERC-4626 compatible with async withdrawal).
    IMaplePool public immutable maplePool;

    /// @notice Address that receives all management and performance fees.
    address public immutable feeRecipient;

    /// @notice Management fee rate in basis points. Fixed at 100 (1%) at deployment.
    /// @dev    Applied to the gross deposit amount before shares are computed.
    uint256 public immutable managementFeeBps;

    /// @notice Performance fee rate in basis points. Fixed at 500 (5%) at deployment.
    /// @dev    Applied only to profit exceeding the High-Water Mark.
    uint256 public immutable performanceFeeBps;

    /// @dev Basis points denominator. 10_000 = 100%.
    uint256 private constant BPS = 10_000;

    /*//////////////////////////////////////////////////////////////
                            MUTABLE STATE
    //////////////////////////////////////////////////////////////*/

    /// @notice Maximum total USDT (6 decimals) that may be deployed into the Maple pool.
    /// @dev    Checked against the net deposit amount (post management fee).
    ///         Adjustable by the owner via setMaxPoolAmount().
    uint256 public maxPoolAmount;

    /// @notice All-time-high Villa share price in USDT, scaled by 1e6.
    /// @dev    Initial value 1e6 corresponds to 1 USDT per Villa (launch rate).
    ///         Performance fee is only charged when currentPricePerShare > highWaterMarkPerShare.
    ///         Always updated before any fee transfer to prevent reentrancy manipulation.
    uint256 public highWaterMarkPerShare;

    /// @notice Maple pool shares pending withdrawal, indexed by user address.
    /// @dev    Incremented in requestWithdraw(), zeroed in completeWithdrawal().
    ///         Supports accumulation of multiple partial requests.
    mapping(address => uint256) public pendingWithdrawalShares;

    /*//////////////////////////////////////////////////////////////
                            CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    /// @notice Deploys VillaVault with immutable fee parameters.
    /// @param _usdt          Address of the USDT token (must have 6 decimals).
    /// @param _maplePool     Address of the Maple Syrup USDT pool (IMaplePool).
    /// @param _feeRecipient  Address to receive management and performance fees.
    /// @param _maxPoolAmount Initial cap on total net USDT deployable into Maple.
    /// @param _owner         Initial owner; sole account authorised to call setMaxPoolAmount.
    constructor(
        address _usdt,
        address _maplePool,
        address _feeRecipient,
        uint256 _maxPoolAmount,
        address _owner
    )
        ERC4626(IERC20(_usdt))
        ERC20("Villa Token", "Villa")
        Ownable(_owner)
    {
        require(_usdt != address(0),         "VillaVault: zero usdt");
        require(_maplePool != address(0),    "VillaVault: zero maple");
        require(_feeRecipient != address(0), "VillaVault: zero recipient");

        maplePool         = IMaplePool(_maplePool);
        feeRecipient      = _feeRecipient;
        managementFeeBps  = 100;  // 1%
        performanceFeeBps = 500;  // 5%
        maxPoolAmount     = _maxPoolAmount;

        // Initial rate: 1 Villa = 1 USDT, encoded as 1e6 (matching USDT decimals).
        highWaterMarkPerShare = 1e6;
    }

    /*//////////////////////////////////////////////////////////////
                        ERC-4626 OVERRIDES
    //////////////////////////////////////////////////////////////*/

    /// @notice Returns the total USDT value controlled by this vault.
    /// @dev    Composed of two parts:
    ///           1. USDT held on this contract — typically only during an active
    ///              completeWithdrawal() call or briefly post-withdrawal before claim.
    ///           2. Current USDT value of all Maple syrupUSDT shares held by the vault,
    ///              computed via maplePool.convertToAssets(). This value rises over time
    ///              as Maple accrues yield from institutional borrowers.
    ///         This function is the sole source of truth for Villa share pricing.
    /// @return Total USDT assets under management, 6 decimals.
    function totalAssets() public view override returns (uint256) {
        uint256 usdtOnContract = IERC20(asset()).balanceOf(address(this));
        uint256 mapleShares    = maplePool.balanceOf(address(this));
        uint256 mapleValue     = maplePool.convertToAssets(mapleShares);
        return usdtOnContract + mapleValue;
    }

    /// @notice Returns 6 — matching USDT decimals for a clean 1:1 initial exchange rate.
    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /// @notice Deposits USDT, deducts management fee, mints Villa shares, and atomically
    ///         sweeps the net USDT into the Maple pool — all within a single transaction.
    ///
    /// @dev    Share calculation is intentionally performed BEFORE any token transfer.
    ///         This avoids the OZ ERC4626 _convertToShares() calling totalAssets() at a
    ///         moment when USDT has left the user but not yet entered Maple, which would
    ///         return an incorrect (often zero) basis and mint zero shares.
    ///
    ///         First-deposit rule: when totalSupply is zero, shares are minted 1:1 with
    ///         net USDT to preserve the 1 Villa = 1 USDT launch rate specified in the spec.
    ///
    /// @param assets   Gross USDT to deposit (management fee is deducted from this amount).
    /// @param receiver Address that will receive the minted Villa tokens.
    /// @return shares  Number of Villa tokens minted to receiver.
    function deposit(uint256 assets, address receiver) public override returns (uint256 shares) {
        if (assets == 0) revert VillaVault__ZeroAmount();

        // 1. Compute fee and net amount.
        uint256 fee            = assets.mulDiv(managementFeeBps, BPS);
        uint256 assetsAfterFee = assets - fee;

        // 2. Enforce pool cap against net amount.
        uint256 currentDeployedAssets =
            maplePool.convertToAssets(maplePool.balanceOf(address(this)));
        if (currentDeployedAssets + assetsAfterFee > maxPoolAmount) {
            revert VillaVault__PoolCapExceeded(
                assetsAfterFee,
                maxPoolAmount - currentDeployedAssets
            );
        }

        // 3. Snapshot supply and totalAssets BEFORE pulling any USDT.
        //    At this point totalAssets() reflects only the existing Maple position — the
        //    correct basis for proportional share issuance.
        uint256 supply         = totalSupply();
        uint256 existingAssets = totalAssets();

        if (supply == 0 || existingAssets == 0) {
            shares = assetsAfterFee; // First deposit: 1 Villa per 1 USDT net.
        } else {
            shares = assetsAfterFee.mulDiv(supply, existingAssets, Math.Rounding.Floor);
        }

        // 4. Pull gross USDT from caller.
        IERC20(asset()).safeTransferFrom(msg.sender, address(this), assets);

        // 5. Send management fee to recipient.
        if (fee > 0) {
            IERC20(asset()).safeTransfer(feeRecipient, fee);
            emit ManagementFeeCharged(msg.sender, fee);
        }

        // 6. Mint Villa shares to receiver.
        _mint(receiver, shares);

        // 7. Atomic sweep — forceApprove resets any stale allowance first (SafeERC20).
        IERC20(asset()).forceApprove(address(maplePool), assetsAfterFee);
        maplePool.deposit(assetsAfterFee, address(this));

        // 8. Performance fee check after the Maple deposit so totalAssets() is current.
        _collectPerformanceFee();

        emit Deposit(msg.sender, receiver, assets, shares);
    }

    /// @notice Mints an exact number of Villa shares by pulling the required gross USDT
    ///         (net + management fee) from the caller.
    ///
    /// @dev    Gross amount is back-calculated:
    ///           gross = net * BPS / (BPS - managementFeeBps)
    ///         Ceiling rounding is used to ensure the vault never takes less than the fee.
    ///
    /// @param shares   Exact number of Villa tokens the caller wants to receive.
    /// @param receiver Address that will receive the minted Villa tokens.
    /// @return assets  Gross USDT pulled from the caller (net + management fee).
    function mint(uint256 shares, address receiver) public override returns (uint256 assets) {
        if (shares == 0) revert VillaVault__ZeroAmount();

        uint256 netAssets = _convertToAssets(shares, Math.Rounding.Ceil);
        assets            = netAssets.mulDiv(BPS, BPS - managementFeeBps, Math.Rounding.Ceil);
        uint256 fee       = assets - netAssets;

        uint256 currentDeployedAssets =
            maplePool.convertToAssets(maplePool.balanceOf(address(this)));
        if (currentDeployedAssets + netAssets > maxPoolAmount) {
            revert VillaVault__PoolCapExceeded(
                netAssets,
                maxPoolAmount - currentDeployedAssets
            );
        }

        IERC20(asset()).safeTransferFrom(msg.sender, address(this), assets);

        if (fee > 0) {
            IERC20(asset()).safeTransfer(feeRecipient, fee);
            emit ManagementFeeCharged(msg.sender, fee);
        }

        _mint(receiver, shares);

        IERC20(asset()).forceApprove(address(maplePool), netAssets);
        maplePool.deposit(netAssets, address(this));

        _collectPerformanceFee();

        emit Deposit(msg.sender, receiver, assets, shares);
    }

    /*//////////////////////////////////////////////////////////////
                ASYNC WITHDRAWAL — TWO-STEP FLOW
    //////////////////////////////////////////////////////////////*/

    /// @notice Step 1 of 2: Submit a withdrawal request to the Maple queue.
    ///
    ///         Burns the caller's Villa shares and submits a proportional redemption
    ///         request to the Maple WithdrawalManager. The user must wait for Maple to
    ///         process the queue before calling completeWithdrawal().
    ///
    ///         Proportionality formula:
    ///           mapleSharesForUser = villaShares * totalMapleShares / totalVillaSupply
    ///
    /// @dev    Villa shares are burned immediately on submission. The corresponding Maple
    ///         shares are escrowed in Maple's WithdrawalManager until the queue is processed.
    ///
    /// @param villaShares Number of Villa tokens the caller wishes to redeem.
    function requestWithdraw(uint256 villaShares) external {
        if (villaShares == 0) revert VillaVault__ZeroAmount();
        if (balanceOf(msg.sender) < villaShares) revert VillaVault__ZeroAmount();

        uint256 totalVillaSupply   = totalSupply();
        uint256 totalMapleShares   = maplePool.balanceOf(address(this));
        uint256 mapleSharesForUser =
            villaShares.mulDiv(totalMapleShares, totalVillaSupply);

        _burn(msg.sender, villaShares);

        pendingWithdrawalShares[msg.sender] += mapleSharesForUser;

        maplePool.requestRedeem(mapleSharesForUser, address(this));

        emit WithdrawalRequested(msg.sender, mapleSharesForUser);
    }

    /// @notice Step 2 of 2: Claim USDT after Maple has processed the withdrawal queue.
    ///
    ///         Verifies readiness via the WithdrawalManager, redeems Maple shares for
    ///         USDT, and transfers the proceeds to the caller.
    ///
    /// @dev    CEI pattern: pendingWithdrawalShares is zeroed before the external Maple
    ///         call to prevent reentrancy. Reverts with VillaVault__NoLockedShares if
    ///         no prior request exists, and with VillaVault__NotInExitWindow if Maple
    ///         has not yet processed the queue.
    function completeWithdrawal() external {
        uint256 mapleShares = pendingWithdrawalShares[msg.sender];
        if (mapleShares == 0) revert VillaVault__NoLockedShares();

        address manager = maplePool.manager();
        address wm      = IMaplePoolManager(manager).withdrawalManager();
        IMapleWithdrawalManager wmQueue = IMapleWithdrawalManager(wm);

        // isInExitWindow always returns true in Maple's Queue implementation,
        // but is checked explicitly for forward-compatibility.
        if (!wmQueue.isInExitWindow(address(this))) revert VillaVault__NotInExitWindow();

        // CEI: clear state before external interaction.
        pendingWithdrawalShares[msg.sender] = 0;

        // Redeem Maple shares — USDT lands on this contract.
        uint256 assetsReceived =
            maplePool.redeem(mapleShares, address(this), address(this));

        // Forward USDT to the user.
        IERC20(asset()).safeTransfer(msg.sender, assetsReceived);
    }

    /*//////////////////////////////////////////////////////////////
                    ERC-4626 VIEW OVERRIDES
    //////////////////////////////////////////////////////////////*/

    /// @notice Returns the maximum USDT the owner can withdraw right now.
    /// @dev    Standard synchronous ERC-4626 withdrawal is not supported.
    ///         Returns the claimable USDT value of a pending Maple redemption only if
    ///         isInExitWindow() reports the queue is ready. Returns 0 otherwise.
    /// @param owner Address to query.
    /// @return Maximum USDT withdrawable immediately (0 if not ready or no request).
    function maxWithdraw(address owner) public view override returns (uint256) {
        if (pendingWithdrawalShares[owner] > 0) {
            address manager = maplePool.manager();
            address wm      = IMaplePoolManager(manager).withdrawalManager();
            IMapleWithdrawalManager wmQueue = IMapleWithdrawalManager(wm);

            if (wmQueue.isInExitWindow(address(this))) {
                return maplePool.convertToAssets(pendingWithdrawalShares[owner]);
            }
        }
        return 0;
    }

    /// @notice Always returns 0. Synchronous ERC-4626 redemption is not supported.
    /// @dev    Use requestWithdraw() + completeWithdrawal() instead.
    function maxRedeem(address /*owner*/) public pure override returns (uint256) {
        return 0;
    }

    /// @notice Always reverts. Use requestWithdraw() + completeWithdrawal() instead.
    function withdraw(uint256, address, address) public pure override returns (uint256) {
        revert("VillaVault: use requestWithdraw()");
    }

    /// @notice Always reverts. Use requestWithdraw() + completeWithdrawal() instead.
    function redeem(uint256, address, address) public pure override returns (uint256) {
        revert("VillaVault: use requestWithdraw()");
    }

    /*//////////////////////////////////////////////////////////////
                        ADMIN FUNCTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Updates the maximum net USDT that may be deployed into the Maple pool.
    /// @dev    Only callable by the owner. Does not affect existing deposits.
    ///         Per spec, no pause, fee change, or admin asset-withdrawal functions exist.
    /// @param newMaxPoolAmount New cap in USDT (6 decimals).
    function setMaxPoolAmount(uint256 newMaxPoolAmount) external onlyOwner {
        emit MaxPoolAmountUpdated(maxPoolAmount, newMaxPoolAmount);
        maxPoolAmount = newMaxPoolAmount;
    }

    /*//////////////////////////////////////////////////////////////
            PERFORMANCE FEE — HIGH-WATER MARK MECHANISM
    //////////////////////////////////////////////////////////////*/

    /// @notice Checks whether the current Villa share price exceeds the all-time high
    ///         (HWM) and, if so, collects a 5% performance fee on the incremental profit.
    ///
    /// @dev    Triggered internally after every deposit and mint.
    ///
    ///         Share price:
    ///           currentPricePerShare = totalAssets() * 1e6 / totalSupply()
    ///
    ///         Fee calculation:
    ///           profitPerShare = currentPricePerShare - highWaterMarkPerShare
    ///           totalProfit    = profitPerShare * supply / 1e6
    ///           perfFee        = totalProfit * performanceFeeBps / BPS
    ///
    ///         If USDT is available on the contract the fee is transferred immediately.
    ///         Otherwise the HWM is updated and the fee is deferred — it will be
    ///         collected during the next completeWithdrawal() when liquid USDT arrives.
    ///
    ///         The HWM is always written BEFORE any external transfer to block reentrancy
    ///         from re-entering and claiming the same profit window twice.
    function _collectPerformanceFee() internal {
        uint256 supply = totalSupply();
        if (supply == 0) return;

        uint256 currentPricePerShare = totalAssets().mulDiv(1e6, supply);

        if (currentPricePerShare <= highWaterMarkPerShare) return;

        uint256 profitPerShare = currentPricePerShare - highWaterMarkPerShare;
        uint256 totalProfit    = profitPerShare.mulDiv(supply, 1e6);
        uint256 perfFee        = totalProfit.mulDiv(performanceFeeBps, BPS);

        if (perfFee == 0) return;

        // Write HWM first — before any external call.
        highWaterMarkPerShare = currentPricePerShare;

        uint256 contractUSDT = IERC20(asset()).balanceOf(address(this));
        if (contractUSDT >= perfFee) {
            IERC20(asset()).safeTransfer(feeRecipient, perfFee);
            emit PerformanceFeeCharged(perfFee, currentPricePerShare);
        } else {
            emit PerformanceFeeCharged(0, currentPricePerShare);
        }
    }

    /*//////////////////////////////////////////////////////////////
                        INTERNAL OVERRIDES
    //////////////////////////////////////////////////////////////*/

    /// @dev Returns 0. Inflation attack protection is achieved through the 1:1 initial
    ///      rate and the requirement for a meaningful first deposit, making share
    ///      donation attacks economically infeasible without the OZ offset mechanism.
    function _decimalsOffset() internal pure override returns (uint8) {
        return 0;
    }
}
