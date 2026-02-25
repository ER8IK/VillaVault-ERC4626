# Villa Vault ERC-4625

## Clone repository
```bash
git clone https://github.com/ER8IK/VillaVault-ERC4626.git
cd VillaVault-ERC4626
code .
```

## Install foundry libraries
```bash
forge install lib
```


## Run tests
```bash
forge test --match-path test/VillaVault.t.sol -vvvv
```

## Deploy
```bash
source .env
forge script script/Deploy.s.sol     --rpc-url $RPC_URL     --broadcast     --verify
```

## Environments
```bash
PRIVATE_KEY=YOUR_PRIVATE_KEY
RPC_URL=YOUR_RPC_URL
DEPLOYER_ADDRESS=WALLET_ADDRESS
ETHERSCAN_API_KEY=YOUR_ETHERSCAN_API_KEY
```

SEPOLIA ADDRESS: 0x49Fc9D9996744048B0C5D53E945AE8B65EC4A0Fb
ETHERSCAN LINK: https://sepolia.etherscan.io/address/0x49Fc9D9996744048B0C5D53E945AE8B65EC4A0Fb#code