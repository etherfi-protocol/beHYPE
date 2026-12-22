# Vendored contracts

Files copied unchanged from npm packages that have no git submodule source.

| Package | Version | npm `dist.shasum` | Files |
|---------|---------|-------------------|-------|
| `@layerzerolabs/utils-upgradeable-evm-contracts` | 1.2.84 | `78f98d3de5ac4cc907469b53e4515304c0b00862` | `contracts/allowlist/AllowlistBaseUpgradeable.sol`, `contracts/libs/EnumerableSetPagination.sol` |
| `@layerzerolabs/utils-evm-contracts` | 1.2.84 | `53b12699ace0df2ae2a36b8172818d787ea93f33` | `contracts/interfaces/IAllowlist.sol` |

Both packages are MIT licensed (see each `LICENSE`). To check a file against the registry:

```sh
npm pack @layerzerolabs/utils-upgradeable-evm-contracts@1.2.84
tar xzf layerzerolabs-utils-upgradeable-evm-contracts-1.2.84.tgz
diff package/contracts/allowlist/AllowlistBaseUpgradeable.sol \
  vendor/@layerzerolabs/utils-upgradeable-evm-contracts/contracts/allowlist/AllowlistBaseUpgradeable.sol
```
