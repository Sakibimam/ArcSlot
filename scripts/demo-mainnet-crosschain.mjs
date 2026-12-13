/* oxlint-disable typescript/no-unsafe-argument, typescript/no-unsafe-assignment, typescript/no-unsafe-call, typescript/no-unsafe-member-access, typescript/no-unsafe-return -- untyped Node demo harness */
// One real cross-chain payment through the LIVE app on MAINNET:
//   merchant (KEY_FILE) creates a USDC request on Arc mainnet -> payer (PAYER_KEY_FILE,
//   default same wallet) pays it from Base via CCTP + Circle's forwarder -> USDC lands
//   in the Slot on Arc. It does NOT collect; scripts/collector.ts does that.
// Refuses to run without MAINNET_DEMO=1. Keys are read from files, never printed or
// passed on a command line.
//   MAINNET_DEMO=1 KEY_FILE=../secrets/demo-merchant.json [PAYER_KEY_FILE=...]
//     [AMOUNT=0.2] [APP_URL=...] [SHOTS_DIR=...] node scripts/demo-mainnet-crosschain.mjs
// QUOTE_ONLY=1 stops after reading the quote (still creates the request on Arc).
import fs from 'node:fs'
import { chromium } from 'playwright'
import { createPublicClient, http, parseAbi } from 'viem'
import { arc, base } from 'viem/chains'
import { walletPage, connect } from './e2e-wallet.mjs'

if (process.env.MAINNET_DEMO !== '1') throw new Error('this moves real USDC on mainnet: set MAINNET_DEMO=1 to confirm')
const APP_URL = process.env.APP_URL ?? 'https://arc-slot-three.vercel.app/'
const SHOTS = process.env.SHOTS_DIR
const QUOTE_ONLY = process.env.QUOTE_ONLY === '1'
const AMOUNT = process.env.AMOUNT ?? '0.2'
const AMOUNT6 = BigInt(Math.round(Number(AMOUNT) * 1e6))
const AMOUNT_TEXT = Number(AMOUNT).toFixed(2).replace('.', '\\.')
const LABEL = `ArcSlot mainnet xc ${new Date().toISOString().slice(11, 19)}`
const USDC = '0x3600000000000000000000000000000000000000'
const erc20 = parseAbi(['function balanceOf(address) view returns (uint256)'])
const arcPub = createPublicClient({ chain: arc, transport: http('https://rpc.mainnet.arc.io') })

// The shim signs on Arc mainnet and Base mainnet; the payer switches via wallet_switchEthereumChain.
const MAINNET = {
  [arc.id]: { chain: arc, rpc: 'https://rpc.mainnet.arc.io' },
  [base.id]: { chain: base, rpc: 'https://mainnet.base.org' },
}
const opts = { chains: MAINNET, initialChain: arc.id }
const keyOf = (file) => JSON.parse(fs.readFileSync(file, 'utf8'))[0].private_key
const merchantKey = keyOf(process.env.KEY_FILE)
const payerKey = process.env.PAYER_KEY_FILE ? keyOf(process.env.PAYER_KEY_FILE) : merchantKey

const step = (m) => console.log(`\n▶ ${m}`)
const shot = async (page, n) => { if (SHOTS) await page.screenshot({ path: `${SHOTS}/xc-mainnet-${n}.png`, fullPage: true }) }

const browser = await chromium.launch()
try {
  const merchant = await walletPage(browser, merchantKey, 'merchant', {}, opts)
  const payer = await walletPage(browser, payerKey, 'payer', {}, opts)
  console.log('merchant', merchant.address, '\npayer   ', payer.address)

  step(`merchant creates a ${AMOUNT} USDC request on Arc mainnet`)
  await merchant.page.goto(`${APP_URL}#/app`)
  await connect(merchant.page)
  await merchant.page.getByRole('button', { name: /network: arc mainnet/i }).waitFor({ timeout: 20_000 })
  await merchant.page.getByRole('note').filter({ hasText: /real USDC/i }).waitFor({ timeout: 20_000 })
  await merchant.page.getByLabel(/^amount \(usdc\)$/i).first().fill(AMOUNT)
  await merchant.page.getByLabel(/public reference/i).fill(LABEL)
  await merchant.page.getByRole('button', { name: /create payment link/i }).click()
  await merchant.page.getByText(/payment link ready/i).waitFor({ timeout: 90_000 })
  const link = (await merchant.page.getByTestId('pay-link').textContent()).trim()
  if (!link.includes('/pay/5042/')) throw new Error(`expected a mainnet link, got ${link}`)
  const slot = link.match(/0x[0-9a-fA-F]{40}$/)[0]
  console.log('pay link', link)
  await shot(merchant.page, '1-link-ready')

  step('payer opens the link and reviews paying from Base')
  await payer.page.goto(link)
  await payer.page.getByRole('heading', { name: LABEL }).waitFor({ timeout: 30_000 })
  await connect(payer.page)
  await payer.page.getByRole('tab', { name: /another chain/i }).click()
  await payer.page.getByLabel(/pay from/i).selectOption('Base')
  await payer.page.getByRole('button', { name: /review payment/i }).click()
  await payer.page.getByText(new RegExp(`invoice receives exactly ${AMOUNT_TEXT} usdc`, 'i')).waitFor({ timeout: 90_000 })
  const debit = await payer.page.getByTestId('xc-debit').textContent()
  const fee = await payer.page.getByTestId('xc-fee').textContent()
  console.log(`quote: payer sends ${debit} on Base, fee ${fee}`)
  await shot(payer.page, '2-quote')

  if (QUOTE_ONLY) {
    console.log('\nQUOTE_ONLY: stopping before the payment. The request on Arc stays unpaid.')
  } else {
    step('payer pays from Base (approve + burn, then Circle forwards to Arc)')
    await payer.page.getByRole('button', { name: /from base/i }).click()
    await payer.page.getByText(/payment on its way/i).waitFor({ timeout: 900_000 })
    console.log('bridge reported success')
    await shot(payer.page, '3-sent')

    step('USDC lands in the Slot on Arc mainnet')
    const deadline = Date.now() + 600_000
    let bal = 0n
    while (Date.now() < deadline) {
      bal = await arcPub.readContract({ address: USDC, abi: erc20, functionName: 'balanceOf', args: [slot] })
      if (bal >= AMOUNT6) break
      await new Promise((r) => setTimeout(r, 5_000))
    }
    console.log('slot USDC balance on Arc', bal.toString())
    if (bal !== AMOUNT6) throw new Error(`expected exactly ${AMOUNT} USDC in the slot, got ${bal}`)
  }

  console.log('\nTRANSACTIONS')
  for (const s of merchant.sent) console.log(`merchant  https://explorer.arc.io/tx/${s.hash}`)
  for (const s of payer.sent) console.log(`payer     https://basescan.org/tx/${s.hash}${s.chainId !== base.id ? `  (chain ${s.chainId})` : ''}`)
  console.log(`slot      ${slot}`)
  console.log(QUOTE_ONLY ? '\nDONE  quote fetched, nothing sent' : '\nPASS  real cross-chain payment (Base -> Arc mainnet slot)')
} finally {
  await browser.close()
}
