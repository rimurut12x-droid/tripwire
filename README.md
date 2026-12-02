# Tripwire

**One panic button for every chain you hold funds on.** Press it on any chain and your vaults on every other chain freeze about a second later. No server, no keeper, no bot: a reactive contract on Reactive Network does the relaying.

Built for the Reactive Omni Buildathon, track **Every Second Counts**.

**Demo video (55 s):** https://youtu.be/tTxRaZ3Hbj8

## The problem

Your key leaks. The drainer script sweeps chain after chain. You can freeze or move funds on one chain, but by the time you have switched RPCs, found gas and signed again on the next chain, it is already empty. Today every chain is its own island, and the attacker only needs to be faster than you on one of them.

On a single chain, a vault can't see what is happening on the others either. A drainer that takes a little from each chain stays under every per-chain limit.

## What Tripwire does

| Trigger | Where | Reactive Network does | Result |
|---|---|---|---|
| `panic()` by owner, guardian or recovery key | any vault | fans out a `freeze` callback to every other vault | every vault frozen within ~1-2 s |
| withdrawals across chains exceed a rolling limit | any vaults | sums `Outflow` events from **all** chains, trips once | every vault frozen, including the one being drained |
| `recover(newOwner)` by the cold recovery key | any vault | fans out `applyRecovery` to every other vault | owner rotated and unfrozen everywhere; the leaked key is dead on every chain |

The cross-chain outflow limit is the part a single-chain contract can't do: only the reactive contract sees every chain's withdrawals in one place.

## Architecture

```
 Base Sepolia                         Reactive Lasna                      Unichain Sepolia
┌──────────────────┐   Panic /      ┌──────────────────────┐  freeze /   ┌──────────────────┐
│ TripwireVault    │── Outflow / ──▶│ TripwireReactive     │── apply- ──▶│ TripwireVault    │
│  owner/guardian/ │   Recovered    │  - relay panics      │  Recovery   │                  │
│  recovery roles  │◀── callbacks ──│  - cross-chain       │◀── events ──│                  │
└──────────────────┘                │    outflow window    │             └──────────────────┘
                                    │  - relay rotations   │
                                    └──────────────────────┘
```

- [`src/TripwireVault.sol`](src/TripwireVault.sol): per-chain vault (native coin + ERC-20). Origin events: `Panic`, `Outflow`, `Recovered`. Callbacks: `freeze`, `applyRecovery`, both guarded by `onlyServiceProvider` (the callback proxy) **and** `onlyCallbackSender` (this exact reactive contract).
- [`src/TripwireReactive.sol`](src/TripwireReactive.sol): reactive contract on Lasna. Subscribes to three topics per registered vault, keeps the cross-chain outflow window, and requests callbacks with `requestCallbackV_1_0`.

### Safety details

- **Epochs.** Every recovery bumps an epoch. A freeze or rotation issued in an older epoch is ignored, so a message still in flight can never undo a newer recovery.
- **Least privilege.** The guardian key can only panic. Only the cold recovery key can unfreeze, and unfreezing always rotates the owner.
- **No loops.** Callback-side events (`Frozen`, `RecoveryApplied`) are not subscribed, so a relay can never trigger itself.
- **Trip once per window.** A velocity trip freezes everything once; further outflows in the same window cost no extra callbacks.
- **Callback fees** are paid from reserves deposited at each chain's callback proxy (`depositTo`), not from user funds.

## Deployed (testnet)

The deployer's first transaction on each chain created a contract, so all three contracts share one address:
**`0x64A2b23b2128a0D437Be5326182e6b9aFDE7dCaE`**.

| Contract | Chain | Address | Deploy tx |
|---|---|---|---|
| TripwireReactive | Reactive Lasna (5318007) | [`0x64A2b23b2128a0D437Be5326182e6b9aFDE7dCaE`](https://lasna.reactscan.net/address/0x64A2b23b2128a0D437Be5326182e6b9aFDE7dCaE) | [`0xf07d5d15…`](https://lasna.reactscan.net/tx/0xf07d5d155c23cd2c05d32b1a27e916cc175f6a1cba07fe2447458838f2602da5) |
| TripwireVault | Base Sepolia (84532) | [`0x64A2b23b2128a0D437Be5326182e6b9aFDE7dCaE`](https://sepolia.basescan.org/address/0x64A2b23b2128a0D437Be5326182e6b9aFDE7dCaE) | [`0x92390887…`](https://sepolia.basescan.org/tx/0x923908875770440c150755b9bb9ae361802ebb48f5e9ba92bd468270413d1f2a) |
| TripwireVault | Unichain Sepolia (1301) | [`0x64A2b23b2128a0D437Be5326182e6b9aFDE7dCaE`](https://sepolia.uniscan.xyz/address/0x64A2b23b2128a0D437Be5326182e6b9aFDE7dCaE) | [`0xe6693670…`](https://sepolia.uniscan.xyz/tx/0xe6693670d85908c5635e545b01f785c7ad557c8c6708ce2eb308fd451cc41548) |

Callback proxies: Base Sepolia `0x476F44b11F5C942c58f4c8E3d0300E5710743585`, Unichain Sepolia `0x775c9B990ADe401060B78D0e98684eEf8d2466C1`.
Cross-chain outflow limit: 0.05 ETH per rolling hour. Full config in [`deployments/testnet.json`](deployments/testnet.json).

### One complete loop, step by step

1. `panic()` on Base Sepolia: [`0x7b2cd849…`](https://sepolia.basescan.org/tx/0x7b2cd849fb4d5b5d4b14c2f9f23007acac6d201593b94b49773bbeecdad1dae8)
2. Reactive transaction on Lasna (`PanicRelayed`, callback requested): [`0xedd17ac6…`](https://lasna.reactscan.net/tx/0xedd17ac669848a5ded22f5010086ce7cac7a01dd0465ef380797e2f5532f562e)
3. `freeze` callback on Unichain Sepolia (`Frozen`): [`0xd72dfdeb…`](https://sepolia.uniscan.xyz/tx/0xd72dfdeb2faf3cdfd39e183f4f2e36c66ea54bdf92ede97c9922f61c292696b0)

Cross-chain velocity trip: 0.03 ETH withdrawn on Base Sepolia ([`0xc7dd50b7…`](https://sepolia.basescan.org/tx/0xc7dd50b777dbdbbcce4d67a55060a87aef8817ca078906c3416f1bdacaacb675)) and 0.03 ETH on Unichain Sepolia ([`0x8c3322fc…`](https://sepolia.uniscan.xyz/tx/0x8c3322fc531e38102166aa4ba85e7e29cd764d754764ad47fbc2ba96f719700a)). Each is under the limit alone. Lasna sums them and trips ([`0x3d04d0ed…`](https://lasna.reactscan.net/tx/0x3d04d0ed2fd2f28d489968c624b92080f53b747028106a7289f598b3f6318e01)), freezing both vaults ([Base `0x7b4d4230…`](https://sepolia.basescan.org/tx/0x7b4d42307e272b9e24359a674c0634632cd683f2dcc550e3a6471b5370c50849), [Unichain `0xfc9ac0fb…`](https://sepolia.uniscan.xyz/tx/0xfc9ac0fb81ec05b2eaaeb8985eca82931bd4e399705b8d0b514355c2c658fcc0)).


## Measured latency (full loop, live testnet)

| Loop | n | on-chain s (min / median / p90 / max) | wall-clock ms (min / median / p90 / max) |
|---|---|---|---|
| panic | 7 | 1 / 2 / 2 / 2 | 1308 / 2981 / 3064 / 3467 |
| recovery | 10 | 0 / 2.0 / 3 / 3 | 1243 / 3151.0 / 4143 / 4469 |
| velocity | 3 | 2 / 2 / 2 / 2 | 3582 / 3859 / 4163 / 4163 |

- **On-chain seconds**: destination block timestamp minus origin block timestamp, origin event to callback landing.
- **Wall-clock ms**: origin receipt seen over public RPC to destination event seen over public RPC (includes RPC lag).

Panic to frozen on the other chain: **median 2 s on-chain**. Every loop with all three tx hashes is listed in [`docs/LATENCY.md`](docs/LATENCY.md).


## Run it yourself

```bash
git clone --recursive https://github.com/rimurut12x-droid/tripwire && cd tripwire
forge test            # 26 tests incl. fuzzing, with a mock system contract and callback proxy
```

Deploy (needs a funded key in `.secrets/deployer.env` and a recovery key in `.secrets/recovery.env`):

```bash
./scripts/deploy.sh                 # Lasna reactive + Base/Unichain vaults, wired and funded
node scripts/loop.mjs panic 6       # live panic + recovery loops, alternating chains
node scripts/loop.mjs velocity      # live cross-chain outflow trip + recovery
```

Every loop appends its tx hashes, block timestamps and wall-clock latency to `deployments/loops.json`.

## License

MIT
