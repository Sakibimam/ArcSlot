// Runs a recovery plan on the foreign chain. Chain access is injected so the
// exact transaction sequence is unit-tested without a wallet or RPC.

import { erc20Abi } from 'viem'
import { SLOT_ABI, SLOT_FACTORY_ABI, SLOT_FACTORY_V9_ABI, SLOT_VAULT_ABI, VAULT_FACTORY_ABI } from './abis'
import type { FactoryVersion } from './factories'
import type { RecoveryStep, VaultSettings } from './recovery'

type Hex = `0x${string}`

export interface ChainIO {
  getCode(address: string): Promise<string | undefined>
  read(args: { address: Hex; abi: readonly unknown[]; functionName: string; args?: readonly unknown[] }): Promise<unknown>
  write(args: { address: Hex; abi: readonly unknown[]; functionName: string; args?: readonly unknown[]; chainId: number }): Promise<Hex>
  wait(hash: Hex): Promise<void>
  /** EIP-191 signature over a raw 32-byte digest by the connected wallet */
  signMessage(digest: Hex): Promise<Hex>
}

const hasCode = (c: string | undefined) => !!c && c !== '0x'

/** The address recoverSlot deploys there; slots commit to their original creator.
 *  v10 commits to the full args blob; v9/legacy to (creator, merchant, payRef). */
const predictFor = (
  io: ChainIO,
  p: { factory: string; version?: FactoryVersion; creator: string; merchant: string; payRef: string; args?: string },
) =>
  p.version === 'v10'
    ? (io.read({
        address: p.factory as Hex, abi: SLOT_FACTORY_ABI, functionName: 'predict', args: [p.creator, p.args],
      }) as Promise<string>)
    : (io.read({
        address: p.factory as Hex, abi: SLOT_FACTORY_V9_ABI, functionName: 'predict', args: [p.creator, p.merchant, p.payRef],
      }) as Promise<string>)

const sameAddress = (a: string, b: string) => a.toLowerCase() === b.toLowerCase()

export async function probeRecovery(
  io: ChainIO,
  p: {
    factory: string
    /** v10 slots replay the args blob; v9/legacy use the (merchant, payRef) triple. */
    version?: FactoryVersion
    slot: string
    vault?: string
    creator: string
    merchant: string
    payRef: string
    /** clone args from slotArgs() — required for v10 slots. */
    args?: string
  },
) {
  const [factory, slot, vault] = await Promise.all([
    io.getCode(p.factory),
    io.getCode(p.slot),
    p.vault ? io.getCode(p.vault) : Promise.resolve(undefined),
  ])
  const found = { factoryThere: hasCode(factory), slotThere: hasCode(slot), vaultThere: hasCode(vault) }
  if (!found.factoryThere || found.slotThere) return { ...found, addressMatches: true }
  // v10 needs the slot's args blob to predict; without it we can't prove the
  // address, so the plan must refuse rather than deploy to the wrong one.
  if ((p.version ?? 'v9') === 'v10' && !p.args) return { ...found, addressMatches: false }
  return { ...found, addressMatches: sameAddress(await predictFor(io, p), p.slot) }
}

export async function executeRecovery(
  io: ChainIO,
  p: {
    steps: RecoveryStep[]
    chainId: number
    usdc: string
    factory: string
    version?: FactoryVersion
    /** Only needed when the plan includes createVault (absent on Arc mainnet). */
    vaultFactory?: string
    slot: string
    merchant: string
    payRef: string
    wallet: string
    /** The request's creator on Arc (SlotFactory.creatorOf); the address commits to it. */
    creator: string
    /** clone args from slotArgs() — required when version is 'v10'. */
    args?: string
    vault?: VaultSettings & { address: string }
  },
  onStep?: (step: RecoveryStep) => void,
): Promise<{ recovered: bigint }> {
  if (p.steps.includes('withdraw') && !p.vault) throw new Error('Vault details are needed to withdraw recovered funds')
  if (p.steps.includes('createVault') && !p.vaultFactory) throw new Error('The vault factory address is needed to recreate the vault')
  if (p.version === 'v10' && p.steps.includes('createSlot') && !p.args)
    throw new Error('The slot args (SlotFactory.slotArgs on Arc) are needed to redeploy a v10 slot')
  const send = async (args: Parameters<ChainIO['write']>[0]) => io.wait(await io.write(args))
  const balanceOf = (who: string) =>
    io.read({ address: p.usdc as Hex, abi: erc20Abi, functionName: 'balanceOf', args: [who] }) as Promise<bigint>

  // Checked before any transaction: never deploy a slot at a different address.
  if (p.steps.includes('createSlot') && !sameAddress(await predictFor(io, p), p.slot)) {
    throw new Error('The recovered address would not match the paid address')
  }

  let recovered = 0n
  for (const step of p.steps) {
    onStep?.(step)
    if (step === 'createVault') {
      const v = p.vault!
      await send({
        address: p.vaultFactory as Hex, abi: VAULT_FACTORY_ABI, functionName: 'createVault', chainId: p.chainId,
        args: [v.owner, v.pqKey, v.twoKey, BigInt(v.recoveryDelay), v.salt],
      })
    } else if (step === 'createSlot') {
      // Off Arc anyone may deploy the creator's slot (no fee, no reward to hijack).
      await send(
        p.version === 'v10'
          ? {
              address: p.factory as Hex, abi: SLOT_FACTORY_ABI, functionName: 'recoverSlot', chainId: p.chainId,
              args: [p.creator, p.args],
            }
          : {
              address: p.factory as Hex, abi: SLOT_FACTORY_V9_ABI, functionName: 'recoverSlot', chainId: p.chainId,
              args: [p.creator, p.merchant, p.payRef],
            },
      )
    } else if (step === 'collect') {
      recovered = await balanceOf(p.slot)
      await send({ address: p.slot as Hex, abi: SLOT_ABI, functionName: 'sweep', chainId: p.chainId })
    } else {
      // Off Arc the vault releases funds with the owner wallet's signature alone.
      const vault = p.vault!.address as Hex
      const amount = await balanceOf(vault)
      const deadline = BigInt(Math.floor(Date.now() / 1000) + 3600)
      const digest = (await io.read({
        address: vault, abi: SLOT_VAULT_ABI, functionName: 'withdrawDigest',
        args: [p.wallet, amount, 0n, deadline],
      })) as Hex
      const ownerSig = await io.signMessage(digest)
      await send({
        address: vault, abi: SLOT_VAULT_ABI, functionName: 'withdraw', chainId: p.chainId,
        args: [p.wallet, amount, 0n, deadline, '0x', ownerSig],
      })
    }
  }
  return { recovered }
}
