// Controllable wagmi hook mock for component integration tests.
import { vi } from 'vitest'

type ReadArgs = { functionName?: string; args?: readonly unknown[]; query?: { enabled?: boolean } }

export const wagmiState = {
  account: { address: undefined, chainId: undefined } as { address: string | undefined; chainId: number | undefined; connector?: unknown },
  readContracts: { data: undefined as unknown, isLoading: false, isError: false },
  /** Default result for useReadContract. */
  readContract: { data: undefined as unknown },
  /** Per-functionName overrides for useReadContract. */
  readByFn: {} as Record<string, unknown>,
  /** Per-contract overrides for useReadContracts: looked up as
   *  `${functionName}:${address}:${arg0}` → `${functionName}:${address}` →
   *  `${functionName}`; the value is used as that contract's result. */
  readContractsByFn: {} as Record<string, unknown>,
  /** useBytecode results, keyed by lower-case address. */
  bytecode: {} as Record<string, string>,
  /** Every useReadContract call made while rendering, for asserting args. */
  readCalls: [] as ReadArgs[],
  gasPrice: undefined as bigint | undefined,
  block: undefined as { baseFeePerGas?: bigint } | undefined,
  estimateGas: undefined as bigint | undefined,
  write: { data: undefined as string | undefined, isPending: false, error: null as Error | null },
  waitReceipt: { data: undefined as unknown, isLoading: false, isSuccess: false },
  writeContract: vi.fn(),
  switchChain: vi.fn(),
  refetch: vi.fn(),
  resetWrite: vi.fn(),
  /** usePublicClient().readContract — keyed by functionName. */
  publicReads: {} as Record<string, unknown>,
  publicReadContract: vi.fn(),
  signMessageAsync: vi.fn(),
  switchChainAsync: vi.fn(),
}

export function resetWagmi() {
  wagmiState.account = { address: undefined, chainId: undefined, connector: { getProvider: () => Promise.resolve({ request: vi.fn() }) } }
  wagmiState.switchChainAsync = vi.fn(() => Promise.resolve())
  wagmiState.readContracts = { data: undefined, isLoading: false, isError: false }
  wagmiState.readContract = { data: undefined }
  wagmiState.readByFn = {}
  wagmiState.readContractsByFn = {}
  wagmiState.readCalls = []
  wagmiState.bytecode = {}
  wagmiState.gasPrice = undefined
  wagmiState.block = undefined
  wagmiState.estimateGas = undefined
  wagmiState.write = { data: undefined, isPending: false, error: null }
  wagmiState.waitReceipt = { data: undefined, isLoading: false, isSuccess: false }
  wagmiState.writeContract = vi.fn()
  wagmiState.switchChain = vi.fn()
  wagmiState.refetch = vi.fn()
  wagmiState.resetWrite = vi.fn()
  wagmiState.publicReads = {}
  wagmiState.publicReadContract = vi.fn((args: { functionName: string }) => {
    if (!(args.functionName in wagmiState.publicReads)) return Promise.reject(new Error(`no mock for ${args.functionName}`))
    return Promise.resolve(wagmiState.publicReads[args.functionName])
  })
  wagmiState.signMessageAsync = vi.fn(() => Promise.resolve(`0x${'0b'.repeat(65)}`))
}

export const wagmiModule = {
  useAccount: () => wagmiState.account,
  useReadContracts: (args?: { contracts?: readonly { address?: string; functionName?: string; args?: readonly unknown[] }[] }) => {
    const contracts = args?.contracts ?? []
    const specAt = (c: (typeof contracts)[number]) => {
      const fn = c?.functionName ?? ''
      const addr = c?.address?.toLowerCase() ?? ''
      const a0 = c?.args?.[0]
      const arg0 = typeof a0 === 'string' ? a0.toLowerCase() : ''
      for (const key of [`${fn}:${addr}:${arg0}`, `${fn}:${addr}`, fn]) {
        const spec = wagmiState.readContractsByFn[key]
        if (spec !== undefined) return spec
      }
      return undefined
    }
    const any = contracts.some((c) => specAt(c) !== undefined)
    if (any || contracts.length === 0) {
      return { data: contracts.map((c) => ({ result: specAt(c) })), isLoading: false, isError: false, refetch: wagmiState.refetch }
    }
    return { ...wagmiState.readContracts, refetch: wagmiState.refetch }
  },
  useEstimateGas: () => ({ data: wagmiState.estimateGas }),
  useGasPrice: () => ({ data: wagmiState.gasPrice }),
  useBlock: () => ({ data: wagmiState.block }),
  useReadContract: (args: ReadArgs) => {
    wagmiState.readCalls.push(args)
    if (args.query?.enabled === false) return { data: undefined, refetch: wagmiState.refetch }
    const fn = args.functionName ?? ''
    const data = fn in wagmiState.readByFn ? wagmiState.readByFn[fn] : wagmiState.readContract.data
    return { data, refetch: wagmiState.refetch }
  },
  useBytecode: (args: { address?: string }) => ({ data: args.address ? wagmiState.bytecode[args.address.toLowerCase()] : undefined }),
  useWriteContract: () => ({ ...wagmiState.write, writeContract: wagmiState.writeContract, reset: wagmiState.resetWrite }),
  useWaitForTransactionReceipt: () => wagmiState.waitReceipt,
  useSwitchChain: () => ({ switchChain: wagmiState.switchChain, switchChainAsync: wagmiState.switchChainAsync, isPending: false }),
  usePublicClient: () => ({ readContract: wagmiState.publicReadContract }),
  useSignMessage: () => ({ signMessageAsync: wagmiState.signMessageAsync }),
}

export const connectkitModule = {
  ConnectKitButton: () => <button type="button">Connect Wallet</button>,
}
