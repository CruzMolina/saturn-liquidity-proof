# Optional Cloudflare Worker Cron & Risk Alerting

The GitHub Pages dashboard already refreshes directly from live Ethereum RPCs in every visitor's browser. This optional Cloudflare Worker supports two modes:

1. **`WORKER_MODE = "dispatch"` (default, `$0` Free Tier, 1 subrequest/run):** Reliably calls `workflow_dispatch` on `.github/workflows/snapshot.yml` on schedule, eliminating GitHub Actions free-tier cron drops while letting `snapshot.yml` handle ledger commits, Pages deploys, and webhook/Telegram risk alerts.
2. **`WORKER_MODE = "full"` (Workers Paid, 1,000 subrequests/run):** Runs `collectSnapshotCore()` directly inside the Worker, caches `/snapshot.json` in Cloudflare KV for `<50ms` edge first paint, and sends 6h-deduplicated push alerts whenever a real risk threshold trips:
   - `ORACLE_FROZEN` (`STRConPriceOracle` reverting)
   - `ORACLE_NEAR_TRIPWIRE` (spread `>= 70%` of `deviationLimitBps`)
   - `CURVE_SPOT_DISCOUNT_WIDE` (`sUSDat/USDC` Curve spot discount `> 150 bps`)
   - `BORROWER_LT_105_HF` (active STRC-exposed `sUSDat`/`PT-sUSDat` Morpho debt `< 1.05 HF`)
   - `PT_USDAT_BORROWER_LT_1015_HF` (active `1:1 PYUSDx` `PT-USDat` Morpho debt `< 1.015 HF`)
   - `LT_110_EXCEEDS_1TX_CLEAR` (STRC-exposed `< 1.10 HF` debt exceeding 1-tx Curve/Pendle clear)

## Quick Deploy

```bash
cd worker
npx wrangler kv namespace create SATURN_KV
# Paste the returned id into wrangler.toml and uncomment [[kv_namespaces]]

# Optional secrets (only set what you want enabled):
npx wrangler secret put ALERT_WEBHOOK_URL
npx wrangler secret put TELEGRAM_BOT_TOKEN
npx wrangler secret put TELEGRAM_CHAT_ID
npx wrangler secret put GITHUB_TOKEN   # fine-grained PAT with Actions:write on this repo

npx wrangler deploy
```

You can also point the GitHub Pages dashboard at your deployed Worker endpoint for instant first paint by setting `window.SATURN_SNAPSHOT_URL = "https://<your-worker>.workers.dev/snapshot.json"` in `public/index.html` (browser live RPC refresh still runs automatically on top).
