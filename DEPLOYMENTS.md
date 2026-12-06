# ArcSlot Contract Deployments

## Current (v10, 2026-12-07)

`SlotFactory` v10 `0x674c5371813bdF8264831FB9B055a0006645F14a`; it deploys its own `Slot` implementation
`0xF0762F0b5922aa718E7AaE09Fde671068E68613B` (plain CREATE at nonce 1, so the same on every chain). Deployed with
`scripts/deploy-deterministic.mjs` through the CREATE2 deployer (salt prefix unchanged, so vault addresses don't move).

| Network | Tx | Gas |
|---|---|---|
| Arc mainnet | [`0xa72491ee`](https://explorer.arc.io/tx/0xa72491ee475adb13097da875b492652bf86a7d618354a2c877ab1c57676ce407) | 3,335,163 (0.0667 USDC) |
| Arc testnet | [`0x4ae8d42e`](https://explorer.testnet.arc.io/tx/0x4ae8d42e14788e0a212d87f390abfec76e3ac273c95997e827de687a2e984e73) | 3,335,163 |

Not yet on Base, OP, Arbitrum, Polygon, Avalanche or Sepolia (v9 stays there for v9 slots).

What changed: a slot's terms (merchant, payRef, fee, fee recipient, reward cap, amount, expiry, label) are
appended to the clone as immutable args instead of being written by an initializer, so there is no `initialize()`
at all and the CREATE2 address commits to every term. The factory keeps one packed storage slot per clone.
`recoverSlot(creator, args)` replays the exact args read from Arc (`slotArgs(slot)`), rejects non-canonical
encodings, and the Slot ignores fees off Arc. Sweep economics, blacklist quarantine, held fees and the collector
rules are unchanged. Measured on Arc mainnet: `createRequest` 261,483 gas for a merchant's first link
([create](https://explorer.arc.io/tx/0xb5008a609bcf07d30105e8bde40db5ae1f04441939f1ce7c8fcef304a1e21862), [pay](https://explorer.arc.io/tx/0x647f83c7c587eab7ce12e537fa07e36001d4cf4dc0030a871674835375ff57c8), [collect](https://explorer.arc.io/tx/0x61ffd6946d204ffaf09a43ac58a099f8f7b45f07b74a6ab1af168bbcb21f3958)), about 230k after that, versus about 480k on v9 (0.0065 vs 0.012 USDC
at 25 gwei). v10 has not been through an Arc Studio review yet.

## v9

Deployed by the developer with `scripts/deploy-deterministic.mjs` (reads the key from `.env`, never from the
command line), via CREATE2 through the canonical deterministic deployer `0x4e59b44847b379578588920cA78FbF26c0B4956C`.
Arc Studio cannot sign on Arc mainnet and **did not deploy these contracts**; it audited v8 and wrote the v9 fix and
its tests ([`AUDIT-v8-mainnet.md`](AUDIT-v8-mainnet.md)). Because CREATE2 was used, the addresses are identical on every network.

| Contract | Address | Networks | Explorer |
|---|---|---|---|
| SlotFactory | `0x849eE5AEd72d1Ba5ADa092e0d68C4B2D161BE9c3` | Arc mainnet + testnet, Ethereum Sepolia, Base, OP Mainnet, Arbitrum, Polygon, Avalanche | [Arc Testnet](https://explorer.testnet.arc.io/address/0x849eE5AEd72d1Ba5ADa092e0d68C4B2D161BE9c3) |
| Slot (implementation) | `0x5B4f7e9F90c404F4C4926D2d039218de34567566` | Arc mainnet + testnet, Ethereum Sepolia, Base, OP Mainnet, Arbitrum, Polygon, Avalanche | [Arc Testnet](https://explorer.testnet.arc.io/address/0x5B4f7e9F90c404F4C4926D2d039218de34567566) |
| VaultFactory | `0x85154fE5e5F5d2e9d4f11ef3159EB5c451b1eB97` | Arc Testnet, Ethereum Sepolia | [Arc Testnet](https://explorer.testnet.arc.io/address/0x85154fE5e5F5d2e9d4f11ef3159EB5c451b1eB97) |
| SlotVault (implementation) | `0x192C03F98e1Bc1BbF6C50388A7D24ecFcb4280a0` | Arc Testnet, Ethereum Sepolia | [Arc Testnet](https://explorer.testnet.arc.io/address/0x192C03F98e1Bc1BbF6C50388A7D24ecFcb4280a0) |

VaultFactory and SlotVault are unchanged since v5 (same bytecode, same addresses), so existing vaults keep working.

### Arc mainnet (2026-10-28)

`Slot` and `SlotFactory` (v9) deployed to Arc mainnet (chain 5042) at the addresses above, from the developer's wallet
`0x30c7eE328B80ce1dc15AC8F75e1FfAf51B9bB9Fb` ([Slot tx](https://explorer.arc.io/tx/0xdcb4d777150fab4cb9a437b7c6d75475200db09c65351c97e321ef5602c730c6),
[SlotFactory tx](https://explorer.arc.io/tx/0x113ac1079a61e779dad6fa172bc9c1f1dafde1b3bd1be9aeed8992e804d647ed); 0.056 USDC gas).
On-chain runtime code is byte-identical to the tested testnet v9, and the implementation rejects `initialize()`.
The vault contracts are not deployed on mainnet.

### CCTP source chains (2026-12-06)

`Slot` and `SlotFactory` (v9) deployed to the mainnet chains the pay page offers as cross-chain sources, so
wrong-network recovery now works on each of them (deploy txs below; runtime code verified byte-identical to the
audited v9 and `factory.implementation()` points at the Slot on every chain). Ethereum mainnet is not deployed yet.

| Chain | Slot tx | SlotFactory tx |
|---|---|---|
| Base | [`0x18b3ca19`](https://basescan.org/tx/0x18b3ca19f63239a72eec182b755cf28592aefcc2bc96a96501b1281a1688ef46) | [`0x53736d6a`](https://basescan.org/tx/0x53736d6ad7743fdc94ba53af05565ad2f2869681663a692880c0bb83e43f06a5) |
| OP Mainnet | [`0xff6cf3f5`](https://optimistic.etherscan.io/tx/0xff6cf3f53d51063f0117b6006377b2fb501d563bc1939a965a16b55ec20984fc) | [`0x698d974e`](https://optimistic.etherscan.io/tx/0x698d974efe61f9156a809dd835b7a9ee742283d9a6f33058a3a68631b4d301bf) |
| Arbitrum | [`0x8589cd8b`](https://arbiscan.io/tx/0x8589cd8b4f5646189d79067550d45acb2ffbe458858e7d40a3a9650291131d16) | [`0x2ab7d23b`](https://arbiscan.io/tx/0x2ab7d23b63a61c5ae62302753fad78651170160ebd30c1e02315d0518321d9e4) |
| Polygon | [`0xcc87a2a5`](https://polygonscan.com/tx/0xcc87a2a5158ff26fc46862347a55c86ec655c9786d679d8b788e5aa49882c3af) | [`0xf09af19d`](https://polygonscan.com/tx/0xf09af19d84af140c6e08c466271c24bc3ada90d63e196475b520e23e0b2b3331) |
| Avalanche | [`0x4d29201b`](https://snowtrace.io/tx/0x4d29201beba09d5b7604cc83fef360aeaa71403c7265be4f21df348472c990e9) | [`0x56332739`](https://snowtrace.io/tx/0x5633273981c3c583bb635c2d8bd74945d3f86af6c6ccf28cb689818f4fc0915a) |

Deploy gas was bootstrapped from the wallet's USDC on Base via Relay's gasless permit flow (EIP-3009 signature per
hop; no origin-chain gas token needed).

First real mainnet cross-chain payment through the live app: a 0.2 USDC request on Arc paid from Base via CCTP
([create](https://explorer.arc.io/tx/0xb15a7ce176600f7b7b4f03bacde825d5f2d4b5f07c1e924f54b8ef759aaf222c),
[approve](https://basescan.org/tx/0xcbfcda0b903a690f604b11e124e146635ea361d7b1eb738b25d65d1ead6fc851),
[burn](https://basescan.org/tx/0x1bdb0a74fd82d06680562f86a01d0188b6b8f3c6585a42b015d50dcc5b23f5c4); slot
[`0xE086…BeAC`](https://explorer.arc.io/address/0xE08690A98645d6663Bd976975b22F9F61216BeAC)), then swept by the
collector ([sweep](https://explorer.arc.io/tx/0x75f3e1917d8fa63abc377b40972cf97a2bd3ed93da4860da41d414e9e6bac056);
reward 0.008718 − gas 0.00594 = +0.002778 USDC).

First real payment through the live app: a 1 USDC request created, paid by a second wallet and collected
([create](https://explorer.arc.io/tx/0x5924e6e36f71feef3f673a72a1b8a696bb6748e55d09233ddfbf2635e0376439), [pay](https://explorer.arc.io/tx/0x4f127ddac1c210556e10183328a9d7678f683e5254b7be05f2f8826562a5b41c), [collect](https://explorer.arc.io/tx/0x84d17dde8c5392a9a6ed389ff49ef679e083467ea671efb57406bf3dff8b334c)).

### What changed in v9 (Arc Studio pre-mainnet audit)

- **M-1 fixed: the Slot implementation is locked.** Its constructor marks it initialised, so nobody can call
  `initialize()` on the implementation and make themselves its merchant. Clones are unaffected (own storage).
  Test-first: `contracts/test/HardeningV9.t.sol` failed on v8 and passes on v9; also checked live on testnet
  (`initialize` on the implementation reverts `AlreadyInitialised()`).
- The same test file guards the v8 removal of `resolveQuarantine` (Studio's H-1 suggested re-adding it, which would
  reintroduce the v7 blacklist bypass; it was reclassified Info).
- Only Slot and SlotFactory changed; v8 slots keep working through `LEGACY_FACTORY_ADDRESSES`.
- v8 (`0x4baEfA…EB49` / `0x136F85…8DE2`) is superseded.

### What changed in v8 (independent review of v7)

Every issue from the developer's independent attack review of v7 is fixed, test-first. Details and the stress-test results are in [`SECURITY-REVIEW.md`](SECURITY-REVIEW.md).

- **No blacklist bypass.** A blacklisted merchant's funds stay frozen in the slot until Circle clears the address. `resolveQuarantine` is gone, so nobody can rewrite a slot's payout or fee terms.
- **A blacklisted fee wallet no longer blocks the merchant.** The merchant is paid, and the fee is held in the slot until `releaseHeldFees()` can pay the original fee recipient.
- **Native USDC sends work on Arc.** Slots accept native USDC there and refuse native coins elsewhere. `rescueToken` returns any other token to the merchant.
- **Recovery no longer depends on the creator.** `recoverSlot(creator, merchant, payRef)` lets anyone redeploy a slot off Arc, always with no fee. `creatorOf` records each slot's creator.
- **Collector limits.** A collector can only claim a reward for itself, which ends griefing and leaderboard spoofing, and a reward never exceeds 10% of the payment.

### What changed in v7 (white-hat review)

Found by the developer's white-hat pass while checking Arc Studio's v6 audit ([`AUDIT-v6.md`](AUDIT-v6.md)); full write-up and triage in [`SECURITY-REVIEW.md`](SECURITY-REVIEW.md):

- `SlotFactory` rejects a blacklisted merchant or fee recipient (`BlacklistedPayout()`) — Circle blacklists even the USDC contract itself, and a slot paying out to it would quarantine forever.
- `Slot.resolveQuarantine` refuses the USDC contract or a blacklisted address as the new payout (`BadPayout()`).
- App: the pay page only accepts slots the factory deployed (`isSlot`), and the vault badge requires a genuine SlotVault clone.

### What changed in v6 (audit follow-up)

Arc Studio's security review ([`AUDIT.md`](AUDIT.md), run on v5) reported one high-severity finding. The fixes were
written by the developer, test-first, and are not part of Studio's report:

- **H-1 fixed — front-running slot creation.** The slot address now commits to its creator:
  `salt = keccak256(creator, merchant, payRef)` and `predict(creator, merchant, payRef)`. Copying a pending
  `createSlot`/`createRequest` with different fees, amount or label lands on a different address, and the
  merchant's own transaction still succeeds. Wrong-network recovery must be run by the same wallet that created
  the request; the app checks this before sending any transaction.
- **L-1 fixed** — `Slot.resolveQuarantine` emits `QuarantineResolved`.
- **L-2 documented** — `sweepMany` NatSpec warns that oversized batches can exceed the block gas limit.
- **Deferred:** L-4 (`initiateRecovery` re-initiation) and L-5 (event ordering in `VaultFactory`) are low/negligible
  and would change the vault contracts' addresses, orphaning existing vaults. M-1 to M-3 and L-3/L-6 are Slither
  notes the review itself marks as non-exploitable or false positives.

---

## Superseded

Do not reference these in the app or in tests.

| Version | Contract | Address | Networks | Deployed by | Why superseded |
|---|---|---|---|---|---|
| v7 | SlotFactory | `0xFe3356346e2978a4BeA738e37144Ad52F4C8b01A` | Arc Testnet, Ethereum Sepolia | developer's deterministic script | blacklisted merchants could redirect frozen funds (and other v7 review findings) |
| v7 | Slot impl | `0x5Cdd775C5D1C832f52136a20996AeE0040D299Da` | Arc Testnet, Ethereum Sepolia | developer's deterministic script | replaced with v8 Slot |
| v6 | SlotFactory | `0xCEc73Fb0a1B24C2Bd44126c7E9CAD93126A41151` | Arc Testnet, Ethereum Sepolia | developer's deterministic script | accepted blacklisted payouts (could lock funds) |
| v6 | Slot impl | `0xAF526cE35D261330efFa49E62413Ed80CEe5b82C` | Arc Testnet, Ethereum Sepolia | developer's deterministic script | replaced with v7 Slot |
| v5 | SlotFactory | `0xaaC460901F37E2c250732D1e208e660F23D8E156` | Arc Testnet, Ethereum Sepolia | developer's deterministic script | audit H-1: slot address not bound to its creator |
| v5 | Slot impl | `0x5154cec13C1B652FdA465D92fe74aA42FEadfC04` | Arc Testnet, Ethereum Sepolia | developer's deterministic script | replaced with v6 Slot |
| v1 | SlotFactory | `0x34163d378498caca5cfedd06995f5cee02a14a45` | Arc Testnet | Arc Studio | predates `maxReimbursement` and base-fee gas pricing |
| v1 | Slot impl | `0x5825d935aa33a6bc0213d43c1c15c887fec8a990` | Arc Testnet | Arc Studio | predates `maxReimbursement` and base-fee gas pricing |
