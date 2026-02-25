// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IMaplePool
/// @notice Minimal interface for Maple V2 Pool (ERC-4626 compatible)
interface IMaplePool {
    /*//////////////////////////////////////////////////////////////
                            ERC-4626 STANDARD
    //////////////////////////////////////////////////////////////*/

    /// @notice Returns the address of the underlying asset (USDT)
    function asset() external view returns (address);

    /// @notice Returns total assets managed by the pool
    function totalAssets() external view returns (uint256);

    /// @notice Converts pool shares to underlying asset amount
    /// @param shares Amount of pool shares
    /// @return assets Amount of underlying assets
    function convertToAssets(uint256 shares) external view returns (uint256 assets);

    /// @notice Converts underlying asset amount to pool shares
    /// @param assets Amount of underlying assets
    /// @return shares Amount of pool shares
    function convertToShares(uint256 assets) external view returns (uint256 shares);

    /// @notice Deposits assets into the pool, minting shares to receiver
    /// @param assets Amount of assets to deposit
    /// @param receiver Address to receive minted shares
    /// @return shares Amount of shares minted
    function deposit(uint256 assets, address receiver) external returns (uint256 shares);

    /// @notice Returns the balance of pool shares for an account
    function balanceOf(address account) external view returns (uint256);

    /// @notice Returns the maximum amount of assets that can be deposited
    function maxDeposit(address receiver) external view returns (uint256);

    /*//////////////////////////////////////////////////////////////
                        MAPLE-SPECIFIC: WITHDRAWAL QUEUE
    //////////////////////////////////////////////////////////////*/

    /// @notice Initiates a redemption request for shares (async withdrawal)
    /// @param shares Amount of shares to redeem
    /// @param owner Address that owns the shares
    /// @return escrowedShares Amount of shares placed in escrow
    function requestRedeem(uint256 shares, address owner) external returns (uint256 escrowedShares);

    /// @notice Completes a previously requested redemption
    /// @param shares Amount of shares to redeem
    /// @param receiver Address to receive the assets
    /// @param owner Address that owns the shares
    /// @return assets Amount of assets returned
    function redeem(uint256 shares, address receiver, address owner) external returns (uint256 assets);

    /// @notice Returns the address of the pool manager
    function manager() external view returns (address);
}
