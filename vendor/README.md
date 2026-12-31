# Vendored contracts

Files copied unchanged from npm packages that have no git submodule source. Do not edit them.

| Package | Version | npm `dist.integrity` | Files |
|---------|---------|----------------------|-------|
| `@layerzerolabs/utils-upgradeable-evm-contracts` | 4.0.27 | `sha512-ctVLQJq1i+sYXwkv76vcSfVJw8ePMWtL7bqzp1pRlROi3gFpTTw5fq/C9Dg/7XM31VXUEZEkra+UKyJLGsqE1A==` | `contracts/allowlist/AllowlistBaseUpgradeable.sol`, `contracts/credit-redirect/CreditRedirectBaseUpgradeable.sol`, `contracts/rate-limiter/RateLimiterBaseUpgradeable.sol`, `contracts/rate-limiter/libs/RateLimiterUtils.sol`, `contracts/libs/EnumerableSetPagination.sol` |
| `@layerzerolabs/utils-evm-contracts` | 4.0.27 | `sha512-Hp/Ja3NMXPleAw0DLVbc0XTG2Z+2CJ0pW4aes12MeCL0TPyZe9XQ3dQvpUBdsuybk255N/y2V3FbPEn191fjnw==` | `contracts/interfaces/IAllowlist.sol`, `ICreditRedirect.sol`, `ICreditRedirectAllowlist.sol`, `IRateLimiter.sol` |

Both packages are MIT licensed (see each `LICENSE`). To check a file against the registry:

```sh
npm pack @layerzerolabs/utils-upgradeable-evm-contracts@4.0.27
tar xzf layerzerolabs-utils-upgradeable-evm-contracts-4.0.27.tgz
diff package/contracts/rate-limiter/RateLimiterBaseUpgradeable.sol \
  vendor/@layerzerolabs/utils-upgradeable-evm-contracts/contracts/rate-limiter/RateLimiterBaseUpgradeable.sol
```
