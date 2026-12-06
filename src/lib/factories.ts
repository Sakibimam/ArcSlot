// Resolves which SlotFactory a slot belongs to. v10 stores terms as clone
// immutable args (recoverSlot takes the args blob); v9 and earlier take
// (creator, merchant, payRef) — the version decides which call shape to use.

import { SLOT_FACTORY_V9_ABI } from './abis'
import {
  type SupportedChainId,
  FACTORY_ADDRESSES,
  LEGACY_FACTORY_ADDRESSES,
} from './chains'

export type FactoryVersion = 'v10' | 'v9' | 'legacy'
export type Hex = `0x${string}`

export interface ResolvedFactory {
  factory: Hex
  version: FactoryVersion
}

/** v10 first, then legacy newest→oldest (v9, v8, …). */
export function factoryCandidates(chainId: SupportedChainId): ResolvedFactory[] {
  const out: ResolvedFactory[] = []
  const v10 = FACTORY_ADDRESSES[chainId]
  if (v10 !== '0x0000000000000000000000000000000000000000')
    out.push({ factory: v10, version: 'v10' })
  LEGACY_FACTORY_ADDRESSES[chainId].forEach((f, i) =>
    out.push({ factory: f, version: i === 0 ? 'v9' : 'legacy' }),
  )
  return out
}

interface IsSlotReader {
  readContract(args: {
    address: Hex
    abi: readonly unknown[]
    functionName: 'isSlot'
    args: [Hex]
  }): Promise<unknown>
}

/** The factory that created `slot`, or null when no factory claims it.
 *  isSlot is checked on v10 first, then legacies in order. */
export async function resolveFactory(
  reader: IsSlotReader,
  chainId: SupportedChainId,
  slot: string,
): Promise<ResolvedFactory | null> {
  for (const cand of factoryCandidates(chainId)) {
    const yes = await reader.readContract({
      address: cand.factory,
      abi: SLOT_FACTORY_V9_ABI,
      functionName: 'isSlot',
      args: [slot as Hex],
    })
    if (yes === true) return cand
  }
  return null
}

/** Which of a batch of isSlot results owns the slot — for the
 *  useReadContracts pattern (results align with factoryCandidates order). */
export function factoryFromIsSlotReads(
  chainId: SupportedChainId,
  results: readonly ({ result?: unknown } | undefined)[],
): ResolvedFactory | null {
  const cands = factoryCandidates(chainId)
  for (let i = 0; i < cands.length; i++) if (results[i]?.result === true) return cands[i]
  return null
}
