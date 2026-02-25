// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IMapleWithdrawalManagerQueue
/// @notice Interface for Maple V2 WithdrawalManagerQueue
interface IMapleWithdrawalManagerQueue {
    /// @notice Returns the amount of shares locked (pending withdrawal) for an owner
    /// @param owner Address of the share owner
    /// @return shares Amount of locked shares
    function lockedShares(address owner) external view returns (uint256 shares);

    /// @notice Returns whether a withdrawal request is ready to be processed
    /// @param owner Address of the share owner
    /// @return isReady True if withdrawal can be executed
    function isInExitWindow(address owner) external view returns (bool isReady);

    /// @notice Returns the amount of assets available for withdrawal for an owner
    /// @param owner Address of the share owner
    /// @return assets Amount of assets available
    function previewRedeem(address owner, uint256 shares) external view returns (uint256 assets);
}
