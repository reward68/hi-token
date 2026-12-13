# Hi Token (HIB) & Hi Art NFT

Hi Token (HIB) is a BEP-20 token on BNB Smart Chain, paired with the Hi Art (HIART)
generative-art NFT collection. HIB is the settlement asset for NFT staking rewards
and burn-to-redeem.

- Website: https://hib.florulent.com/
- Project overview: https://hib.florulent.com/whitepaper.html
- Token: `0xf25CA804A4aC75AFFcBB46974134FC1f57b58Cc8` ([BscScan](https://bscscan.com/token/0xf25CA804A4aC75AFFcBB46974134FC1f57b58Cc8))
- NFT: `0x6A179187C5c394dC39E30c84573CCAA5Fc6b7B85` ([BscScan](https://bscscan.com/address/0x6A179187C5c394dC39E30c84573CCAA5Fc6b7B85))
- Trading pair: [PancakeSwap V2 HIB/USDT](https://dexscreener.com/bsc/0x6b2e8Eb544367A26297A9B841948e22c8c11eB95)
- Contact: info@florulent.com

Founded and maintained by FLORULENT. Small independent experiment — not an
investment product, no promised returns. Contracts are upgradeable and
owner-controlled; source code is verified on BscScan.

## Contracts

- `contracts/HiToken.sol` — HIB token (ERC-20, upgradeable proxy)
- `contracts/HiArtNFT.sol` — Hi Art NFT (ERC-721, on-chain generative SVG,
  fusion/evolution, staking, marketplace, rental, burn-to-redeem)
- `contracts/Base.sol` — proxy and shared base
