// Loads the payment requests a wallet created, straight from the SlotFactory's
// on-chain index, so the dashboard works on any device. v10 and legacy
// factories are merged so existing v9 requests stay listed.

import { useReadContracts } from 'wagmi'
import { SLOT_FACTORY_ABI } from './abis'
import { type SupportedChainId } from './chains'
import { factoryCandidates } from './factories'
import type { StoredSlot } from './slot-logic'

const PAGE = 200n

export interface ChainRequest {
  exists: boolean
  creator: string
  merchant: string
  amount: bigint
  createdAt: bigint
  expiresAt: bigint
  label: string
}

export function useChainRequests(chainId: SupportedChainId, owner: string | undefined): StoredSlot[] {
  const factories = factoryCandidates(chainId)
  const { data: lists } = useReadContracts({
    contracts: factories.map((f) => ({
      address: f.factory,
      abi: SLOT_FACTORY_ABI,
      functionName: 'requestsOf' as const,
      args: [owner as `0x${string}`, 0n, PAGE] as const,
      chainId,
    })),
    query: { enabled: !!owner && factories.length > 0, refetchInterval: 15_000 },
  })
  const perFactory: { factory: `0x${string}`; address: string }[] = []
  factories.forEach((f, i) => {
    for (const s of (lists?.[i]?.result as readonly string[] | undefined) ?? [])
      perFactory.push({ factory: f.factory, address: s })
  })
  // Dedupe by slot address (a slot can only live under one factory anyway).
  const seen = new Set<string>()
  const slots = perFactory.filter(({ address }) => !seen.has(address.toLowerCase()) && seen.add(address.toLowerCase()))

  const { data } = useReadContracts({
    contracts: slots.map(({ factory, address }) => ({
      address: factory,
      abi: SLOT_FACTORY_ABI,
      functionName: 'requestOf' as const,
      args: [address as `0x${string}`] as const,
      chainId,
    })),
    query: { enabled: slots.length > 0 },
  })
  if (!owner || factories.length === 0) return []

  const out: StoredSlot[] = []
  slots.forEach(({ address }, i) => {
    const r = data?.[i]?.result as ChainRequest | undefined
    if (!r?.exists) return
    out.push({
      address,
      chainId,
      label: r.label,
      amount: r.amount > 0n ? r.amount : undefined,
      createdAt: Number(r.createdAt) * 1000,
    })
  })
  return out.sort((a, b) => (b.createdAt ?? 0) - (a.createdAt ?? 0))
}
