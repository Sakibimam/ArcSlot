import { useEffect, useRef, useState } from 'react'
import { useAccount, useBlock, useEstimateGas, useGasPrice, useReadContract, useSwitchChain, useWaitForTransactionReceipt, useWriteContract } from 'wagmi'
import { explainSwitchError, isPhantom } from '@/lib/wallet-help'
import { MainnetNote, TestnetNote } from '@/components/MainnetNote'
import { ConnectWallet } from './OpenInWallet'
import { encodeFunctionData, isAddress, parseAbi, parseEventLogs, zeroAddress } from 'viem'
import { ChevronDown, CircleCheck, Link2, Wallet } from 'lucide-react'
import { toast } from 'sonner'
import { SLOT_FACTORY_ABI } from '@/lib/abis'
import { type SupportedChainId, ARC_TESTNET_ID, USDC_ADDRESS, getFactoryAddress, networkName, shortAddr } from '@/lib/chains'
import { type StoredSlot, formatUsdc6, makePayRef, parseUsdc6 } from '@/lib/slot-logic'
import { buildTxExplorerUrl } from '@/onchain-facts'
import { Button, Card, Field, inputClass, inputStyle } from './ui'
import { SharePanel } from './ShareSheet'

const BLACKLIST_ABI = parseAbi(['function isBlacklisted(address) view returns (bool)'])

interface CreateRequestProps {
  chainId: SupportedChainId
  vault?: string | null
  onCreated: (request: StoredSlot) => void
}

const newSalt = () =>
  typeof crypto !== 'undefined' && 'randomUUID' in crypto
    ? crypto.randomUUID()
    : String(Math.random())

function percentToBps(input: string): number | null {
  if (input.trim() === '') return 0
  if (!/^\d+(\.\d{1,2})?$/.test(input.trim())) return null
  const bps = Math.round(parseFloat(input) * 100)
  return bps <= 1000 ? bps : null
}

// ── Live receipt preview ──────────────────────────────────────────────────────
function ReceiptPreview({ amount, label, networkFee }: { amount: string; label: string; networkFee?: bigint }) {
  const displayLabel = label.trim() || 'Payment request'
  const amountRaw = parseUsdc6(amount.trim())
  const displayAmount = amountRaw && amountRaw > 0n ? formatUsdc6(amountRaw) : '—'
  // Estimate only: the collector's network fee depends on gas at the time.
  const fee = amountRaw && amountRaw > 0n && networkFee !== undefined ? `~${formatUsdc6(networkFee)}` : '—'
  const receive =
    amountRaw && amountRaw > 0n
      ? formatUsdc6(networkFee !== undefined && amountRaw > networkFee ? amountRaw - networkFee : amountRaw)
      : '—'

  return (
    <div
      aria-label="Receipt preview"
      className="select-none rounded-[16px] overflow-hidden"
      style={{
        background: 'var(--surface)',
        border: '1px solid rgba(11,42,33,0.10)',
        boxShadow: '0 20px 40px -15px rgba(11,42,33,0.20)',
        transform: 'rotate(-0.5deg)',
      }}
    >
      {/* Torn top edge */}
      <div
        className="h-3 w-full"
        style={{
          background: 'var(--paper)',
          maskImage: 'radial-gradient(circle at 8px 100%, transparent 6px, white 7px)',
          maskSize: '16px 100%',
          WebkitMaskImage: 'radial-gradient(circle at 8px 100%, transparent 6px, white 7px)',
          WebkitMaskSize: '16px 100%',
        }}
      />
      <div className="px-5 pb-5">
        <p className="text-[11px] text-ink/80 mb-3">Draft receipt</p>
        <p
          className="text-[15px] font-semibold text-ink mb-4 break-words"
          data-testid="preview-label"
        >
          {displayLabel}
        </p>
        <div className="space-y-2 tabular text-sm border-t border-rule pt-3">
          <div className="flex justify-between items-baseline">
            <span className="text-ink/80">Invoice amount</span>
            <span className="font-semibold text-ink" data-testid="preview-amount">
              {displayAmount !== '—' ? `${displayAmount} USDC` : '—'}
            </span>
          </div>
          <div className="flex justify-between items-baseline">
            <span className="text-ink/80 text-xs">Network fee</span>
            <span className="text-ink/80 text-xs">{fee}</span>
          </div>
          <div
            className="flex justify-between items-baseline pt-2 border-t border-rule font-bold text-ink"
          >
            <span>You receive</span>
            <span data-testid="preview-receive">
              {receive !== '—' ? `about ${receive} USDC` : '—'}
            </span>
          </div>
          <p className="text-xs text-ink/80 mt-1 text-right">after network fees</p>
        </div>
      </div>
    </div>
  )
}

// ── Main component ────────────────────────────────────────────────────────────
export function CreateRequest({ chainId, vault, onCreated }: CreateRequestProps) {
  const { address: wallet, chainId: walletChain, connector } = useAccount()
  const { switchChainAsync, isPending: switching } = useSwitchChain()
  const [switchError, setSwitchError] = useState<string | null>(null)
  const switchNetwork = async () => {
    setSwitchError(null)
    try {
      await switchChainAsync({ chainId })
    } catch (e) {
      console.error('[ArcSlot] network switch failed', e)
      setSwitchError(explainSwitchError(e, { network: networkName(chainId), chainId, testnet: chainId === ARC_TESTNET_ID, phantom: isPhantom(connector) }))
    }
  }
  const factory = getFactoryAddress(chainId)

  const [amount, setAmount] = useState('')
  const [label, setLabel] = useState('')
  const [customPayout, setCustomPayout] = useState<string | null>(null)
  const [preferWallet, setPreferWallet] = useState(false)
  const [showAdvanced, setShowAdvanced] = useState(false)
  const [feePct, setFeePct] = useState('')
  const [feeTo, setFeeTo] = useState('')
  const [maxReward, setMaxReward] = useState('0.05')
  const [expiry, setExpiry] = useState<'none' | '1d' | '7d' | '30d'>('none')
  // Frozen when the expiry choice is made so the predict call and the
  // transaction commit to the same args blob.
  const [expiresAt, setExpiresAt] = useState(0n)
  const pickExpiry = (v: typeof expiry) => {
    setExpiry(v)
    const days = { none: 0, '1d': 1, '7d': 7, '30d': 30 }[v]
    setExpiresAt(days === 0 ? 0n : BigInt(Math.floor(Date.now() / 1000) + days * 86_400))
  }
  const [salt, setSalt] = useState(newSalt)

  const toVault = !!vault && !preferWallet && customPayout === null
  const payout = customPayout ?? (toVault ? vault : wallet) ?? ''
  const amountRaw = amount.trim() === '' ? undefined : parseUsdc6(amount)
  const amountInvalid = amountRaw === null || amountRaw === 0n
  const cleanLabel = label.trim() || 'Payment request'
  const labelTooLong = new TextEncoder().encode(cleanLabel).length > 80
  const payRef = makePayRef(cleanLabel, salt)
  const feeBps = percentToBps(feePct)
  const feeToInvalid = (feeBps ?? 0) > 0 && !isAddress(feeTo)
  const maxRewardRaw = parseUsdc6(maxReward)


  const { data: payoutBlacklisted } = useReadContract({
    address: USDC_ADDRESS,
    abi: BLACKLIST_ABI,
    functionName: 'isBlacklisted',
    args: isAddress(payout) ? [payout] : undefined,
    chainId,
    query: { enabled: isAddress(payout) },
  })
  const payoutInvalid = !isAddress(payout) || payoutBlacklisted === true

  const { data: factoryTip } = useReadContract({
    address: factory ?? undefined,
    abi: SLOT_FACTORY_ABI,
    functionName: 'tip',
    chainId,
    query: { enabled: !!factory },
  })
  const maxRewardInvalid =
    maxRewardRaw === null ||
    maxRewardRaw === 0n ||
    (typeof factoryTip === 'bigint' && maxRewardRaw < factoryTip)

  const { data: predicted } = useReadContract({
    address: factory ?? undefined,
    abi: SLOT_FACTORY_ABI,
    functionName: 'predictRequest',
    args: payoutInvalid || !wallet
      ? undefined
      : [
          wallet, payout, payRef, feeBps ?? 0,
          (feeBps ?? 0) > 0 && isAddress(feeTo) ? (feeTo) : zeroAddress,
          maxRewardRaw ?? 0n, amountRaw ?? 0n, cleanLabel, expiresAt,
        ],
    chainId,
    query: { enabled: !!factory && !payoutInvalid && !!wallet },
  })

  const { writeContract, data: txHash, isPending, error, reset } = useWriteContract()
  const { data: receipt, isLoading: confirming, isSuccess } = useWaitForTransactionReceipt({ hash: txHash, chainId })

  const submitted = useRef<StoredSlot | undefined>(undefined)
  const handledHash = useRef<string | undefined>(undefined)
  const [created, setCreated] = useState<StoredSlot | undefined>(undefined)

  useEffect(() => {
    if (!isSuccess || !txHash || handledHash.current === txHash || !submitted.current) return
    handledHash.current = txHash
    // The deployed slot comes from the factory's RequestCreated log — never
    // from the earlier predict call, which can go stale if the form changed.
    const created = receipt
      ? parseEventLogs({ abi: SLOT_FACTORY_ABI, logs: receipt.logs })
          .find((log) => log.address.toLowerCase() === factory?.toLowerCase() && log.eventName === 'RequestCreated')
      : undefined
    const slotAddr = (created?.args as { slot?: string } | undefined)?.slot
    if (!slotAddr) {
      toast.error('Link created but its address could not be read — check the transaction on the explorer.')
      return
    }
    const req = { ...submitted.current, address: slotAddr }
    setCreated(req)
    onCreated(req)
    toast.success('Payment link created')
  }, [isSuccess, txHash, onCreated, receipt, factory])

  const valid =
    !!factory &&
    !labelTooLong &&
    !payoutInvalid &&
    !amountInvalid &&
    feeBps !== null &&
    !feeToInvalid &&
    !maxRewardInvalid &&
    !!predicted

  // Live cost lines: what creating costs the merchant (gas), and what the
  // collector's network fee will be (210k gas at base fee + tip).
  const { data: gasPrice } = useGasPrice({ chainId })
  const { data: head } = useBlock({ chainId, watch: true })
  const createCall =
    valid && factory && wallet && feeBps !== null && maxRewardRaw !== null
      ? encodeFunctionData({
          abi: SLOT_FACTORY_ABI,
          functionName: 'createRequest',
          args: [
            payout, payRef, feeBps,
            feeBps > 0 ? (feeTo as `0x${string}`) : zeroAddress,
            maxRewardRaw, amountRaw ?? 0n, cleanLabel, expiresAt,
          ],
        })
      : undefined
  const { data: gasEstimate } = useEstimateGas({
    to: factory ?? undefined,
    account: wallet,
    data: createCall,
    chainId,
    query: { enabled: !!createCall },
  })
  const createCost =
    gasPrice !== undefined ? ((gasEstimate ?? 235_000n) * gasPrice) / 1_000_000_000_000n : undefined
  const baseFee = head?.baseFeePerGas ?? undefined
  // Collector sweep gas-equivalent measured on the Arc mainnet fork
  // (test_Fork_GasRefundCoversRealCost_WithFee: 330,450) rounded up ~5%.
  const COLLECT_GAS = 347_000n
  const networkFee =
    baseFee !== undefined && typeof factoryTip === 'bigint'
      ? (COLLECT_GAS * baseFee) / 1_000_000_000_000n + factoryTip
      : undefined

  const handleCreate = () => {
    if (!valid || !factory || feeBps === null || maxRewardRaw === null || !predicted) return
    submitted.current = {
      address: predicted,
      chainId,
      label: cleanLabel,
      amount: amountRaw ?? undefined,
      createdAt: Date.now(),
      onchain: true,
    }
    writeContract({
      address: factory,
      abi: SLOT_FACTORY_ABI,
      functionName: 'createRequest',
      args: [
        payout,
        payRef,
        feeBps,
        feeBps > 0 ? (feeTo as `0x${string}`) : zeroAddress,
        maxRewardRaw,
        amountRaw ?? 0n,
        cleanLabel,
        expiresAt,
      ],
      chainId,
    })
  }

  const startOver = () => {
    setCreated(undefined)
    setAmount('')
    setLabel('')
    setSalt(newSalt())
    submitted.current = undefined
    reset()
  }

  // ── Success: share step ────────────────────────────────────────────────────
  if (created) {
    return (
      <Card>
        <div className="flex items-center gap-2 mb-1 text-paid">
          <CircleCheck className="size-5" />
          <h2 className="heading-tight text-[22px] leading-tight">Payment link ready</h2>
        </div>
        <p className="text-sm mb-5 text-ink/80">
          Send this link or show the QR code.
          {created.amount ? (
            <>
              {' '}Your payer owes{' '}
              <b className="text-ink">{formatUsdc6(created.amount)} USDC</b>
            </>
          ) : null}
          {' '}for <b className="text-ink">{created.label}</b>.
        </p>
        <SharePanel
          target={{ chainId, slot: created.address, amount: created.amount, label: created.label, onchain: true }}
        />
        <Button variant="ghost" className="w-full mt-3" onClick={startOver}>
          Create another request
        </Button>
      </Card>
    )
  }

  const wrongChain = !!wallet && walletChain !== chainId

  return (
    <div className="space-y-4">
      {/* Form card */}
      <Card>
        <h2 className="heading-tight text-[22px] leading-tight text-ink mb-1">Create a payment link</h2>
        <p className="text-sm text-ink/80 mb-5">
          Give this invoice its own USDC address on {networkName(chainId)}. No payment memo needed.
        </p>
        <MainnetNote chainId={chainId} className="mb-5" />
        <TestnetNote chainId={chainId} className="mb-5" />

        {!factory && (
          <div
            className="rounded-[14px] p-4 mb-5 text-sm"
            style={{ background: 'rgba(154,91,0,0.08)', color: 'var(--amber)', border: '1px solid rgba(154,91,0,0.18)' }}
          >
            Payments are not live on {networkName(chainId)} yet. Switch to Arc Testnet at the top of the page.
          </div>
        )}

        {!wallet ? (
          <div
            className="rounded-[14px] p-5 text-center space-y-3"
            style={{ background: 'var(--paper)', border: '1px solid rgba(11,42,33,0.10)' }}
          >
            <Wallet className="size-6 mx-auto text-carbon" />
            <p className="text-sm text-ink/80">Connect the wallet you want to get paid in.</p>
            <ConnectWallet />
          </div>
        ) : (
          <div className="space-y-4">
            <Field
              id="cr-amount"
              label="Amount (USDC)"
              hint="Leave empty to let the payer choose."
              error={amountInvalid ? 'Enter an amount like 25 or 12.50' : undefined}
            >
              <div className="relative">
                <input
                  id="cr-amount"
                  inputMode="decimal"
                  placeholder="0.00"
                  value={amount}
                  onChange={(e) => setAmount(e.target.value.replace(',', '.'))}
                  className={`${inputClass} pr-16 tabular text-2xl font-semibold`}
                  style={inputStyle(amountInvalid)}
                />
                <span className="absolute right-3 top-1/2 -translate-y-1/2 text-sm font-semibold text-ink/80">
                  USDC
                </span>
              </div>
            </Field>

            <Field
              id="cr-label"
              label="Public reference"
              hint={<span id="reference-hint">Stored publicly on-chain. Use a random code. Keep names, emails and invoice details in your private records.</span>}
              error={labelTooLong ? 'Too long — keep it under 80 bytes' : undefined}
            >
              <div className="relative">
                <input
                  id="cr-label"
                  aria-describedby={labelTooLong ? undefined : 'reference-hint'}
                  maxLength={80}
                  placeholder="e.g. A7B2F9C3"
                  value={label}
                  onChange={(e) => setLabel(e.target.value)}
                  className={`${inputClass} pr-28`}
                  style={inputStyle(labelTooLong)}
                />
                <button
                  type="button"
                  className="absolute right-2 top-1/2 -translate-y-1/2 rounded-full bg-ink/5 px-3 py-2 text-xs font-semibold text-ink hover:bg-ink/10"
                  onClick={() => setLabel(crypto.getRandomValues(new Uint32Array(1))[0].toString(16).padStart(8, '0').toUpperCase())}
                >
                  Random code
                </button>
              </div>
            </Field>

            <Field id="cr-expiry" label="Expires">
              <select
                id="cr-expiry"
                value={expiry}
                onChange={(e) => pickExpiry(e.target.value as typeof expiry)}
                className={inputClass}
                style={inputStyle()}
              >
                <option value="none">Never</option>
                <option value="1d">In 1 day</option>
                <option value="7d">In 7 days</option>
                <option value="30d">In 30 days</option>
              </select>
            </Field>

            {/* Payout destination */}
            <div className="rounded-[14px] px-3 py-2.5" style={{ background: 'var(--paper)', border: '1px solid rgba(11,42,33,0.10)' }}>
              {customPayout === null ? (
                <div className="flex items-center justify-between gap-3">
                  <div className="min-w-0">
                    <p className="text-xs text-ink/80">Funds go to</p>
                    {toVault ? (
                      <p className="text-sm font-medium truncate text-ink">
                        Your quantum-safe vault{' '}
                        <span className="font-mono text-xs text-ink/80">{shortAddr(vault)}</span>
                      </p>
                    ) : (
                      <p className="text-sm font-medium truncate text-ink">
                        Your wallet{' '}
                        <span className="font-mono text-xs text-ink/80">{shortAddr(wallet)}</span>
                      </p>
                    )}
                  </div>
                  <div className="flex gap-3 shrink-0">
                    {vault && (
                      <button
                        type="button"
                        onClick={() => setPreferWallet((v) => !v)}
                        className="text-sm font-medium text-carbon hover:underline"
                      >
                        {toVault ? 'Use wallet' : 'Use vault'}
                      </button>
                    )}
                    <button
                      type="button"
                      onClick={() => setCustomPayout('')}
                      className="text-sm font-medium text-carbon hover:underline"
                    >
                      Change
                    </button>
                  </div>
                </div>
              ) : (
                <Field
                  id="cr-payout"
                  label="Payout address"
                  error={
                    customPayout && payoutInvalid
                      ? payoutBlacklisted === true
                        ? "This address can't receive USDC"
                        : 'Not a valid address'
                      : undefined
                  }
                >
                  <div className="flex gap-2">
                    <input
                      id="cr-payout"
                      placeholder="0x…"
                      spellCheck={false}
                      value={customPayout}
                      onChange={(e) => setCustomPayout(e.target.value.trim())}
                      className={`${inputClass} font-mono text-sm`}
                      style={inputStyle(!!customPayout && payoutInvalid)}
                    />
                    <button
                      type="button"
                      onClick={() => setCustomPayout(null)}
                      className="text-sm font-medium text-carbon px-2 shrink-0 hover:underline"
                    >
                      Mine
                    </button>
                  </div>
                </Field>
              )}
            </div>

            {/* Advanced toggle */}
            <button
              type="button"
              onClick={() => setShowAdvanced((v) => !v)}
              className="flex items-center gap-1 text-sm font-medium text-ink/80 hover:text-ink"
              aria-expanded={showAdvanced}
            >
              Advanced settings
              <ChevronDown
                className={`size-4 transition-transform ${showAdvanced ? 'rotate-180' : ''}`}
              />
            </button>

            {showAdvanced && (
              <div
                className="space-y-4 rounded-[14px] p-4"
                style={{ border: '1px dashed rgba(11,42,33,0.20)' }}
              >
                <Field
                  id="cr-fee"
                  label="Platform fee (%)"
                  hint="Optional cut for a platform or partner, up to 10%."
                  error={feeBps === null ? 'Use 0–10, e.g. 2.5' : undefined}
                >
                  <input
                    id="cr-fee"
                    inputMode="decimal"
                    placeholder="0"
                    value={feePct}
                    onChange={(e) => setFeePct(e.target.value)}
                    className={inputClass}
                    style={inputStyle(feeBps === null)}
                  />
                </Field>
                {(feeBps ?? 0) > 0 && (
                  <Field
                    id="cr-fee-to"
                    label="Fee goes to"
                    error={feeTo && feeToInvalid ? 'Not a valid address' : undefined}
                  >
                    <input
                      id="cr-fee-to"
                      placeholder="0x…"
                      spellCheck={false}
                      value={feeTo}
                      onChange={(e) => setFeeTo(e.target.value.trim())}
                      className={`${inputClass} font-mono text-sm`}
                      style={inputStyle(!!feeTo && feeToInvalid)}
                    />
                  </Field>
                )}
                <Field
                  id="cr-max-reward"
                  label="Max collector reward (USDC)"
                  hint="Caps the reward a collector can claim. Collect yourself to pay only network gas."
                  error={
                    maxRewardInvalid
                      ? `Must be at least ${typeof factoryTip === 'bigint' ? formatUsdc6(factoryTip) : '0.002'} USDC`
                      : undefined
                  }
                >
                  <input
                    id="cr-max-reward"
                    inputMode="decimal"
                    value={maxReward}
                    onChange={(e) => setMaxReward(e.target.value)}
                    className={inputClass}
                    style={inputStyle(maxRewardInvalid)}
                  />
                </Field>
              </div>
            )}

            {error && (
              <p
                className="rounded-[12px] p-3 text-sm"
                style={{ background: 'rgba(220,38,38,0.08)', color: 'var(--danger)' }}
              >
                {/rejected|denied/i.test(error.message)
                  ? 'You cancelled the transaction.'
                  : 'Could not create the link. Please try again.'}
              </p>
            )}

            {wrongChain ? (
              <div className="space-y-3">
                <Button className="w-full" loading={switching} onClick={() => { void switchNetwork() }}>
                  Switch to {networkName(chainId)}
                </Button>
                {switchError && (
                  <p role="alert" className="rounded-[12px] border border-serial/25 bg-[#FDF2F0] p-3 text-sm text-ink">{switchError}</p>
                )}
              </div>
            ) : (
              <Button
                className="w-full"
                disabled={!valid}
                loading={isPending || confirming}
                onClick={handleCreate}
              >
                {!(isPending || confirming) && <Link2 className="size-4" />}
                {isPending ? 'Confirm in your wallet…' : confirming ? 'Creating…' : 'Create payment link'}
              </Button>
            )}
            {createCost !== undefined && !wrongChain && (
              <p className="text-center text-xs text-ink/80">
                Creating this link: ~{formatUsdc6(createCost)} USDC from your wallet
              </p>
            )}

            {txHash && confirming && (
              <a
                href={buildTxExplorerUrl(chainId, txHash)}
                target="_blank"
                rel="noreferrer"
                className="block text-center text-xs text-carbon"
              >
                View on explorer
              </a>
            )}
          </div>
        )}
      </Card>

      {/* Live receipt preview — only when form is visible */}
      {!!wallet && !created && (
        <ReceiptPreview amount={amount} label={label} networkFee={networkFee} />
      )}
    </div>
  )
}
