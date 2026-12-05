#!/usr/bin/env python3
"""
Kraken order-management CLI for one or two Kraken accounts.

Dry-run is always the default. --live requires typing CONFIRM.
See CLAUDE.md for the standard workflow and safety rules, and SETUP.md
for first-time setup.
"""

# =============================================================================
# READ THIS FIRST: how this script is organized (no Python knowledge needed)
# =============================================================================
#
# Lines starting with "#" are comments: notes for people, ignored by the
# computer. Text in triple quotes (""" ... """) right under a "def" line is
# also a note, describing what that function does.
#
# You run the script from a terminal, for example:
#     python3 kraken.py balance --account main
# The first word after kraken.py ("balance") is the COMMAND. Everything after
# it is an OPTION for that command.
#
# What happens when you run it:
#   1. The last line of this file calls main().
#   2. main() (in the "Argument parsing" section at the end) reads the command
#      and options you typed and hands them to the matching function whose
#      name starts with "cmd_". For example "balance" runs cmd_balance().
#   3. That cmd_ function does the work: asks Kraken for data, prints a
#      table, writes an order file, and so on.
#
# A "function" is a named list of steps. It starts with "def name(...):" and
# its steps are the indented lines under it. Names starting with "_" are
# small internal helpers that other functions use.
#
# Sections of this file, top to bottom:
#   Setup ................. libraries, file locations, allowed order fields
#   Accounts .............. fetches the API key for the --account you named,
#                           from 1Password or from the .env file
#   Market data helpers ... public lookups: pair rules (minimums, decimals), prices
#   Read-only commands .... balance, ticker, pair-info, open-orders,
#                           closed-orders, trades
#   Order-file checks ..... reads an orders/*.json file, rejects anything malformed
#   Preflight ............. local safety checks before anything goes to Kraken
#   place ................. dry-run (the default) or live order placement
#   split ................. builds order files (ladder / chunk / iceberg); never trades
#   Withdrawals ........... saved addresses, dry-run or live withdrawal, status
#   cancel / cancel-all ... cancels orders (always asks you to confirm first)
#   Argument parsing ...... defines every command and option, starts everything
#
# The safety model, all in one place:
#   * Every command that touches an account needs --account. There is no
#     default, so you can never act on the wrong account by forgetting it.
#   * "place" and "withdraw" are DRY-RUNS unless you add --live. A dry-run
#     checks everything and changes nothing.
#   * Even with --live, the script stops and asks you to type CONFIRM
#     (orders) or the last 6 characters of the address (withdrawals).
#   * Every real order, cancel and withdrawal is added as one line to
#     logs/trade_log.jsonl, a permanent record.
#   * Prices and volumes use Decimal (exact decimal math, like a calculator),
#     never floating point, so no amount is ever off by a tiny rounding error.
# =============================================================================

# --- Libraries this script uses ----------------------------------------------
# Built into Python:
#   argparse   reads the command and options you typed
#   json       reads and writes .json files (order files, accounts.json, log)
#   os         reads environment variables (where the API keys end up)
#   sys        lets the script stop early
#   datetime   timestamps, always in UTC
#   decimal    exact decimal arithmetic for prices and volumes
#   pathlib    file and folder paths
#   shutil     checks whether the 1Password "op" program is installed
#   subprocess runs the 1Password "op" program to fetch API keys
#   warnings   hides one harmless warning (see below)
import argparse
import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timezone
from decimal import Decimal, InvalidOperation, ROUND_DOWN, ROUND_HALF_EVEN
from pathlib import Path
import warnings

# macOS system Python links LibreSSL; urllib3 warns about it on every import.
# Harmless for HTTPS to Kraken, so keep it out of the output.
warnings.filterwarnings("ignore", message="urllib3 v2 only supports OpenSSL")

# Installed separately (listed in requirements.txt):
#   krakenex   talks to Kraken's API and signs private requests with your key
#   dotenv     loads the API keys from the .env file
import krakenex
from dotenv import load_dotenv

# --- File locations, all inside the folder this script lives in -------------
#   accounts.json            which accounts exist and where their keys are
#   logs/trade_log.jsonl     permanent record of every live action
SCRIPT_DIR = Path(__file__).resolve().parent
ACCOUNTS_FILE = SCRIPT_DIR / "accounts.json"
LOG_FILE = SCRIPT_DIR / "logs" / "trade_log.jsonl"

# Kraken AddOrder parameters we allow in order files. Anything else aborts —
# a typo like "pricee" must never be silently dropped on the way to the API.
#
# What each field means:
#   label        your own note for the order; never sent to Kraken
#   pair         the market, e.g. XBTUSD = Bitcoin priced in US dollars
#   type         "buy" or "sell"
#   ordertype    limit, market, stop-loss, ... (see ORDERTYPE_PRICES below)
#   price        the limit price, or the trigger price for stop and
#                take-profit types
#   price2       the limit price used once a "*-limit" trigger fires
#   volume       how much of the first asset, e.g. how many BTC for XBTUSD
#   displayvol   iceberg orders only: how much is visible in the order book
#   oflags       extra flags, e.g. "post" = post-only (rests on the book,
#                never fills instantly against an existing order)
#   trigger      which price fires a stop: "last" trade or "index"
#   timeinforce  how long the order lives, e.g. GTC = good 'til cancelled
#
# REQUIRED_ORDER_KEYS are the four fields every order must have.
ALLOWED_ORDER_KEYS = {
    "label", "pair", "type", "ordertype", "price", "price2",
    "volume", "displayvol", "oflags", "trigger", "timeinforce",
}
REQUIRED_ORDER_KEYS = {"pair", "type", "ordertype", "volume"}

# ordertype -> (price fields required, price fields forbidden)
#
# For each order type: which price fields it MUST have and which it must NOT
# have. A "limit" order needs a price and must not have price2. A "market"
# order takes no price at all because it fills at whatever the market price
# is. The "*-limit" types need both: price is the trigger, price2 the limit.
ORDERTYPE_PRICES = {
    "market":              (set(), {"price", "price2"}),
    "limit":               ({"price"}, {"price2"}),
    "stop-loss":           ({"price"}, {"price2"}),
    "take-profit":         ({"price"}, {"price2"}),
    "trailing-stop":       ({"price"}, {"price2"}),
    "stop-loss-limit":     ({"price", "price2"}, set()),
    "take-profit-limit":   ({"price", "price2"}, set()),
    "trailing-stop-limit": ({"price", "price2"}, set()),
}

# A price starting with one of these is RELATIVE (an offset from the market,
# e.g. "+5%" or "-100"), not a fixed price. Kraken checks those itself.
RELATIVE_PRICE_PREFIXES = ("+", "-", "#")

# Kraken returns at most 50 closed orders or trades per request, and each
# request uses up part of a rate limit. --count is capped so the paging stays
# well inside it.
MAX_HISTORY_COUNT = 200


# --- Small helpers used everywhere --------------------------------------------
#   _utc_now          the current time as text, e.g. 2026-12-05T14:03:00Z
#   _abort            prints "ABORTED: <reason>" and stops the whole script at
#                     once. Every safety check uses it, so a failed check can
#                     never fall through and carry on.
#   _assert_no_error  every Kraken reply carries an "error" list; if that list
#                     is not empty, abort with Kraken's message.
#   _to_decimal       turns text such as "0.25" into an exact number, or aborts
#                     with a clear message if it isn't one (or isn't > 0 when
#                     a positive number is required).
#   _decimal_places   how many decimal places a number really uses, ignoring
#                     trailing zeros: "100.50" -> 1, "0.0100" -> 2, "5" -> 0.
def _utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _abort(msg: str) -> None:
    print(f"\nABORTED: {msg}")
    sys.exit(1)


def _assert_no_error(resp: dict, endpoint: str) -> None:
    if resp.get("error"):
        _abort(f"Kraken {endpoint} returned error: {resp['error']}")


def _to_decimal(value, what: str, positive: bool = False) -> Decimal:
    try:
        number = Decimal(str(value).strip())
    except InvalidOperation:
        _abort(f"{what} '{value}' is not a number")
    if not number.is_finite():
        _abort(f"{what} '{value}' is not a number")
    if positive and number <= 0:
        _abort(f"{what} must be greater than zero (got '{value}')")
    return number


def _decimal_places(value) -> int:
    exponent = Decimal(str(value).strip()).normalize().as_tuple().exponent
    return max(0, -exponent)


# Used by argparse for whole-number options. Turns typos and out-of-range
# values into a normal usage error instead of a crash.
def _int_between(low: int, high: int = None):
    def parse(text: str) -> int:
        try:
            n = int(text)
        except ValueError:
            raise argparse.ArgumentTypeError(f"'{text}' is not a whole number")
        if n < low or (high is not None and n > high):
            limit = f"between {low} and {high}" if high is not None else f"at least {low}"
            raise argparse.ArgumentTypeError(f"must be {limit} (got {n})")
        return n
    return parse


# ---------------------------------------------------------------------------
# Accounts
# ---------------------------------------------------------------------------
# How an account is chosen:
#   accounts.json maps a short name ("main", "second") to WHERE that
#   account's two Kraken keys (API Key and Private Key) are stored. It never
#   holds the keys themselves. Each account uses one of two places:
#
#   1. 1Password (an account with a "1password" block):
#        "main": {
#          "description": "Primary Kraken account",
#          "1password": {
#            "vault": "Crypto",             <- the vault the item is in
#            "item": "Kraken main",         <- the item's name, or its ID
#            "key_field": "api_key",        <- optional, this is the default
#            "secret_field": "private_key", <- optional, this is the default
#            "account": "my.1password.com"  <- optional, only if you are
#          }                                   signed in to several
#        }                                     1Password accounts
#      The script asks the 1Password program "op" for the two fields. If
#      1Password is locked, it asks you to unlock it (Touch ID or password)
#      first. The keys are used for the connection and never printed,
#      logged or saved anywhere.
#
#   2. The .env file (an account with "key_env" and "secret_env"):
#        "second": { "key_env": "KRAKEN_API_KEY_2",
#                    "secret_env": "KRAKEN_API_SECRET_2", ... }
#      Those are the NAMES of two lines in .env; the keys sit in .env.
#
#   get_api() takes the name you gave with --account, fetches its two keys
#   from the right place and builds a signed connection to Kraken. If
#   anything is missing, it aborts rather than guess which account you meant.

# Defaults for the 1Password field names, and how long to wait for 1Password
# (it may be waiting for you to approve an unlock prompt).
OP_DEFAULT_KEY_FIELD = "api_key"
OP_DEFAULT_SECRET_FIELD = "private_key"
OP_TIMEOUT_SECONDS = 120


# Read accounts.json and return its list of accounts.
def load_accounts() -> dict:
    if not ACCOUNTS_FILE.exists():
        _abort(f"accounts.json not found at {ACCOUNTS_FILE}")
    with open(ACCOUNTS_FILE) as f:
        return json.load(f)["accounts"]


def get_api(account_name: str) -> krakenex.API:
    """Build an authenticated API client for a named account. Prints a banner
    so it is always visible which account a private call is about to touch."""
    accounts = load_accounts()
    if account_name not in accounts:
        _abort(
            f"Unknown account '{account_name}'. "
            f"Valid accounts: {', '.join(sorted(accounts))}"
        )
    acct = accounts[account_name]
    # The banner comes first, so if 1Password asks to be unlocked you can
    # already see which account it is for.
    print(f"Account: {account_name} — {acct.get('description', '')}\n")
    key, secret = load_credentials(account_name, acct)
    return krakenex.API(key=key, secret=secret)


# Fetch an account's two Kraken keys from wherever accounts.json says they
# are: 1Password if the account has a "1password" block, otherwise .env.
def load_credentials(account_name: str, acct: dict) -> tuple:
    if "1password" in acct:
        key_ref, secret_ref, op_account = _onepassword_refs(account_name, acct)
        key = _read_from_1password(key_ref, op_account, account_name)
        secret = _read_from_1password(secret_ref, op_account, account_name)
        return key, secret
    if "key_env" in acct and "secret_env" in acct:
        load_dotenv(SCRIPT_DIR / ".env")
        key = os.environ.get(acct["key_env"])
        secret = os.environ.get(acct["secret_env"])
        if not key or not secret:
            _abort(
                f"Account '{account_name}' needs {acct['key_env']} and "
                f"{acct['secret_env']} set in .env"
            )
        return key, secret
    _abort(f"Account '{account_name}' in accounts.json needs either a "
           f"\"1password\" block or \"key_env\" and \"secret_env\". "
           f"See SETUP.md")


# Build the two 1Password addresses ("secret references") for an account
# from its accounts.json entry. A reference looks like
#     op://<vault>/<item>/<field>     e.g. op://Crypto/Kraken main/api_key
# It only says WHERE a secret is; it is not a secret itself.
def _onepassword_refs(account_name: str, acct: dict) -> tuple:
    op = acct["1password"]
    if not isinstance(op, dict) or not op.get("vault") or not op.get("item"):
        _abort(f"Account '{account_name}': the \"1password\" block in "
               f"accounts.json needs at least \"vault\" and \"item\"")
    for part in ("vault", "item"):
        if "/" in op[part]:
            _abort(f"Account '{account_name}': 1Password {part} name "
                   f"'{op[part]}' contains '/'. Rename it in 1Password, or "
                   f"put its ID in accounts.json instead of its name")
    base = f"op://{op['vault']}/{op['item']}"
    key_field = op.get("key_field", OP_DEFAULT_KEY_FIELD)
    secret_field = op.get("secret_field", OP_DEFAULT_SECRET_FIELD)
    return f"{base}/{key_field}", f"{base}/{secret_field}", op.get("account")


# Ask the 1Password program "op" for one secret. Only the program's normal
# output (the secret) is captured, and it goes straight back to the caller:
# never printed. 1Password's own messages (unlock prompts, errors) still
# appear on screen, and contain no secrets.
def _read_from_1password(ref: str, op_account, account_name: str) -> str:
    command = ["op", "read", ref]
    if op_account:
        command += ["--account", op_account]
    try:
        result = subprocess.run(command, stdout=subprocess.PIPE, text=True,
                                timeout=OP_TIMEOUT_SECONDS)
    except FileNotFoundError:
        _abort("The 1Password command-line tool (op) is not installed. See "
               "'Optional. Keep your keys in 1Password' in SETUP.md")
    except subprocess.TimeoutExpired:
        _abort(f"1Password did not answer within {OP_TIMEOUT_SECONDS} "
               f"seconds. Unlock 1Password and approve its prompt, then try again")
    if result.returncode != 0:
        _abort(f"1Password could not read {ref} for account '{account_name}' "
               f"(its reason is shown above). Check that 1Password is "
               f"unlocked, that 'Integrate with 1Password CLI' is on in its "
               f"Developer settings, and that the vault, item and field "
               f"names in accounts.json match 1Password exactly")
    value = result.stdout.strip()
    if not value:
        _abort(f"1Password returned an empty value for {ref}. Paste the key "
               f"into that field in 1Password")
    return value


# accounts: lists every account in accounts.json and where its keys come
# from. It never reads or shows the keys themselves.
def cmd_accounts(args) -> None:
    accounts = load_accounts()
    op_installed = shutil.which("op") is not None
    for name in sorted(accounts):
        acct = accounts[name]
        print(f"{name}  —  {acct.get('description', '')}")
        if "1password" in acct:
            key_ref, secret_ref, op_account = _onepassword_refs(name, acct)
            print(f"    Keys from : 1Password"
                  + (f" (account {op_account})" if op_account else ""))
            print(f"    API Key   : {key_ref}")
            print(f"    Private   : {secret_ref}")
            if not op_installed:
                print("    WARNING   : the 1Password CLI (op) is not installed")
        elif "key_env" in acct and "secret_env" in acct:
            load_dotenv(SCRIPT_DIR / ".env")
            filled = all(os.environ.get(acct[k]) for k in ("key_env", "secret_env"))
            print(f"    Keys from : .env ({acct['key_env']}, {acct['secret_env']})"
                  f" — {'set' if filled else 'NOT set'}")
        else:
            print("    Keys from : NOT CONFIGURED")
        print()
    print("To test an account, run: python3 kraken.py balance --account NAME")


# A connection with no key at all. Enough for public data such as prices and
# pair rules, and it cannot touch any account.
def get_public_api() -> krakenex.API:
    return krakenex.API()


# ---------------------------------------------------------------------------
# Market data helpers
# ---------------------------------------------------------------------------
# Kraken publishes rules for every market ("pair"):
#   ordermin       the smallest order size allowed
#   lot_decimals   how many decimal places a volume may have
#   pair_decimals  how many decimal places a price may have
#   base / quote   the two assets, e.g. XBTUSD has base XXBT and quote ZUSD
# fetch_pair_info() gets those rules. Kraken sometimes answers under a
# different name than the one asked for (ask XBTUSD, get XXBTZUSD back), so
# the loop matches each answer back to the name you used.

def fetch_pair_info(api: krakenex.API, pairs: list) -> dict:
    """Return {requested_pair: pair_info_dict}. Kraken may respond under
    normalized keys, so match results back to requests via altname/wsname."""
    resp = api.query_public("AssetPairs", {"pair": ",".join(pairs)})
    _assert_no_error(resp, "AssetPairs")
    results = list(resp["result"].values())
    out = {}
    for req in pairs:
        match = None
        for info in results:
            names = {info.get("altname", ""), info.get("wsname", "").replace("/", "")}
            if req in names:
                match = info
                break
        if match is None and len(pairs) == 1 and len(results) == 1:
            match = results[0]
        if match is None:
            _abort(f"Pair '{req}' not found in AssetPairs response")
        out[req] = match
    return out


# The price of the most recent trade on a pair. In Kraken's ticker reply,
# field "c" holds [last price, last volume]; [0] picks the price.
def fetch_last_price(api: krakenex.API, pair: str) -> Decimal:
    resp = api.query_public("Ticker", {"pair": pair})
    _assert_no_error(resp, "Ticker")
    ticker = next(iter(resp["result"].values()))
    return Decimal(ticker["c"][0])


# ---------------------------------------------------------------------------
# Read-only commands
# ---------------------------------------------------------------------------
# These commands only LOOK. None of them can place, change or cancel
# anything. Each follows the same pattern: connect, ask Kraken, print a table.
# "args" is everything you typed on the command line, e.g. args.account.

# balance: every non-zero balance on the account, sorted by asset code.
def cmd_balance(args) -> None:
    api = get_api(args.account)
    resp = api.query_private("Balance")
    _assert_no_error(resp, "Balance")
    balances = {k: Decimal(v) for k, v in resp["result"].items()}
    nonzero = {k: v for k, v in balances.items() if v != 0}
    if not nonzero:
        print("No non-zero balances.")
        return
    print(f"{'Asset':<12} {'Balance':>24}")
    print("-" * 38)
    for asset in sorted(nonzero):
        print(f"{asset:<12} {nonzero[asset]:>24,f}")


# ticker: public, no account needed. For each pair: the last trade price,
# best bid (highest price a buyer is offering), best ask (lowest price a
# seller is asking), and the last 24 hours' low, high and volume.
def cmd_ticker(args) -> None:
    api = get_public_api()
    for pair in args.pairs:
        resp = api.query_public("Ticker", {"pair": pair})
        if resp.get("error"):
            print(f"{pair:<12} ERROR: {resp['error']}")
            continue
        t = next(iter(resp["result"].values()))
        print(
            f"{pair:<12} last={t['c'][0]}  bid={t['b'][0]}  ask={t['a'][0]}  "
            f"24h: low={t['l'][1]} high={t['h'][1]} vol={t['v'][1]}"
        )


# pair-info: public. Shows one market's rules (minimum size, allowed decimals)
# so orders can be built to fit them.
def cmd_pair_info(args) -> None:
    api = get_public_api()
    info = fetch_pair_info(api, [args.pair])[args.pair]
    print(f"Pair            : {args.pair} ({info.get('wsname', '')})")
    print(f"Base / Quote    : {info.get('base')} / {info.get('quote')}")
    print(f"Min order size  : {info.get('ordermin')}")
    print(f"Min order cost  : {info.get('costmin', 'n/a')}")
    print(f"Lot decimals    : {info.get('lot_decimals')}  (volume precision)")
    print(f"Pair decimals   : {info.get('pair_decimals')}  (price precision)")
    print(f"Order types     : {', '.join(sorted(ORDERTYPE_PRICES))}")


# Shared table printer used by open-orders, closed-orders and cancel.
# One row per order: ID, pair, buy/sell, order type, price, size, how much
# has filled so far, and status.
def _print_order_rows(orders: dict) -> None:
    if not orders:
        print("(none)")
        return
    print(f"{'TxID':<22} {'Pair':<10} {'Type':<5} {'Ordertype':<20} "
          f"{'Price':>14} {'Volume':>18} {'Filled':>18} {'Status':<8}")
    print("-" * 122)
    for txid, o in orders.items():
        d = o.get("descr", {})
        print(
            f"{txid:<22} {d.get('pair', ''):<10} {d.get('type', ''):<5} "
            f"{d.get('ordertype', ''):<20} {d.get('price', ''):>14} "
            f"{o.get('vol', ''):>18} {o.get('vol_exec', ''):>18} "
            f"{o.get('status', 'open'):<8}"
        )


# open-orders: orders currently resting on the book, waiting to fill.
def cmd_open_orders(args) -> None:
    api = get_api(args.account)
    resp = api.query_private("OpenOrders")
    _assert_no_error(resp, "OpenOrders")
    orders = resp["result"].get("open", {})
    print(f"Open orders: {len(orders)}\n")
    _print_order_rows(orders)


# Kraken hands back history 50 entries at a time, newest first. This asks
# page by page ("ofs" = how many to skip) until it has `count` entries or
# Kraken has no more, then returns them newest first.
def _fetch_recent(api: krakenex.API, endpoint: str, key: str,
                  time_field: str, count: int) -> list:
    items = {}
    while len(items) < count:
        resp = api.query_private(endpoint, {"ofs": str(len(items))})
        _assert_no_error(resp, endpoint)
        page = resp["result"].get(key, {})
        new = {k: v for k, v in page.items() if k not in items}
        if not new:
            break
        items.update(new)
        if len(items) >= int(resp["result"].get("count", 0)):
            break
    rows = sorted(items.items(), key=lambda kv: kv[1].get(time_field, 0), reverse=True)
    return rows[:count]


# closed-orders: filled, cancelled or expired orders, newest first, cut to
# --count (default 20, at most 200).
def cmd_closed_orders(args) -> None:
    api = get_api(args.account)
    items = _fetch_recent(api, "ClosedOrders", "closed", "closetm", args.count)
    print(f"Closed orders (most recent {len(items)}):\n")
    _print_order_rows(dict(items))


# trades: individual fills (one order can fill in several pieces), newest
# first, with price, size, total cost and the fee Kraken charged.
def cmd_trades(args) -> None:
    api = get_api(args.account)
    items = _fetch_recent(api, "TradesHistory", "trades", "time", args.count)
    print(f"Recent fills (most recent {len(items)}):\n")
    if not items:
        print("(none)")
        return
    print(f"{'Time (UTC)':<20} {'Pair':<10} {'Type':<5} {'Price':>14} "
          f"{'Volume':>18} {'Cost':>14} {'Fee':>10}")
    print("-" * 98)
    for _, t in items:
        ts = datetime.fromtimestamp(t["time"], tz=timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        print(
            f"{ts:<20} {t.get('pair', ''):<10} {t.get('type', ''):<5} "
            f"{t.get('price', ''):>14} {t.get('vol', ''):>18} "
            f"{t.get('cost', ''):>14} {t.get('fee', ''):>10}"
        )


# ---------------------------------------------------------------------------
# Order-file loading and validation
# ---------------------------------------------------------------------------
# An order file (orders/*.json) looks like this:
#   {
#     "account": "main",
#     "description": "what this batch is for",
#     "orders": [
#       { "label": "L1", "pair": "XBTUSD", "type": "buy",
#         "ordertype": "limit", "price": "60000", "volume": "0.01" },
#       ...
#     ]
#   }
# load_order_file() checks it in this order and aborts at the first problem.
# Nothing in this section talks to Kraken.

def load_order_file(path: str, account: str) -> dict:
    # Check 1: the file exists and is valid JSON.
    p = Path(path)
    if not p.exists():
        _abort(f"Order file not found: {path}")
    with open(p) as f:
        try:
            doc = json.load(f)
        except json.JSONDecodeError as e:
            _abort(f"Order file is not valid JSON: {e}")
    if not isinstance(doc, dict):
        _abort("Order file must be a JSON object with 'account' and 'orders'")

    # Check 2: the file's "account" must match the --account you typed. This
    # stops a file made for one account from being placed on the other.
    if doc.get("account") != account:
        _abort(
            f"Account mismatch: order file says account "
            f"'{doc.get('account')}' but --account is '{account}'. "
            f"Both must agree before anything is sent."
        )
    # Check 3: there is a non-empty list of orders.
    orders = doc.get("orders")
    if not isinstance(orders, list) or not orders:
        _abort("Order file has no 'orders' list")

    # Check 4: each order, one at a time (i counts 1, 2, 3, ...).
    for i, order in enumerate(orders, 1):
        if not isinstance(order, dict):
            _abort(f"order {i}: must be a JSON object {{ ... }}")
        label = order.get("label", f"order {i}")
        # 4a. No unknown fields (catches typos such as "pricee").
        unknown = set(order) - ALLOWED_ORDER_KEYS
        if unknown:
            _abort(f"{label}: unknown key(s) {sorted(unknown)} — "
                   f"allowed: {sorted(ALLOWED_ORDER_KEYS)}")
        # 4b. All required fields are present.
        missing = REQUIRED_ORDER_KEYS - set(order)
        if missing:
            _abort(f"{label}: missing required key(s) {sorted(missing)}")
        # 4c. Every value is quoted text, e.g. "0.01" not 0.01. Unquoted
        #     numbers can be silently rounded; quoted text is sent as written.
        for k, v in order.items():
            if not isinstance(v, str):
                _abort(f"{label}: value for '{k}' must be a quoted string "
                       f"(got {type(v).__name__}) — numbers as strings, always")
        # 4d. Side is buy or sell, and the order type is one we support.
        if order["type"] not in ("buy", "sell"):
            _abort(f"{label}: type must be 'buy' or 'sell'")
        ot = order["ordertype"]
        if ot not in ORDERTYPE_PRICES:
            _abort(f"{label}: unsupported ordertype '{ot}'. "
                   f"Supported: {', '.join(sorted(ORDERTYPE_PRICES))}")
        # 4e. The order type has exactly the price fields it needs
        #     (see ORDERTYPE_PRICES near the top of the file).
        required, forbidden = ORDERTYPE_PRICES[ot]
        for field in required:
            if field not in order:
                _abort(f"{label}: ordertype '{ot}' requires '{field}'")
        for field in forbidden:
            if field in order:
                _abort(f"{label}: ordertype '{ot}' must not have '{field}'")
        # 4f. Numbers really are numbers. Volume (and displayvol) must be
        #     above zero, and so must any fixed price. Relative prices such
        #     as "+5%" are left for Kraken's own check during the dry-run.
        _to_decimal(order["volume"], f"{label}: volume", positive=True)
        if "displayvol" in order:
            _to_decimal(order["displayvol"], f"{label}: displayvol", positive=True)
        for field in ("price", "price2"):
            if field in order and not order[field].startswith(RELATIVE_PRICE_PREFIXES):
                _to_decimal(order[field], f"{label}: {field}", positive=True)
        # 4g. A trailing stop's price is how far the stop trails the market,
        #     written with a leading "+", e.g. "+5%" or "+150". A bare
        #     number would be read as a fixed price, which Kraken rejects.
        if ot.startswith("trailing-stop") and not order["price"].startswith("+"):
            _abort(f"{label}: '{ot}' price must be an offset starting with '+', "
                   f"e.g. \"+5%\" (got \"{order['price']}\")")
    return doc


# The exact fields sent to Kraken: the order minus our private "label".
def _build_api_params(order: dict) -> dict:
    return {k: v for k, v in order.items() if k != "label"}


# ---------------------------------------------------------------------------
# Preflight: local checks before anything is sent to Kraken
# ---------------------------------------------------------------------------
# run_preflight() runs before BOTH a dry-run and a live run, in four steps:
#   [1/4] fetch each pair's rules (minimum size, allowed decimals)
#   [2/4] fetch each pair's current price
#   [3/4] check balances. Sells MUST be covered or the script aborts. Buys
#         only print a warning if they look short, because their cost is an
#         estimate (a market order's final price isn't known in advance).
#   [4/4] check every order's volume and prices against the pair's rules
# Any failure aborts before a single order reaches Kraken.

def run_preflight(api: krakenex.API, doc: dict) -> None:
    orders = doc["orders"]
    pairs = sorted({o["pair"] for o in orders})

    print("=" * 60)
    print("PRE-FLIGHT CHECKS")
    print("=" * 60)

    print(f"\n[1/4] Fetching pair specifications for {', '.join(pairs)}...")
    pair_info = fetch_pair_info(api, pairs)
    for pair in pairs:
        info = pair_info[pair]
        print(f"      {pair}: min={info.get('ordermin')}  "
              f"lot_decimals={info.get('lot_decimals')}  "
              f"pair_decimals={info.get('pair_decimals')}")

    print("\n[2/4] Fetching current prices...")
    prices = {}
    for pair in pairs:
        prices[pair] = fetch_last_price(api, pair)
        print(f"      {pair}: last = {prices[pair]}")

    print("\n[3/4] Checking balances...")
    # BalanceEx, not Balance: funds reserved by open orders (hold_trade) are
    # not spendable, and Kraken rejects new orders against them.
    resp = api.query_private("BalanceEx")
    _assert_no_error(resp, "BalanceEx")
    balances = {k: Decimal(v["balance"]) - Decimal(v.get("hold_trade", "0"))
                for k, v in resp["result"].items()}

    # Add up what the whole batch needs, per asset:
    #   a sell of XBTUSD needs BTC (the base asset): add up the volumes.
    #   a buy of XBTUSD needs USD (the quote asset): add up price x volume.
    # For a buy with no fixed price (a market order, or a relative price
    # starting with + or -), the current price stands in as the estimate.
    sell_needed = {}   # base asset -> volume required
    buy_cost = {}      # quote asset -> estimated cost
    for o in orders:
        info = pair_info[o["pair"]]
        if o["type"] == "sell":
            base = info["base"]
            sell_needed[base] = sell_needed.get(base, Decimal(0)) + Decimal(o["volume"])
        else:
            quote = info["quote"]
            price_str = o.get("price", "")
            price = Decimal(price_str) if price_str and not price_str.startswith(RELATIVE_PRICE_PREFIXES) \
                else prices[o["pair"]]
            buy_cost[quote] = buy_cost.get(quote, Decimal(0)) + price * Decimal(o["volume"])

    # Compare needs with what is available: abort on a short sell, warn on a
    # possibly short buy.
    for asset, needed in sell_needed.items():
        have = balances.get(asset, Decimal(0))
        if have < needed:
            _abort(f"Insufficient {asset} to sell. "
                   f"Required: {needed:,f}, Available: {have:,f}")
        print(f"      ✓ {asset}: selling {needed:,f} of {have:,f} available")
    for asset, cost in buy_cost.items():
        have = balances.get(asset, Decimal(0))
        flag = "✓" if have >= cost else "⚠"
        print(f"      {flag} {asset}: buys cost ≈ {cost:,.2f}, available {have:,.2f}"
              + ("" if have >= cost else "  (WARNING: may be insufficient)"))

    print("\n[4/4] Validating order precision and minimums...")
    for order in orders:
        label = order.get("label", order["pair"])
        info = pair_info[order["pair"]]
        order_min = Decimal(str(info.get("ordermin", "0")))
        lot_decimals = int(info.get("lot_decimals", 8))
        pair_decimals = int(info.get("pair_decimals", 8))

        # Volume: at least the pair minimum, and no more decimal places than
        # the pair allows (trailing zeros don't count).
        vol = Decimal(order["volume"])
        if vol < order_min:
            _abort(f"{label}: volume {vol} is below minimum {order_min}")
        used = _decimal_places(order["volume"])
        if used > lot_decimals:
            _abort(f"{label}: volume has {used} decimal places "
                   f"but pair allows {lot_decimals}")
        # Iceberg visible size: at least the minimum, at most the full volume.
        dv = order.get("displayvol")
        if dv is not None:
            dvol = Decimal(dv)
            if dvol < order_min:
                _abort(f"{label}: displayvol {dvol} is below minimum {order_min}")
            if dvol > vol:
                _abort(f"{label}: displayvol {dvol} exceeds volume {vol}")
        # Fixed prices: no more decimal places than the pair allows (trailing
        # zeros don't count). Relative prices (trailing-stop offsets like
        # "+18.0%") skip this check; Kraken validates those server-side.
        # load_order_file() already made sure fixed prices are numbers.
        for price_field in ("price", "price2"):
            p = order.get(price_field, "")
            if p and not p.startswith(RELATIVE_PRICE_PREFIXES):
                used = _decimal_places(p)
                if used > pair_decimals:
                    _abort(f"{label}: {price_field}={p} has {used} decimal "
                           f"places but pair allows {pair_decimals}")
        print(f"      ✓ {label}")

    print("\nPre-flight PASSED.\n")


# ---------------------------------------------------------------------------
# place — dry-run and live
# ---------------------------------------------------------------------------
# What "python3 kraken.py place FILE --account X" does (see cmd_place below):
#   1. Connect to the account, then load and check the order file.
#   2. Run the preflight checks.
#   3a. WITHOUT --live (a dry-run): show the orders, then ask Kraken to check
#       each one with validate=true. Kraken inspects the order and places
#       nothing. Finally, print the --live command to use next.
#   3b. WITH --live: show the orders, wait for you to type CONFIRM, then send
#       them one at a time, logging each. Stop at the first failure.

# Print every order with exactly the fields that will be sent to Kraken.
def show_orders(doc: dict, heading: str) -> None:
    print("=" * 60)
    print(heading)
    print("=" * 60)
    for i, order in enumerate(doc["orders"], 1):
        print(f"\n  [{i}] {order.get('label', '(no label)')}")
        for k, v in _build_api_params(order).items():
            print(f"        {k:<14} = {v}")
    print()


def run_validate(api: krakenex.API, doc: dict) -> None:
    """Server-side dry-run: AddOrder with validate=true places nothing."""
    print("=" * 60)
    print("SERVER VALIDATION — validate=true (no orders placed)")
    print("=" * 60)
    failures = 0
    for i, order in enumerate(doc["orders"], 1):
        label = order.get("label", f"order {i}")
        params = _build_api_params(order)
        # validate=true tells Kraken: check this order but do NOT place it.
        params["validate"] = "true"
        resp = api.query_private("AddOrder", params)
        if resp.get("error"):
            print(f"  [{i}/{len(doc['orders'])}] FAILED  {label}")
            print(f"        {resp['error']}")
            failures += 1
        else:
            descr = resp["result"].get("descr", {}).get("order", "")
            print(f"  [{i}/{len(doc['orders'])}] OK      {label}")
            if descr:
                print(f"        Kraken reads this as: {descr}")
    print()
    if failures:
        _abort(f"{failures} order(s) failed server validation — nothing was placed")
    print("All orders passed server validation.\n")


# Add one line to logs/trade_log.jsonl. The file is opened in append mode
# ("a"), so earlier lines are never changed or removed.
def write_log(entry: dict) -> None:
    LOG_FILE.parent.mkdir(exist_ok=True)
    with open(LOG_FILE, "a") as f:
        f.write(json.dumps(entry) + "\n")


# The only place in this file that sends real orders.
#   1. Print a warning and wait for you to type CONFIRM exactly. Anything else
#      (including just pressing Enter) stops here with nothing sent.
#   2. Send the orders one at a time. After each, write a log line, whether it
#      succeeded or failed.
#   3. On the first failure, print a summary and stop. Orders already sent
#      before the failure STAY on Kraken, so the summary warns not to run the
#      same file again as it is (those orders would be placed a second time).
#   If the connection drops while an order is being sent, nobody can know
#   whether Kraken received it. That is logged as "outcome unknown" and the
#   summary says to check open-orders before doing anything else.
def place_live(api: krakenex.API, doc: dict, account: str, source_file: str) -> None:
    orders = doc["orders"]
    print("!" * 60)
    print(f"  WARNING: This will place {len(orders)} REAL order(s) on the")
    print(f"  '{account}' Kraken account.")
    print("!" * 60)
    answer = input(f"\nType CONFIRM to place all {len(orders)} orders, "
                   f"or anything else to abort: ")
    if answer.strip() != "CONFIRM":
        print("Aborted.")
        sys.exit(0)
    print()

    print("=" * 60)
    print("PLACING ORDERS")
    print("=" * 60)
    results = []
    for i, order in enumerate(orders, 1):
        label = order.get("label", f"order {i}")
        print(f"\n[{i}/{len(orders)}] {label}")
        params = _build_api_params(order)
        # This line places the real order.
        try:
            resp = api.query_private("AddOrder", params)
        except (OSError, ValueError) as e:
            # Network failure mid-request: the order may or may not exist.
            write_log({
                "ts": _utc_now(), "event": "add_order", "account": account,
                "source_file": source_file, "label": label, "params": params,
                "txid": None, "descr": "", "outcome": "unknown",
                "error": [f"network error, outcome unknown: {e}"],
            })
            print(f"  NETWORK ERROR: {e}")
            print("  Kraken may or may not have received this order.")
            _print_summary(results, orders, failed_at=label, outcome_unknown=True)
            sys.exit(1)
        ts = _utc_now()
        error = resp.get("error") or None
        txids = resp.get("result", {}).get("txid", []) if not error else []
        txid = ", ".join(txids) if txids else None
        descr = resp.get("result", {}).get("descr", {}).get("order", "") if not error else ""
        write_log({
            "ts": ts, "event": "add_order", "account": account,
            "source_file": source_file, "label": label, "params": params,
            "txid": txid, "descr": descr,
            "error": error if not error else [str(e) for e in error],
        })
        if error:
            print(f"  FAILED: {error}")
            _print_summary(results, orders, failed_at=label)
            sys.exit(1)
        print(f"  Order ID  : {txid or '(no txid returned)'}")
        print(f"  Status    : open")
        print(f"  Timestamp : {ts}")
        results.append({"label": label, "txid": txid, "order": order})

    _print_summary(results, orders)


# After a live run: list each order that went through with its Kraken ID,
# where it stopped (if it did), and total volume placed per pair and side.
# If it stopped partway, warn against re-running the same file as it is.
def _print_summary(results: list, orders: list, failed_at=None,
                   outcome_unknown: bool = False) -> None:
    print("\n" + "=" * 60)
    print("SUMMARY")
    print("=" * 60)
    totals = {}
    for r in results:
        print(f"  OK       {r['label']}")
        print(f"           ID: {r['txid']}")
        o = r["order"]
        key = (o["pair"], o["type"])
        totals[key] = totals.get(key, Decimal(0)) + Decimal(o["volume"])
    if failed_at:
        print(f"\n  STOPPED at: {failed_at}")
    for (pair, side), vol in totals.items():
        print(f"\n  Total {side} volume placed on {pair}: {vol:,f}")
    if failed_at and (results or outcome_unknown):
        print("\n  !! DO NOT re-run this order file as it is. !!")
        if results:
            print(f"  The {len(results)} order(s) marked OK above ARE placed and "
                  f"stay open.")
        if outcome_unknown:
            print(f"  '{failed_at}' lost its connection mid-request and may or "
                  f"may not have been placed.")
        print("  Run open-orders first, then remove the orders that are already")
        print("  on Kraken from the file (or make a new file) before placing the rest.")
    print("=" * 60)


# place: the steps described at the top of this section.
def cmd_place(args) -> None:
    api = get_api(args.account)
    doc = load_order_file(args.file, args.account)
    if doc.get("description"):
        print(f"Order file : {args.file}")
        print(f"Description: {doc['description']}\n")

    run_preflight(api, doc)

    # Dry-run is the default: without --live the function ends here.
    if not args.live:
        show_orders(doc, "DRY-RUN — Orders that WOULD be sent to Kraken")
        run_validate(api, doc)
        print("Dry-run complete. Nothing was placed.")
        print(f"To place for real, run:\n"
              f"  python3 kraken.py place {args.file} --account {args.account} --live")
        return

    show_orders(doc, "LIVE MODE — Orders to be placed on Kraken")
    place_live(api, doc, args.account, args.file)


# ---------------------------------------------------------------------------
# split — generate order files (never touches the private API)
# ---------------------------------------------------------------------------
# "split" builds an order file and stops there. It reads only public pair
# rules and never connects to an account. Three shapes:
#   ladder   one total spread across several prices, e.g. buy 1 BTC as five
#            orders stepping from 60,000 down to 56,000
#   chunk    one total cut into N equal orders at the SAME price
#   iceberg  one order that shows only part of its size in the order book
# The split is exact: the pieces always add up to the total you asked for.
# The next step is always a dry-run of the file it wrote.

# Rounding helpers. "Quantize" means round to a fixed number of decimals.
#   _quantize_down   always rounds down, e.g. 0.123456789 -> 0.12345678
#   _quantize_price  rounds to the nearest; an exact tie goes to the even digit
def _quantize_down(value: Decimal, decimals: int) -> Decimal:
    return value.quantize(Decimal(1).scaleb(-decimals), rounding=ROUND_DOWN)


def _quantize_price(value: Decimal, decimals: int) -> Decimal:
    return value.quantize(Decimal(1).scaleb(-decimals), rounding=ROUND_HALF_EVEN)


def allocate_volumes(total: Decimal, weights: list, lot_decimals: int) -> list:
    """Split total into len(weights) shares proportional to weights.
    Exact: sum(shares) == total, every share on the lot grid.
    Remainder goes to the largest fractional parts first (largest-remainder)."""
    # Example: total 1.0 split three equal ways with 8 decimals.
    #   Step 1. Each level gets its exact share rounded down:
    #           0.33333333, 0.33333333, 0.33333333 (sum 0.99999999).
    #   Step 2. The leftover 0.00000001 goes, one smallest unit at a time,
    #           to the levels that lost the most in rounding:
    #           0.33333334, 0.33333333, 0.33333333 (sum exactly 1.0).
    #   Step 3. Double-check the sum is exact; stop if it ever isn't.
    # "quantum" is the smallest step allowed, e.g. 0.00000001 for 8 decimals.
    if not weights or any(w <= 0 for w in weights):
        _abort("Need at least one piece, and every weight must be greater than zero")
    quantum = Decimal(1).scaleb(-lot_decimals)
    if total % quantum != 0:
        _abort(f"Total volume {total} is not a multiple of the lot size {quantum}")
    wsum = sum(weights)
    raw = [total * w / wsum for w in weights]
    shares = [r.quantize(quantum, rounding=ROUND_DOWN) for r in raw]
    remainder = total - sum(shares)
    order = sorted(range(len(raw)), key=lambda i: raw[i] - shares[i], reverse=True)
    i = 0
    while remainder > 0:
        shares[order[i % len(shares)]] += quantum
        remainder -= quantum
        i += 1
    assert sum(shares) == total, "allocation invariant violated"
    return shares


def _parse_offset_pct(offset: str) -> Decimal:
    """'-3%' -> Decimal('0.97'); '+2.5%' -> Decimal('1.025')"""
    s = offset.strip().rstrip("%")
    try:
        return Decimal(1) + Decimal(s) / 100
    except InvalidOperation:
        _abort(f"Bad --limit-offset '{offset}' (expected e.g. -3%)")


# Save the order file. It records the account, a description, the exact
# command that made it and when. It refuses to overwrite an existing file
# unless --force is given.
def _write_order_doc(args, orders: list, description: str) -> None:
    doc = {
        "version": 1,
        "account": args.account,
        "description": description,
        "generated_by": "kraken.py " + " ".join(sys.argv[1:]),
        "created": _utc_now(),
        "orders": orders,
    }
    out = Path(args.output)
    out.parent.mkdir(exist_ok=True)
    if out.exists() and not args.force:
        _abort(f"{out} already exists — pass --force to overwrite")
    with open(out, "w") as f:
        json.dump(doc, f, indent=2)
        f.write("\n")
    print(f"\nWrote {out}")
    print(f"Review it, then dry-run:\n"
          f"  python3 kraken.py place {out} --account {args.account}")


# Print the split as a table with a running total, then "✓ exact" if the
# pieces add up to the total. "✗ MISMATCH" means something is wrong: stop.
def _print_split_table(rows: list, total: Decimal) -> None:
    print(f"\n{'#':<3} {'Price':>16} {'Volume':>20} {'% of total':>10}   {'Running sum':>20}")
    print("-" * 76)
    running = Decimal(0)
    for i, (price, vol) in enumerate(rows, 1):
        running += vol
        pct = (vol / total * 100).quantize(Decimal("0.01"))
        print(f"{i:<3} {price:>16} {format(vol, 'f'):>20} {pct:>9}%   {format(running, 'f'):>20}")
    match = "✓ exact" if running == total else "✗ MISMATCH"
    print(f"\nTotal: {format(running, 'f')} / {format(total, 'f')}  {match}")


# split ladder, step by step:
#   1. Fetch the pair's rules.
#   2. Work out the prices: either your explicit --prices list, or evenly
#      spaced from --price-start to --price-end. Example: start 100, end 80,
#      5 levels gives 100, 95, 90, 85, 80.
#   3. Work out the weights: equal by default, or --weights, e.g. 1,2,3 puts
#      three times as much at the last price as at the first.
#   4. Split the total by those weights. Every piece must meet the minimum.
#   5. Build one order per level. With --limit-offset, price2 is derived from
#      price, e.g. trigger 100 with -3% gives a limit of 97.
#   6. Print the table and write the file.
# Trailing stops are refused: their "price" is an offset such as +5%, not a
# price level, so a ladder of prices doesn't apply. Write those by hand.
def cmd_split_ladder(args) -> None:
    if args.ordertype.startswith("trailing-stop"):
        _abort(f"split ladder can't build '{args.ordertype}' orders: their price "
               f"is an offset such as \"+5%\", not a price level. Write that order "
               f"file by hand (see 'A note on trailing stops' in README.md)")
    total = _to_decimal(args.total_volume, "--total-volume", positive=True)
    api = get_public_api()
    info = fetch_pair_info(api, [args.pair])[args.pair]
    lot_decimals = int(info["lot_decimals"])
    pair_decimals = int(info["pair_decimals"])
    order_min = Decimal(str(info.get("ordermin", "0")))

    if args.prices:
        prices = [_to_decimal(p, "--prices entry", positive=True)
                  for p in args.prices.split(",")]
        levels = len(prices)
    else:
        if not (args.price_start and args.price_end and args.levels):
            _abort("Provide either --prices, or --price-start/--price-end/--levels")
        levels = args.levels
        start = _to_decimal(args.price_start, "--price-start", positive=True)
        end = _to_decimal(args.price_end, "--price-end", positive=True)
        if levels < 2:
            _abort("--levels must be at least 2 (use split iceberg/chunk for one order)")
        step = (end - start) / (levels - 1)
        prices = [_quantize_price(start + step * i, pair_decimals) for i in range(levels)]

    # No price may have more decimal places than the pair allows (trailing
    # zeros don't count, the same rule the preflight uses).
    for p in prices:
        if _decimal_places(p) > pair_decimals:
            _abort(f"Price {p} exceeds {pair_decimals} decimal places for {args.pair}")

    if args.weights:
        weights = [_to_decimal(w, "--weights entry", positive=True)
                   for w in args.weights.split(",")]
        if len(weights) != levels:
            _abort(f"--weights has {len(weights)} entries but there are {levels} levels")
    else:
        weights = [Decimal(1)] * levels

    shares = allocate_volumes(total, weights, lot_decimals)
    for i, share in enumerate(shares):
        if share < order_min:
            _abort(f"Level {i + 1} volume {share} is below pair minimum {order_min} — "
                   f"use fewer levels or adjust weights")

    factor = _parse_offset_pct(args.limit_offset) if args.limit_offset else None
    orders = []
    for i, (price, vol) in enumerate(zip(prices, shares), 1):
        pct = (Decimal(weights[i - 1]) / sum(weights) * 100).quantize(Decimal("0.1"))
        order = {
            "label": f"L{i} — {args.ordertype} {args.side} {pct}% @ {format(price, 'f')}",
            "pair": args.pair,
            "type": args.side,
            "ordertype": args.ordertype,
            "price": format(price, "f"),
            "volume": format(vol, "f"),
        }
        if factor is not None:
            order["price2"] = format(_quantize_price(price * factor, pair_decimals), "f")
        if args.trigger:
            order["trigger"] = args.trigger
        if args.oflags:
            order["oflags"] = args.oflags
        order["timeinforce"] = args.tif
        # Make price2 fit the order type: required types without
        # --limit-offset abort; types that forbid price2 have it removed.
        required, forbidden = ORDERTYPE_PRICES.get(args.ordertype, (set(), set()))
        if "price2" in required and "price2" not in order:
            _abort(f"ordertype '{args.ordertype}' needs --limit-offset to derive price2")
        if "price2" in forbidden:
            order.pop("price2", None)
        orders.append(order)

    _print_split_table(list(zip([format(p, "f") for p in prices], shares)), total)
    desc = (f"{args.pair} {args.side} ladder — {levels} levels, "
            f"total {format(total, 'f')}")
    _write_order_doc(args, orders, desc)


# split chunk: the total cut into --chunks equal limit orders, all at the
# same --price. Useful to stay under a size limit or to cancel part later.
def cmd_split_chunk(args) -> None:
    total = _to_decimal(args.total_volume, "--total-volume", positive=True)
    _to_decimal(args.price, "--price", positive=True)
    api = get_public_api()
    info = fetch_pair_info(api, [args.pair])[args.pair]
    lot_decimals = int(info["lot_decimals"])
    order_min = Decimal(str(info.get("ordermin", "0")))

    shares = allocate_volumes(total, [Decimal(1)] * args.chunks, lot_decimals)
    for i, share in enumerate(shares):
        if share < order_min:
            _abort(f"Chunk {i + 1} volume {share} is below pair minimum {order_min}")

    orders = []
    for i, vol in enumerate(shares, 1):
        order = {
            "label": f"C{i}/{args.chunks} — limit {args.side} @ {args.price}",
            "pair": args.pair,
            "type": args.side,
            "ordertype": "limit",
            "price": args.price,
            "volume": format(vol, "f"),
            "timeinforce": args.tif,
        }
        if args.oflags:
            order["oflags"] = args.oflags
        orders.append(order)

    _print_split_table([(args.price, v) for v in shares], total)
    desc = f"{args.pair} {args.side} split into {args.chunks} chunks @ {args.price}"
    _write_order_doc(args, orders, desc)


# split iceberg: ONE limit order for the full volume, of which only --display
# shows in the order book at a time. As the visible part fills, Kraken shows
# the next piece. Display must be at least the pair minimum, at most the full
# volume, and at least 1/25 of it.
def cmd_split_iceberg(args) -> None:
    vol = _to_decimal(args.total_volume, "--total-volume", positive=True)
    dvol = _to_decimal(args.display, "--display", positive=True)
    _to_decimal(args.price, "--price", positive=True)
    api = get_public_api()
    info = fetch_pair_info(api, [args.pair])[args.pair]
    order_min = Decimal(str(info.get("ordermin", "0")))

    if dvol < order_min:
        _abort(f"Display volume {dvol} is below pair minimum {order_min}")
    if dvol > vol:
        _abort(f"Display volume {dvol} exceeds total volume {vol}")
    if dvol < vol / 25:
        _abort(f"Kraken requires display volume ≥ 1/25 of total "
               f"({format(_quantize_down(vol / 25, int(info['lot_decimals'])), 'f')})")

    order = {
        "label": f"Iceberg — limit {args.side} {args.total_volume} @ {args.price} "
                 f"(display {args.display})",
        "pair": args.pair,
        "type": args.side,
        "ordertype": "limit",
        "price": args.price,
        "volume": args.total_volume,
        "displayvol": args.display,
        "timeinforce": args.tif,
    }
    if args.oflags:
        order["oflags"] = args.oflags

    _print_split_table([(args.price, vol)], vol)
    desc = f"{args.pair} {args.side} iceberg @ {args.price}, display {args.display}"
    _write_order_doc(args, [order], desc)


# ---------------------------------------------------------------------------
# Withdrawals. Available whenever the account's API key has Kraken's
# "Withdraw Funds" permission; without it Kraken refuses and we explain how
# to turn it on. Funds can only go to addresses already saved (and
# email-verified) in the
# Kraken web UI. The API cannot add addresses; it refers to them by the name
# ("key") you gave them there. Dry-run unless --live.
# ---------------------------------------------------------------------------

# Like _assert_no_error, but if Kraken says "Permission denied" it explains
# how to turn withdrawals on instead of just showing Kraken's error.
def _withdraw_error_hint(resp: dict, endpoint: str) -> None:
    errors = resp.get("error") or []
    if any("Permission denied" in str(e) for e in errors):
        _abort(f"Kraken {endpoint}: permission denied. Withdrawals are off for "
               f"this account's API key. To turn them on, edit the key on Kraken "
               f"and enable 'Withdraw Funds'. See 'Optional. Withdrawals' in SETUP.md")
    _assert_no_error(resp, endpoint)


def resolve_asset(asset: str) -> tuple:
    """Return (altname, balance_code) for a user-supplied asset, e.g.
    BTC -> ('XBT', 'XXBT'), SOL -> ('SOL', 'SOL'). Kraken answers 'BTC' under
    a non-balance key, so re-query by altname to get the canonical code."""
    api = get_public_api()
    resp = api.query_public("Assets", {"asset": asset.upper()})
    if resp.get("error"):
        _abort(f"Unknown asset '{asset}': {resp['error']}")
    altname = next(iter(resp["result"].values()))["altname"]
    resp = api.query_public("Assets", {"asset": altname})
    _assert_no_error(resp, "Assets")
    return altname, next(iter(resp["result"]))


def asset_display_names() -> dict:
    """Map Kraken's internal asset codes to the names people type,
    e.g. XXRP -> XRP, XXLM -> XLM, ZUSD -> USD."""
    resp = get_public_api().query_public("Assets")
    if resp.get("error"):
        return {}
    return {code: info.get("altname", code) for code, info in resp["result"].items()}


def _fmt_aligned(value: str, int_width: int = 15, frac_width: int = 10) -> str:
    """Right-align the whole part and left-align the fraction so the decimal
    points line up no matter how many decimals each asset uses."""
    whole, _, frac = f"{Decimal(value):,f}".partition(".")
    return f"{whole:>{int_width}}" + (f".{frac:<{frac_width}}" if frac else " " * (frac_width + 1))


# The withdrawal addresses saved on the Kraken website, optionally for one
# asset only.
def fetch_withdraw_addresses(api: krakenex.API, asset: str = None) -> list:
    params = {"asset": asset} if asset else {}
    resp = api.query_private("WithdrawAddresses", params)
    _withdraw_error_hint(resp, "WithdrawAddresses")
    return resp["result"]


# withdraw-addresses: read-only. Lists saved addresses with the name to use
# with --to, and whether each has been email-verified.
def cmd_withdraw_addresses(args) -> None:
    api = get_api(args.account)
    asset = resolve_asset(args.asset)[0] if args.asset else None
    rows = fetch_withdraw_addresses(api, asset)
    if not rows:
        print("No saved withdrawal addresses"
              + (f" for {asset}." if asset else ".")
              + "\nAdd them in the Kraken web UI: Funding > Withdraw > Add address.")
        return
    print(f"{'Name (use with --to)':<28} {'Asset':<6} {'Verified':<9} {'Method':<22} Address")
    print("-" * 110)
    for r in sorted(rows, key=lambda r: (r.get("asset", ""), r.get("key", ""))):
        addr = r.get("address", "")
        if r.get("memo"):
            addr += f"  memo={r['memo']}"
        print(f"{r.get('key', ''):<28} {r.get('asset', ''):<6} "
              f"{'yes' if r.get('verified') else 'NO':<9} "
              f"{r.get('method', ''):<22} {addr}")


# withdraw, step by step. Steps 1-7 are the dry-run and change nothing.
#   1. The amount must be a positive number.
#   2. Turn the asset name you typed into Kraken's codes (BTC -> XBT / XXBT).
#   3. Find the saved address whose Kraken name equals --to. It must match
#      exactly one address, and that address must be verified.
#   4. The amount must not exceed your balance minus funds held by open orders.
#   5. The amount must meet Kraken's minimum for that network.
#   6. Ask Kraken for a fee quote; abort if it is above --max-fee (if given).
#   7. Print the summary. Without --live, stop here.
#   8. With --live: you type the address's last 6 characters, then the
#      request is sent with the address and fee pinned, and the result logged.
def cmd_withdraw(args) -> None:
    # Step 1
    try:
        amount = Decimal(args.amount)
    except InvalidOperation:
        _abort(f"Amount '{args.amount}' is not a number")
    if amount <= 0:
        _abort("Amount must be positive")
    max_fee = (_to_decimal(args.max_fee, "--max-fee")
               if args.max_fee is not None else None)
    if max_fee is not None and max_fee < 0:
        _abort("--max-fee can't be negative")

    # Step 2
    api = get_api(args.account)
    asset, balance_code = resolve_asset(args.asset)

    # Step 3
    matches = [r for r in fetch_withdraw_addresses(api, asset)
               if r.get("key") == args.to]
    if not matches:
        _abort(f"No saved {asset} withdrawal address named '{args.to}' on "
               f"'{args.account}'. List them with:\n"
               f"  python3 kraken.py withdraw-addresses --account {args.account} "
               f"--asset {asset}")
    if len(matches) > 1:
        _abort(f"'{args.to}' matches {len(matches)} saved addresses. Rename them "
               f"in Kraken so the name is unique")
    dest = matches[0]
    if not dest.get("verified"):
        _abort(f"Address '{args.to}' is not verified yet. Confirm it via the "
               f"Kraken email before withdrawing")

    # Step 4
    resp = api.query_private("BalanceEx")
    _assert_no_error(resp, "BalanceEx")
    bal = resp["result"].get(balance_code) or resp["result"].get(asset)
    available = (Decimal(bal["balance"]) - Decimal(bal.get("hold_trade", "0"))
                 if bal else Decimal(0))
    if amount > available:
        _abort(f"Amount {amount:,f} {asset} exceeds available balance "
               f"{available:,f} (balance minus funds held in open orders)")

    # Step 5
    # Kraken answers a below-minimum WithdrawInfo with a bare "Invalid
    # arguments", so check the per-network minimum ourselves first.
    resp = api.query_private("WithdrawMethods", {"asset": asset})
    _withdraw_error_hint(resp, "WithdrawMethods")
    methods = [m for m in resp["result"] if m.get("method") == dest.get("method")]
    minimum = Decimal(methods[0]["minimum"]) if methods and methods[0].get("minimum") else None
    if minimum is not None and amount < minimum:
        _abort(f"Amount {amount:,f} {asset} is below Kraken's minimum withdrawal "
               f"of {minimum:,f} {asset} on {dest.get('method')}")

    # Step 6
    resp = api.query_private("WithdrawInfo",
                             {"asset": asset, "key": args.to, "amount": args.amount})
    _withdraw_error_hint(resp, "WithdrawInfo")
    info = resp["result"]
    fee = Decimal(info["fee"])
    if max_fee is not None and fee > max_fee:
        _abort(f"Quoted fee {fee:,f} {asset} exceeds --max-fee {args.max_fee}")

    # Step 7
    print("=" * 60)
    print(("LIVE MODE" if args.live else "DRY-RUN") + " — Withdrawal")
    print("=" * 60)
    print(f"  Asset        : {asset}")
    print(f"  Amount       : {amount:,f}  (fee comes out of this)")
    print(f"  Kraken fee   : {fee:,f}")
    print(f"  Arrives      : {Decimal(info['amount']):,f}")
    print(f"  Limit        : {Decimal(info['limit']):,f}  (max withdrawable now)")
    print(f"  To (name)    : {args.to}")
    print(f"  To (address) : {dest['address']}")
    if dest.get("memo"):
        print(f"  Memo / tag   : {dest['memo']}")
    print(f"  Network      : {dest.get('method') or info.get('method', '')}")
    print(f"  Available    : {available:,f} {asset}")
    print()

    if not args.live:
        print("Dry-run complete. Nothing was withdrawn.")
        print(f"To withdraw for real, run:\n"
              f"  python3 kraken.py withdraw {asset} {args.amount} --to \"{args.to}\" "
              f"--account {args.account} --live")
        return

    # Step 8 (live only). Typing the last 6 characters proves you looked at
    # the destination address, not just pressed Enter.
    tail = dest["address"][-6:]
    print("!" * 60)
    print(f"  WARNING: This sends REAL funds off the '{args.account}' account.")
    print("  Crypto withdrawals cannot be reversed.")
    print("!" * 60)
    answer = input(f"\nType the LAST 6 characters of the destination address "
                   f"to withdraw, or anything else to abort: ")
    if answer.strip() != tail:
        print("Aborted.")
        sys.exit(0)

    # address + max_fee make Kraken itself reject the request if the saved
    # address changed or the fee rose since the quote shown above.
    params = {"asset": asset, "key": args.to, "amount": args.amount,
              "address": dest["address"], "max_fee": info["fee"]}
    # This line sends the real withdrawal. If the connection drops mid-request
    # nobody can know whether Kraken received it, so log that and say to check
    # before retrying (a blind retry could send the money twice).
    try:
        resp = api.query_private("Withdraw", params)
    except (OSError, ValueError) as e:
        write_log({
            "ts": _utc_now(), "event": "withdraw", "account": args.account,
            "params": params, "refid": None, "outcome": "unknown",
            "error": [f"network error, outcome unknown: {e}"],
        })
        _abort(f"Network error while sending the withdrawal: {e}\n"
               f"Kraken may or may not have received it. Do NOT retry until "
               f"you have checked:\n"
               f"  python3 kraken.py withdraw-status --account {args.account} "
               f"--asset {asset}")
    error = resp.get("error") or None
    refid = resp.get("result", {}).get("refid") if not error else None
    write_log({
        "ts": _utc_now(), "event": "withdraw", "account": args.account,
        "params": params, "refid": refid,
        "error": error if not error else [str(e) for e in error],
    })
    if error:
        _abort(f"Withdraw failed: {error}")
    print(f"\nWithdrawal submitted. Reference ID: {refid}")
    print(f"Track it with: python3 kraken.py withdraw-status --account "
          f"{args.account} --asset {asset}")


# withdraw-status: read-only. Recent withdrawals, newest first, with amount,
# fee, status, Kraken's reference ID and the blockchain transaction ID.
def cmd_withdraw_status(args) -> None:
    api = get_api(args.account)
    params = {"asset": resolve_asset(args.asset)[0]} if args.asset else {}
    resp = api.query_private("WithdrawStatus", params)
    _withdraw_error_hint(resp, "WithdrawStatus")
    rows = resp["result"]
    if not rows:
        print("No recent withdrawals.")
        return
    names = asset_display_names()
    print(f"{'Time (UTC)':<20} {'Asset':<6} {'Amount':>26} {'Fee':>22}  "
          f"{'Status':<10} {'RefID':<31} TxID")
    print("-" * 150)
    for r in sorted(rows, key=lambda r: r.get("time", 0), reverse=True):
        ts = datetime.fromtimestamp(r.get("time", 0), timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        asset = names.get(r.get("asset", ""), r.get("asset", ""))
        print(f"{ts:<20} {asset:<6} {_fmt_aligned(r.get('amount', '0'))} "
              f"{_fmt_aligned(r.get('fee', '0'), 11)}  {r.get('status', ''):<10} "
              f"{r.get('refid', ''):<31} {r.get('txid') or ''}")


# ---------------------------------------------------------------------------
# cancel / cancel-all
# ---------------------------------------------------------------------------

# cancel: cancels specific orders by ID.
#   1. Look up the IDs and show them; abort if any is not on this account.
#   2. Ask "Cancel N order(s)? [y/N]". Only "y" continues.
#   3. Cancel each one and log the result. One failure doesn't stop the rest.

# Cancel one order, log the result, print OK or FAILED. Returns True on
# success. Used by both cancel and cancel-all.
def _cancel_one(api: krakenex.API, account: str, txid: str, via: str) -> bool:
    resp = api.query_private("CancelOrder", {"txid": txid})
    error = resp.get("error") or None
    write_log({
        "ts": _utc_now(), "event": "cancel_order", "account": account,
        "txid": txid, "via": via,
        "error": error if not error else [str(e) for e in error],
    })
    if error:
        print(f"  FAILED  {txid}: {error}")
        return False
    print(f"  OK      {txid} cancelled")
    return True


def cmd_cancel(args) -> None:
    api = get_api(args.account)
    resp = api.query_private("QueryOrders", {"txid": ",".join(args.txids)})
    _assert_no_error(resp, "QueryOrders")
    found = resp["result"]
    print("Orders to cancel:\n")
    _print_order_rows(found)
    missing = [t for t in args.txids if t not in found]
    if missing:
        _abort(f"TxID(s) not found on this account: {', '.join(missing)}")
    answer = input(f"\nCancel {len(args.txids)} order(s)? [y/N] ")
    if answer.strip().lower() != "y":
        print("Aborted.")
        return
    for txid in args.txids:
        _cancel_one(api, args.account, txid, via="cancel")


# cancel-all: cancels every open order on the account.
#   1. Show all open orders; you must type CONFIRM.
#   2. Cancel exactly the orders that were shown, one at a time, logging each.
#      An order placed after the list was shown is NOT touched, because you
#      never saw it and so never confirmed it.
#   3. Check again and report anything still open.
def cmd_cancel_all(args) -> None:
    api = get_api(args.account)
    resp = api.query_private("OpenOrders")
    _assert_no_error(resp, "OpenOrders")
    orders = resp["result"].get("open", {})
    if not orders:
        print("No open orders to cancel.")
        return
    print(f"This will cancel ALL {len(orders)} open order(s) on "
          f"'{args.account}':\n")
    _print_order_rows(orders)
    answer = input("\nType CONFIRM to cancel all of these orders: ")
    if answer.strip() != "CONFIRM":
        print("Aborted.")
        return
    print()
    cancelled = sum(_cancel_one(api, args.account, txid, via="cancel-all")
                    for txid in orders)
    print(f"\nCancelled {cancelled} of {len(orders)} order(s).")
    if cancelled < len(orders):
        print("Some could not be cancelled; an order may have filled meanwhile.")

    resp = api.query_private("OpenOrders")
    _assert_no_error(resp, "OpenOrders")
    still_open = resp["result"].get("open", {})
    if still_open:
        print(f"\n{len(still_open)} order(s) are still open (including any placed "
              f"after the list above was shown):\n")
        _print_order_rows(still_open)
        print("\nRun cancel-all again to review and cancel them.")
    else:
        print("No open orders remain.")


# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
# main() lists every command and the options each one accepts. The pattern,
# repeated for each command:
#   sub.add_parser("balance", ...)  the command word you type
#   p.add_argument("--count", ...)  an option it accepts; required=True means
#                                   the command won't run without it
#   p.set_defaults(func=cmd_...)    the function that runs for that command
# At the end, main() reads what you typed, runs the matching cmd_ function,
# and turns network failures into a clean "ABORTED" message.
# Running "python3 kraken.py COMMAND --help" prints this list for a command.

# Adds the required --account option to a command.
def _add_account_arg(p: argparse.ArgumentParser) -> None:
    p.add_argument("--account", required=True,
                   help="Account name from accounts.json (e.g. main). Required.")


def main() -> None:
    parser = argparse.ArgumentParser(
        prog="kraken.py",
        description="Kraken trading CLI — dry-run by default, --live requires CONFIRM.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("accounts", help="List accounts and where their keys "
                                        "come from (never shows the keys)")
    p.set_defaults(func=cmd_accounts)

    p = sub.add_parser("balance", help="Show non-zero balances")
    _add_account_arg(p)
    p.set_defaults(func=cmd_balance)

    p = sub.add_parser("ticker", help="Show current prices (public)")
    p.add_argument("pairs", nargs="+", metavar="PAIR")
    p.set_defaults(func=cmd_ticker)

    p = sub.add_parser("pair-info", help="Show pair minimums and precision (public)")
    p.add_argument("pair", metavar="PAIR")
    p.set_defaults(func=cmd_pair_info)

    p = sub.add_parser("open-orders", help="List open orders")
    _add_account_arg(p)
    p.set_defaults(func=cmd_open_orders)

    count_type = _int_between(1, MAX_HISTORY_COUNT)
    count_help = f"How many to show, 1-{MAX_HISTORY_COUNT} (default 20)"

    p = sub.add_parser("closed-orders", help="List recent closed orders")
    _add_account_arg(p)
    p.add_argument("--count", type=count_type, default=20, help=count_help)
    p.set_defaults(func=cmd_closed_orders)

    p = sub.add_parser("trades", help="List recent fills")
    _add_account_arg(p)
    p.add_argument("--count", type=count_type, default=20, help=count_help)
    p.set_defaults(func=cmd_trades)

    p = sub.add_parser("place", help="Place orders from a JSON order file "
                                     "(dry-run unless --live)")
    p.add_argument("file", help="Path to order file (see orders/)")
    _add_account_arg(p)
    p.add_argument("--live", action="store_true",
                   help="Place real orders (requires typing CONFIRM)")
    p.set_defaults(func=cmd_place)

    split = sub.add_parser("split", help="Generate an order file (places nothing)")
    split_sub = split.add_subparsers(dest="split_kind", required=True)

    # Options shared by all three split commands (ladder, chunk, iceberg).
    def _common_split_args(sp, with_price=False):
        sp.add_argument("--pair", required=True)
        sp.add_argument("--side", required=True, choices=["buy", "sell"])
        sp.add_argument("--total-volume", required=True)
        if with_price:
            sp.add_argument("--price", required=True)
        sp.add_argument("--oflags", default=None,
                        help="e.g. 'post' for post-only maker orders")
        sp.add_argument("--tif", default="GTC", help="timeinforce (default GTC)")
        _add_account_arg(sp)
        sp.add_argument("-o", "--output", required=True,
                        help="Output order file, e.g. orders/2026-09-07_main_SOLUSD_ladder.json")
        sp.add_argument("--force", action="store_true",
                        help="Overwrite the output file if it exists")

    sp = split_sub.add_parser("ladder", help="Split volume across N price levels")
    _common_split_args(sp)
    sp.add_argument("--ordertype", default="limit",
                    choices=sorted(set(ORDERTYPE_PRICES) - {"market"}),
                    help="Trailing-stop types are refused here; write them by hand")
    sp.add_argument("--levels", type=_int_between(2))
    sp.add_argument("--price-start")
    sp.add_argument("--price-end")
    sp.add_argument("--prices", help="Explicit comma-separated price list "
                                     "(overrides start/end/levels)")
    sp.add_argument("--weights", help="Comma-separated weights, default equal")
    sp.add_argument("--limit-offset",
                    help="Derive price2 from price; use the = form for negative "
                         "values, e.g. --limit-offset=-3%% (for *-limit trigger types)")
    sp.add_argument("--trigger", default=None, choices=["last", "index"])
    sp.set_defaults(func=cmd_split_ladder)

    sp = split_sub.add_parser("chunk", help="Split volume into N equal limit orders")
    _common_split_args(sp, with_price=True)
    sp.add_argument("--chunks", type=_int_between(1), required=True)
    sp.set_defaults(func=cmd_split_chunk)

    sp = split_sub.add_parser("iceberg", help="Single limit order showing only "
                                              "part of its volume")
    _common_split_args(sp, with_price=True)
    sp.add_argument("--display", required=True,
                    help="Visible volume (>= 1/25 of total)")
    sp.set_defaults(func=cmd_split_iceberg)

    p = sub.add_parser("cancel", help="Cancel order(s) by TxID")
    p.add_argument("txids", nargs="+", metavar="TXID")
    _add_account_arg(p)
    p.set_defaults(func=cmd_cancel)

    p = sub.add_parser("cancel-all", help="Cancel ALL open orders on an account")
    _add_account_arg(p)
    p.set_defaults(func=cmd_cancel_all)

    p = sub.add_parser("withdraw-addresses",
                       help="List withdrawal addresses saved in Kraken (by name)")
    _add_account_arg(p)
    p.add_argument("--asset", help="Filter by asset, e.g. SOL, BTC")
    p.set_defaults(func=cmd_withdraw_addresses)

    p = sub.add_parser("withdraw", help="Withdraw to a saved address "
                                        "(dry-run unless --live)")
    p.add_argument("asset", metavar="ASSET", help="e.g. SOL, BTC, USDC")
    p.add_argument("amount", metavar="AMOUNT",
                   help="Amount to withdraw, fee included (as a string, e.g. 1.5)")
    p.add_argument("--to", required=True,
                   help="Saved address name exactly as shown by withdraw-addresses")
    _add_account_arg(p)
    p.add_argument("--max-fee", help="Abort if Kraken's quoted fee is above this")
    p.add_argument("--live", action="store_true",
                   help="Send for real (requires typing the address's last 6 chars)")
    p.set_defaults(func=cmd_withdraw)

    p = sub.add_parser("withdraw-status", help="Recent withdrawals and their status")
    _add_account_arg(p)
    p.add_argument("--asset", help="Filter by asset")
    p.set_defaults(func=cmd_withdraw_status)

    # Read what was typed, then run the matching cmd_ function.
    args = parser.parse_args()
    try:
        args.func(args)
    except (ConnectionError, TimeoutError, OSError) as e:
        _abort(f"Network error talking to Kraken: {e}")


# Start here: when you run "python3 kraken.py ...", Python runs main().
if __name__ == "__main__":
    main()
