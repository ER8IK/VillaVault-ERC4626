// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IMaplePoolManager
/// @notice Minimal interface for Maple V2 PoolManager
interface IMaplePoolManager {
    /// @notice Returns the address of the WithdrawalManager
    function withdrawalManager() external view returns (address);

    /// @notice Returns the pool associated with this manager
    function pool() external view returns (address);
}
