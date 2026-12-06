import { describe, it, expect } from 'vitest'
import { factoryCandidates, factoryFromIsSlotReads, resolveFactory } from './factories'
import { ARC_MAINNET_ID, ARC_TESTNET_ID } from './chains'

const V10 = '0x674c5371813bdF8264831FB9B055a0006645F14a'
const V9 = '0x849eE5AEd72d1Ba5ADa092e0d68C4B2D161BE9c3'
const SLOT = '0x00000000000000000000000000000000000000a1'

describe('factoryCandidates', () => {
  it('orders v10 first, then legacy newest-to-oldest', () => {
    const c = factoryCandidates(ARC_TESTNET_ID)
    expect(c[0]).toEqual({ factory: V10, version: 'v10' })
    expect(c[1]).toEqual({ factory: V9, version: 'v9' })
    expect(c.slice(2).every((f) => f.version === 'legacy')).toBe(true)
    expect(c).toHaveLength(6)
  })
  it('mainnet has v10 and v9 only', () => {
    expect(factoryCandidates(ARC_MAINNET_ID)).toEqual([
      { factory: V10, version: 'v10' },
      { factory: V9, version: 'v9' },
    ])
  })
})

describe('factoryFromIsSlotReads', () => {
  it('picks the first candidate whose isSlot is true', () => {
    expect(factoryFromIsSlotReads(ARC_MAINNET_ID, [{ result: false }, { result: true }]))
      .toEqual({ factory: V9, version: 'v9' })
    expect(factoryFromIsSlotReads(ARC_MAINNET_ID, [{ result: true }, { result: false }]))
      .toEqual({ factory: V10, version: 'v10' })
    expect(factoryFromIsSlotReads(ARC_MAINNET_ID, [{ result: false }, { result: false }])).toBeNull()
  })
})

describe('resolveFactory', () => {
  const reader = (claims: Record<string, boolean>) => ({
    readContract: ({ address }: { address: string }) => Promise.resolve(claims[address.toLowerCase()] ?? false),
  })
  it('checks v10 first and falls back to legacy in order', async () => {
    expect(await resolveFactory(reader({ [V10.toLowerCase()]: true }), ARC_MAINNET_ID, SLOT))
      .toEqual({ factory: V10, version: 'v10' })
    expect(await resolveFactory(reader({ [V9.toLowerCase()]: true }), ARC_MAINNET_ID, SLOT))
      .toEqual({ factory: V9, version: 'v9' })
    expect(await resolveFactory(reader({}), ARC_MAINNET_ID, SLOT)).toBeNull()
  })
})
