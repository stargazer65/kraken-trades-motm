# Kraken Trades

A Money on the Move community tool.

A small command-line toolkit for placing orders on Kraken from a plain text
order file, with Claude Code doing the preparation and you doing the pressing
of the button. It handles one or two Kraken accounts.

Everything is **dry-run by default**. `--live` shows the full order list and
requires typing `CONFIRM`. Your API key needs order permissions to trade.
Withdrawals are built in but only work if you also turn on "Withdraw funds" for
your key on Kraken, and even then only to addresses you saved on Kraken.

New here? Start with [SETUP.md](SETUP.md). Open this folder in the Claude
desktop app's Code tab, paste one prompt, and Claude does most of the setup.
The only part you do by hand is creating the Kraken API key.

## How it fits together

| Piece | What it does |
|-------|--------------|
| `kraken.py` | The whole tool. One file. |
| `Kraken.ps1` | The same tool in PowerShell, for anyone who would rather not install Python. Same commands, files and log. See "PowerShell version" below. |
| `accounts.json` | Names your accounts (`main`, and optionally `second`) and says where their keys are: a 1Password item, or two `.env` variables. It never holds the keys. |
| 1Password | Where the shipped `accounts.json` expects your API keys: one item per account. See "Optional. Keep your keys in 1Password" in SETUP.md. |
| `.env` | The alternative to 1Password: your API keys in a file, created by you from `.env.example`. Never committed, never shared. |
| `orders/` | Order files you generate. Each one is a JSON list of orders for one account. |
| `orders/examples/` | Three sample order files so you can see the format. |
| `logs/trade_log.jsonl` | Append-only history of every live order, cancel, and withdrawal this tool has made. Created automatically. |
| `CLAUDE.md` | The rules Claude Code follows in this folder. Read it once. |

## Setup in short

### Python

```bash
pip3 install -r requirements.txt
cp .env.example .env     # only if you use .env instead of 1Password
chmod 600 .env
```

### PowerShell

`Kraken.ps1` needs PowerShell 7 (`pwsh`) and nothing else: no Python and no
extra modules. Windows PowerShell 5.1 should also work but has not been tested.

```powershell
# Windows, once: allow local scripts to run
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
# Only if the folder came from a downloaded ZIP
Unblock-File .\Kraken.ps1
# Only if you use .env instead of 1Password
Copy-Item .env.example .env
```

Full instructions, including how to create the Kraken key, are in
[SETUP.md](SETUP.md).

### How to read the examples

Every command below is shown twice, once for each script. They take the same
commands and options, read the same order files and `accounts.json`, and
write the same `logs/trade_log.jsonl`. Use whichever you prefer.

- **Python**: `python3 kraken.py COMMAND ...`
- **PowerShell**: `.\Kraken.ps1 COMMAND ...` in a Windows PowerShell window
  opened in this folder. On Mac or Linux, type `pwsh ./Kraken.ps1 COMMAND ...`
  instead.

A long command can be split over several lines. Python examples (bash) end a
line with `\`; PowerShell ends it with a backtick (`` ` ``). Options also
work PowerShell-style (`-Account main`). For help on any command, add
`--help`, for example `.\Kraken.ps1 place --help`.

## Everyday commands

The account name comes from `accounts.json`. The default file names it `main`.
`ticker` and `pair-info` are public and work without any key. Kraken names
LUNC as `LUNAUSD`, Bitcoin as `XBTUSD`.

### Show where each account's keys come from

Shows each account's key source and its 1Password references. It never reads the keys.

Python:

```bash
python3 kraken.py accounts
```

PowerShell:

```powershell
.\Kraken.ps1 accounts
```

### Balance

Python:

```bash
python3 kraken.py balance --account main
```

PowerShell:

```powershell
.\Kraken.ps1 balance --account main
```

### Ticker (current prices)

Python:

```bash
python3 kraken.py ticker XBTUSD SOLUSD LUNAUSD
```

PowerShell:

```powershell
.\Kraken.ps1 ticker XBTUSD SOLUSD LUNAUSD
```

### Pair info (minimums and decimal places)

Python:

```bash
python3 kraken.py pair-info SOLUSD
```

PowerShell:

```powershell
.\Kraken.ps1 pair-info SOLUSD
```

### Open orders

Python:

```bash
python3 kraken.py open-orders --account main
```

PowerShell:

```powershell
.\Kraken.ps1 open-orders --account main
```

### Closed orders

Python:

```bash
python3 kraken.py closed-orders --account main --count 10
```

PowerShell:

```powershell
.\Kraken.ps1 closed-orders --account main --count 10
```

### Trade history

Python:

```bash
python3 kraken.py trades --account main
```

PowerShell:

```powershell
.\Kraken.ps1 trades --account main
```

## Placing orders

Orders live in JSON files under `orders/` (all numbers are **strings**). Generate
one with `split`, or copy an example from `orders/examples/` and edit it.
The three steps are always: generate, dry-run, then live.

### 1. Generate a buy ladder

Buy 10 SOL across 5 resting limit orders from $95 down to $75.

Python:

```bash
python3 kraken.py split ladder --pair SOLUSD --side buy --total-volume 10 \
    --levels 5 --price-start 95 --price-end 75 --oflags post \
    --account main -o orders/2026-09-07_main_SOLUSD_buy-ladder.json
```

PowerShell:

```powershell
.\Kraken.ps1 split ladder --pair SOLUSD --side buy --total-volume 10 `
    --levels 5 --price-start 95 --price-end 75 --oflags post `
    --account main -o orders/2026-09-07_main_SOLUSD_buy-ladder.json
```

### 2. Dry-run

Local preflight plus Kraken's own `validate=true` check. Places nothing.

Python:

```bash
python3 kraken.py place orders/2026-09-07_main_SOLUSD_buy-ladder.json --account main
```

PowerShell:

```powershell
.\Kraken.ps1 place orders/2026-09-07_main_SOLUSD_buy-ladder.json --account main
```

### 3. Live

Only after the dry-run passes. Shows every order again and asks you to type `CONFIRM`.

Python:

```bash
python3 kraken.py place orders/2026-09-07_main_SOLUSD_buy-ladder.json --account main --live
```

PowerShell:

```powershell
.\Kraken.ps1 place orders/2026-09-07_main_SOLUSD_buy-ladder.json --account main --live
```

## Other generators

`split` never touches your account. It only reads public pair specs and writes
a file. The table it prints must end in `exact`. If it ever says `MISMATCH`,
stop and ask.

### Take-profit ladder

Sell 1,000,000 LUNC at three trigger prices, each with a limit 3% below its trigger.

Python:

```bash
python3 kraken.py split ladder --pair LUNAUSD --side sell \
    --ordertype take-profit-limit --total-volume 1000000 \
    --prices 0.0001,0.00015,0.0002 --limit-offset=-3% --trigger last \
    --account main -o orders/2026-09-07_main_LUNAUSD_take-profit-ladder.json
```

PowerShell:

```powershell
.\Kraken.ps1 split ladder --pair LUNAUSD --side sell `
    --ordertype take-profit-limit --total-volume 1000000 `
    --prices 0.0001,0.00015,0.0002 --limit-offset=-3% --trigger last `
    --account main -o orders/2026-09-07_main_LUNAUSD_take-profit-ladder.json
```

### Iceberg

One limit order that only shows part of its size on the book.

Python:

```bash
python3 kraken.py split iceberg --pair XBTUSD --side buy --price 75000 \
    --total-volume 0.5 --display 0.05 --oflags post \
    --account main -o orders/2026-09-07_main_XBTUSD_iceberg.json
```

PowerShell:

```powershell
.\Kraken.ps1 split iceberg --pair XBTUSD --side buy --price 75000 `
    --total-volume 0.5 --display 0.05 --oflags post `
    --account main -o orders/2026-09-07_main_XBTUSD_iceberg.json
```

### Chunks

Split one big limit order into N equal orders.

Python:

```bash
python3 kraken.py split chunk --pair XRPUSD --side buy --price 1.20 \
    --total-volume 1000 --chunks 4 \
    --account main -o orders/2026-09-07_main_XRPUSD_chunks.json
```

PowerShell:

```powershell
.\Kraken.ps1 split chunk --pair XRPUSD --side buy --price 1.20 `
    --total-volume 1000 --chunks 4 `
    --account main -o orders/2026-09-07_main_XRPUSD_chunks.json
```

## Cancelling

### Cancel one order

Shows the order and asks y/N.

Python:

```bash
python3 kraken.py cancel OABC12-XXXXX-YYYYYY --account main
```

PowerShell:

```powershell
.\Kraken.ps1 cancel OABC12-XXXXX-YYYYYY --account main
```

### Cancel all open orders

Lists every open order and asks you to type `CONFIRM`.

Python:

```bash
python3 kraken.py cancel-all --account main
```

PowerShell:

```powershell
.\Kraken.ps1 cancel-all --account main
```

## Withdrawals (optional)

The commands are always there. Whether they work is decided on Kraken: turn on
"Withdraw funds" for your API key and they work, leave it off and Kraken
refuses. The steps are in [SETUP.md](SETUP.md) under "Optional. Withdrawals".

Kraken only lets the API send funds to addresses you have already saved and
confirmed by email on Kraken's website. You refer to them by the name you gave
them there.

### Saved addresses

See your saved addresses and the names to use with `--to`.

Python:

```bash
python3 kraken.py withdraw-addresses --account main --asset XRP
```

PowerShell:

```powershell
.\Kraken.ps1 withdraw-addresses --account main --asset XRP
```

### Withdraw dry-run

Shows the full address, network, fee, the amount that arrives, and your available balance. Sends nothing.

Python:

```bash
python3 kraken.py withdraw XRP 100 --to "My Ledger XRP" --account main
```

PowerShell:

```powershell
.\Kraken.ps1 withdraw XRP 100 --to "My Ledger XRP" --account main
```

### Withdraw live

Asks you to type the last 6 characters of the destination address.

Python:

```bash
python3 kraken.py withdraw XRP 100 --to "My Ledger XRP" --account main --live
```

PowerShell:

```powershell
.\Kraken.ps1 withdraw XRP 100 --to "My Ledger XRP" --account main --live
```

### Withdrawal status

Recent withdrawals and their status.

Python:

```bash
python3 kraken.py withdraw-status --account main
```

PowerShell:

```powershell
.\Kraken.ps1 withdraw-status --account main
```

The amount includes Kraken's fee, so slightly less arrives. Each network has a
minimum withdrawal, and the dry-run tells you if you are under it.

## Safety design

- `--account` is required on every private command. There is no default account,
  so a command can never quietly hit the wrong one.
- Order files embed their target account. `place` refuses if it does not match
  `--account`.
- Dry-run means local checks (balance, minimums, decimal precision) **plus**
  Kraken's server-side `validate=true` for every single order.
- `--live` prints every order again and waits for you to type `CONFIRM`.
- Every live order, cancel, and withdrawal is appended to `logs/trade_log.jsonl`.
- Withdrawals only work if your key has Kraken's "Withdraw funds" permission.
  They only go to addresses saved and email-confirmed on Kraken's website, so
  even a stolen key could only send to your own saved list. `--live`
  makes you type the last 6 characters of the address. The live request also
  carries the address and the fee you were shown, so Kraken rejects it if
  either one changed.
- Unknown keys in an order file abort the run. A typo like `pricee` is never
  silently dropped on the way to Kraken.
- With 1Password, the keys are fetched for each command and only kept in
  memory. They never touch disk, the log, or the screen, and 1Password can
  ask you to unlock it first.
- Your `.env`, your `logs/`, and your own `orders/*.json` are all in
  `.gitignore`, so they stay on your machine even if you push this folder
  somewhere.

## PowerShell help

Every function inside `Kraken.ps1` has standard PowerShell help, written for
readers who don't know PowerShell.

```powershell
Get-Help .\Kraken.ps1 -Full           # overview of the whole script
. .\Kraken.ps1                        # load its functions (runs no command)
Get-Help Invoke-Place -Full            # help for one function
Get-ChildItem function: | Where-Object { $_.ScriptBlock.File -like '*Kraken.ps1' }   # list them all
```

## A note on trailing stops

Kraken's `trailing-stop-limit` has no activation price. It starts trailing
from the current market price the moment it is placed. For an exit set far
above the market that is functionally the same as "activate up there, then
trail", because the high-water mark will be near your target by the time
price gets there. The tradeoff is that a spike-and-reverse before your target
can trigger it early. Claude will point this out whenever it is relevant.

## Working with Claude Code

`CLAUDE.md` defines the workflow. Claude prepares order files and runs the
dry-run. **You** run every `--live` command yourself. Open Claude Code inside
this folder and talk to it in plain English:

> Check my balance on main, then set up a buy ladder for 10 SOL between $95
> and $75 in 5 levels, post-only.

Claude will generate the file, dry-run it, show you the output, and hand you
the `--live` command to run.

## License

MIT. See [LICENSE](LICENSE). The software is provided as is, with no warranty.
You are responsible for every order you place.

*This is not financial advice. Always take everything back to the Lord in prayer for personal confirmation.*
