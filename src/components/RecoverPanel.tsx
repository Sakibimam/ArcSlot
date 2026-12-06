import { useState } from 'react'
import { useAccount, useReadContracts, useSignMessage, useSwitchChain, useWriteContract } from 'wagmi'
import { type ContractFunctionParameters, erc20Abi } from 'viem'
import { LifeBuoy } from 'lucide-react'
import { SLOT_ABI, SLOT_FACTORY_ABI } from '@/lib/abis'
import { type SupportedChainId, getVaultFactoryAddress } from '@/lib/chains'
import { factoryCandidates, factoryFromIsSlotReads } from '@/lib/factories'
import { type SourceChain, sourceChainsFor } from '@/lib/crosschain'
import { type RecoveryStep, planRecovery } from '@/lib/recovery'
import { executeRecovery, probeRecovery } from '@/lib/recovery-exec'
import { chainIO } from '@/lib/recovery-io'
import { formatUsdc6 } from '@/lib/slot-logic'
import { loadVault } from '@/lib/vault-store'
import { getUsdc } from '@/onchain-facts'
import { Button } from './ui'

type Hex = `0x${string}`

interface RecoverPanelProps {
  arcChainId: SupportedChainId
  slot: string
}

const STEP_TEXT: Record<RecoveryStep, (chain: string) => string> = {
  createVault: (c) => `Recreating your vault on ${c}…`,
  createSlot:  (c) => `Deploying the payment address on ${c}…`,
  collect:     () => 'Collecting…',
  withdraw:    () => 'Sign in your wallet to release the funds…',
}

export function RecoverPanel({ arcChainId, slot }: RecoverPanelProps) {
  const { address: wallet } = useAccount()
  const { switchChainAsync } = useSwitchChain()
  const { writeContractAsync } = useWriteContract()
  const { signMessageAsync } = useSignMessage()
  const chains = sourceChainsFor(arcChainId)
  const usdcOn = (c: SourceChain) => getUsdc(c.chainId)?.address as Hex

  const candidates = factoryCandidates(arcChainId)
  const contracts: (ContractFunctionParameters & { chainId: number })[] = [
    { address: slot as Hex, abi: SLOT_ABI, functionName: 'merchant', chainId: arcChainId },
    { address: slot as Hex, abi: SLOT_ABI, functionName: 'payRef', chainId: arcChainId },
    ...chains.map((c) => ({
      address: usdcOn(c), abi: erc20Abi, functionName: 'balanceOf', args: [slot as Hex], chainId: c.chainId,
    })),
    ...candidates.map((f) => ({
      address: f.factory, abi: SLOT_FACTORY_ABI, functionName: 'isSlot', args: [slot as Hex], chainId: arcChainId,
    })),
  ]
  const { data, refetch } = useReadContracts({ contracts, query: { refetchInterval: 30_000 } })
  const merchant = data?.[0]?.result as string | undefined
  const payRef = data?.[1]?.result as string | undefined
  const stray = chains
    .map((chain, i) => ({ chain, amount: data?.[2 + i]?.result }))
    .filter((s): s is { chain: SourceChain; amount: bigint } => typeof s.amount === 'bigint' && s.amount > 0n)
  const resolved = factoryFromIsSlotReads(arcChainId, (data ?? []).slice(2 + chains.length))

  // Once the owning factory is known: creator for the address commitment, and
  // for v10 the clone args blob that recoverSlot replays on the other chain.
  const isV10 = resolved?.version === 'v10'
  const { data: meta } = useReadContracts({
    contracts: resolved
      ? ([
          { address: resolved.factory, abi: SLOT_FACTORY_ABI, functionName: 'creatorOf', args: [slot as Hex], chainId: arcChainId },
          ...(isV10 ? [{ address: resolved.factory, abi: SLOT_FACTORY_ABI, functionName: 'slotArgs', args: [slot as Hex], chainId: arcChainId }] : []),
        ] as (ContractFunctionParameters & { chainId: number })[])
      : [],
    query: { enabled: !!resolved },
  })
  const creator = meta?.[0]?.result as string | undefined
  const slotArgs = isV10 ? (meta?.[1]?.result as string | undefined) : undefined

  const [busy, setBusy] = useState<string | null>(null)
  const [status, setStatus] = useState<Record<string, string>>({})
  const [recovered, setRecovered] = useState<Record<string, boolean>>({})

  if (!merchant || stray.length === 0) return null

  const record = wallet ? loadVault(arcChainId, wallet) : null
  const payout: 'wallet' | 'vault' | 'other' =
    wallet && merchant.toLowerCase() === wallet.toLowerCase() ? 'wallet'
      : record && merchant.toLowerCase() === record.vault.toLowerCase() ? 'vault'
        : 'other'
  const vault = record?.salt && record.pqKey && record.recoveryDelay
    ? { address: record.vault, owner: wallet!, pqKey: record.pqKey, twoKey: record.twoKey ?? true, recoveryDelay: record.recoveryDelay, salt: record.salt }
    : undefined

  async function recover(chain: SourceChain) {
    const factory = resolved?.factory
    const vaultFactory = getVaultFactoryAddress(arcChainId)
    // The vault factory only matters for vault payouts; mainnet doesn't have one yet.
    if (!factory || !resolved || !wallet || !payRef || !merchant || !creator) return
    if (isV10 && !slotArgs) return
    if (payout === 'vault' && !vaultFactory) return
    const payee = merchant
    const say = (text: string) => setStatus((s) => ({ ...s, [chain.key]: text }))
    setBusy(chain.key)
    try {
      await switchChainAsync({ chainId: chain.chainId })
      const io = chainIO(chain.chainId, {
        write: (args) => writeContractAsync(args as never),
        signMessage: (digest) => signMessageAsync({ message: { raw: digest } }),
      })
      const found = await probeRecovery(io, { factory, version: resolved.version, slot, vault: payout === 'vault' ? record?.vault : undefined, creator, merchant: payee, payRef, args: slotArgs })
      const plan = planRecovery({ ...found, payout, vault })
      if (!plan.ok) {
        say(
          plan.reason === 'not-deployed'
            ? `Recovery isn't set up on ${chain.name} yet. It will work once Slot is deployed there.`
            : plan.reason === 'vault-settings-missing'
            ? 'Restore your vault backup on this device first; recovery needs its settings.'
            : plan.reason === 'address-mismatch'
            ? `Recovery on ${chain.name} would not match the paid address, so nothing was sent.`
            : 'Only the payee can recover this.',
        )
        return
      }
      const { recovered: r } = await executeRecovery(
        io,
        { steps: plan.steps, chainId: chain.chainId, usdc: usdcOn(chain), factory, version: resolved.version, vaultFactory: vaultFactory ?? undefined, slot, merchant: payee, payRef, wallet, creator, args: slotArgs, vault },
        (s) => say(STEP_TEXT[s](chain.name)),
      )
      say(`Recovered ${formatUsdc6(r)} USDC on ${chain.name} to your wallet.`)
      setRecovered((prev) => ({ ...prev, [chain.key]: true }))
      void refetch()
      await switchChainAsync({ chainId: arcChainId }).catch(() => undefined)
    } catch (e) {
      say(/rejected|denied/i.test(String(e)) ? 'You cancelled the recovery.' : 'Recovery failed. Try again.')
    } finally { setBusy(null) }
  }

  return (
    <div className="px-4 pb-4 space-y-2">
      {stray.map(({ chain, amount }) => (
        <div
          key={chain.key}
          className="rounded-[14px] p-3 text-xs space-y-2"
          style={{ background: 'rgba(154,91,0,0.07)', color: 'var(--amber)', border: '1px solid rgba(154,91,0,0.15)' }}
        >
          <p className="flex gap-2">
            <LifeBuoy className="size-4 shrink-0" />
            <span>{formatUsdc6(amount)} USDC was sent on {chain.name} by mistake.</span>
          </p>
          {recovered[chain.key] ? null : payout === 'other' ? (
            <p className="text-ink/80">Only the payee can recover this.</p>
          ) : (
            <Button
              variant="secondary"
              className="w-full"
              loading={busy === chain.key}
              disabled={!!busy}
              onClick={() => void recover(chain)}
            >
              Recover to my wallet
            </Button>
          )}
          {status[chain.key] && <p className="text-ink/80">{status[chain.key]}</p>}
        </div>
      ))}
    </div>
  )
}
