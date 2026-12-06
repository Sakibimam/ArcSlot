import { describe, it, expect, beforeEach } from 'vitest'
import { renderHook } from '@testing-library/react'
import { wagmiState, wagmiModule, resetWagmi } from '@/test/wagmi-mock'

vi.mock('wagmi', () => wagmiModule)

import { vi } from 'vitest'
import { useChainRequests } from './use-chain-requests'

const ME = '0x1111111111111111111111111111111111111111'
const V10 = '0x674c5371813bdF8264831FB9B055a0006645F14a'
const V9 = '0x849eE5AEd72d1Ba5ADa092e0d68C4B2D161BE9c3'
const S1 = '0x00000000000000000000000000000000000000a1'
const S2 = '0x00000000000000000000000000000000000000a2'

const req = (createdAt: bigint, label: string, exists = true) => ({
  exists, creator: ME, merchant: ME, amount: 0n, createdAt, expiresAt: 0n, label,
})

beforeEach(() => resetWagmi())

describe('useChainRequests', () => {
  it('returns nothing without a wallet', () => {
    const { result } = renderHook(() => useChainRequests(5042002, undefined))
    expect(result.current).toEqual([])
  })

  it('turns the creator index into stored-slot entries, newest first', () => {
    wagmiState.readContractsByFn = {
      [`requestsOf:${V10.toLowerCase()}:${ME.toLowerCase()}`]: [S1, S2],
      [`requestOf:${V10.toLowerCase()}:${S1}`]: req(100n, 'One'),
      [`requestOf:${V10.toLowerCase()}:${S2}`]: req(200n, 'Two'),
    }
    const { result } = renderHook(() => useChainRequests(5042002, ME))
    expect(result.current).toEqual([
      { address: S2, chainId: 5042002, label: 'Two', amount: undefined, createdAt: 200_000 },
      { address: S1, chainId: 5042002, label: 'One', amount: undefined, createdAt: 100_000 },
    ])
  })

  it('merges v10 and v9 requests, deduped, newest first (mainnet mix)', () => {
    wagmiState.readContractsByFn = {
      [`requestsOf:${V10.toLowerCase()}:${ME.toLowerCase()}`]: [S2],
      [`requestsOf:${V9.toLowerCase()}:${ME.toLowerCase()}`]: [S1],
      [`requestOf:${V10.toLowerCase()}:${S2}`]: req(300n, 'New'),
      [`requestOf:${V9.toLowerCase()}:${S1}`]: { ...req(50n, 'Old'), amount: 5_000_000n },
    }
    const { result } = renderHook(() => useChainRequests(5042, ME))
    expect(result.current).toEqual([
      { address: S2, chainId: 5042, label: 'New', amount: undefined, createdAt: 300_000 },
      { address: S1, chainId: 5042, label: 'Old', amount: 5_000_000n, createdAt: 50_000 },
    ])
  })

  it('drops slots whose requestOf says they are plain slots', () => {
    wagmiState.readContractsByFn = {
      [`requestsOf:${V10.toLowerCase()}:${ME.toLowerCase()}`]: [S1],
      [`requestOf:${V10.toLowerCase()}:${S1}`]: req(100n, 'Nope', false),
    }
    const { result } = renderHook(() => useChainRequests(5042002, ME))
    expect(result.current).toEqual([])
  })
})
