// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";


contract MockMaplePool is ERC20 {
    IERC20 public immutable usdt;

    // Симуляция доходности: 1e6 = 100%, 1.05e6 = 105%
    uint256 public yieldFactor = 1e6;

    mapping(address => uint256) public pendingShares;

    mapping(address => bool) public redeemReady;

    address public immutable manager;

    constructor(address _usdt, address _manager) ERC20("Maple syrupUSDT", "syrupUSDT") {
        usdt = IERC20(_usdt);
        manager = _manager;
    }

    // ── ERC-4626-like ──────────────────────────────────────────

    function asset() external view returns (address) {
        return address(usdt);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /// @dev convertToAssets учитывает накопленную доходность
    function convertToAssets(uint256 shares) public view returns (uint256) {
        return shares * yieldFactor / 1e6;
    }

    function convertToShares(uint256 assets) public view returns (uint256) {
        return assets * 1e6 / yieldFactor;
    }

    function totalAssets() external view returns (uint256) {
        return usdt.balanceOf(address(this));
    }

    function maxDeposit(address) external pure returns (uint256) {
        return type(uint256).max;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        usdt.transferFrom(msg.sender, address(this), assets);
        shares = convertToShares(assets);
        _mint(receiver, shares);
    }

    // ── Withdrawal Queue ───────────────────────────────────────

    function requestRedeem(uint256 shares, address owner) external returns (uint256) {
        _transfer(owner, address(this), shares);
        pendingShares[owner] += shares;
        redeemReady[owner] = false;
        return shares;
    }

    /// @dev Вызывается в тестах чтобы симулировать обработку очереди Maple
    function simulateQueueProcessed(address owner) external {
        redeemReady[owner] = true;
    }

    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets) {
        require(redeemReady[owner], "MockMaple: queue not processed");
        require(pendingShares[owner] >= shares, "MockMaple: insufficient pending");

        pendingShares[owner] -= shares;
        _burn(address(this), shares);

        assets = convertToAssets(shares);
        usdt.transfer(receiver, assets);
    }

    // ── Симуляция роста доходности ─────────────────────────────

    /// @dev Устанавливает yieldFactor для симуляции доходности
    ///      Например: setYield(1.05e6) → 5% доходность
    function setYield(uint256 _yieldFactor) external {
        yieldFactor = _yieldFactor;
    }

    /// @dev Добавляет USDT на баланс пула чтобы конвертации сходились
    function fundPool(uint256 amount) external {
        usdt.transferFrom(msg.sender, address(this), amount);
    }
}
