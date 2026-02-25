// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

contract MockMapleWithdrawalManager {
    mapping(address => uint256) public lockedSharesMap;

    function isInExitWindow(address) external pure returns (bool) {
        return true;
    }

    function lockedShares(address owner) external view returns (uint256) {
        return lockedSharesMap[owner];
    }


    function previewRedeem(address owner, uint256 shares)
        external
        view
        returns (uint256 redeemableShares, uint256 resultingAssets)
    {
        redeemableShares = lockedSharesMap[owner];
        
        resultingAssets = redeemableShares;
    }

    function previewWithdraw(address owner, uint256 assets)
        external
        view
        returns (uint256 redeemableAssets, uint256 resultingShares)
    {
        redeemableAssets = assets;
        resultingShares = lockedSharesMap[owner];
    }

    
    function setLockedShares(address owner, uint256 shares) external {
        lockedSharesMap[owner] = shares;
    }
}
