<#
.SYNOPSIS
    Kraken order-management CLI for one or two Kraken accounts.
    PowerShell version of kraken.py, with the same commands, order files,
    accounts.json and log.

.DESCRIPTION
    Prepares, checks and (only when you say so) places Kraken orders from
    plain-text order files, and shows balances, orders, trades and
    withdrawals.

    Dry-run is always the default: "place" and "withdraw" check everything
    and change nothing unless you add --live, and --live still asks you to
    type CONFIRM (orders) or the last 6 characters of the address
    (withdrawals) before anything real happens. Every real order, cancel
    and withdrawal is recorded in logs/trade_log.jsonl.

    API keys come from 1Password or from the .env file, as accounts.json
    says. They are never printed, logged or saved.

    Run "./Kraken.ps1 help" for the list of commands, or
    "./Kraken.ps1 COMMAND --help" for one command's options. Every
    function inside the script also has its own help (see NOTES).

    See CLAUDE.md for the standard workflow and safety rules, README.md for
    an overview, and SETUP.md for first-time setup.

.EXAMPLE
    PS> ./Kraken.ps1 balance --account main

    Shows the non-zero balances of the "main" account.

.EXAMPLE
    PS> ./Kraken.ps1 split ladder --pair SOLUSD --side buy --total-volume 10 --levels 5 --price-start 95 --price-end 75 --oflags post --account main -o orders/2026-12-05_main_SOLUSD_buy-ladder.json

    Writes an order file with five post-only buys of 2 SOL from 95 down
    to 75. Places nothing.

.EXAMPLE
    PS> ./Kraken.ps1 place orders/2026-12-05_main_SOLUSD_buy-ladder.json --account main

    Dry-run: local checks plus Kraken's own check (validate=true) for
    every order. Places nothing, and prints the --live command to use next.

.EXAMPLE
    PS> ./Kraken.ps1 place orders/2026-12-05_main_SOLUSD_buy-ladder.json --account main --live

    Places the orders for real after you type CONFIRM.

.EXAMPLE
    PS> ./Kraken.ps1 accounts

    Shows where each account's keys come from, never the keys themselves.

.NOTES
    Running it:
      Mac or Linux:  pwsh ./Kraken.ps1 COMMAND ...
      Windows:       open PowerShell in this folder, then
                     PS> ./Kraken.ps1 COMMAND ...

    Reading the help of the functions inside the script: open a NEW
    PowerShell window in this folder and run

      PS> . ./Kraken.ps1
      PS> Get-Help Invoke-Place -Full

    The first line (a dot, a space, then the script) loads the functions
    without running any command. Use a new window because loading also
    switches that window to this script's strict error settings. To list
    every function in the script:

      PS> Get-ChildItem function: | Where-Object { $_.ScriptBlock.File -like '*Kraken.ps1' }

    Exit codes: 0 success, 1 a check failed or Kraken refused, 2 the
    command was typed wrong.
#>

# =============================================================================
# READ THIS FIRST: how this script is organized (no programming knowledge
# needed)
# =============================================================================
#
# Lines starting with "#" are comments: notes for people, ignored by the
# computer.
#
# How to run it:
#   Mac or Linux (PowerShell 7, "pwsh"), from a terminal in this folder:
#       pwsh ./Kraken.ps1 balance --account main
#   Windows, from a PowerShell window in this folder:
#       .\Kraken.ps1 balance --account main
#   If Windows says running scripts is disabled, run this once:
#       Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
#   and if the folder came from a downloaded ZIP, also once:
#       Unblock-File .\Kraken.ps1
#
# The first word after Kraken.ps1 ("balance") is the COMMAND. Everything
# after it is an OPTION for that command. Options are written exactly as for
# kraken.py (--account main, --live, ...). Single-dash forms such as
# -Account main also work.
#
# What happens when you run it:
#   1. The last line of this file calls Main.
#   2. Main (in the "Commands and options" section at the end) reads the
#      command and options you typed, checks them, and hands them to the
#      matching function whose name starts with "Invoke-". For example,
#      "balance" runs Invoke-Balance.
#   3. That function does the work: asks Kraken for data, prints a table,
#      writes an order file, and so on.
#
# A "function" is a named list of steps. It starts with "function Name {"
# and its steps are the lines inside the curly braces. Words starting with
# "$" are named values ("variables"), e.g. $a.account is the --account you
# typed.
#
# Sections of this file, top to bottom:
#   Setup ................. settings, file locations, allowed order fields
#   Small helpers ......... exact number handling, printing, stopping safely
#   Talking to Kraken ..... signed requests over HTTPS
#   Accounts .............. fetches the API key for the --account you named,
#                           from 1Password or from the .env file
#   Market data helpers ... public lookups: pair rules (minimums, decimals),
#                           prices
#   Read-only commands .... accounts, balance, ticker, pair-info, open-orders,
#                           closed-orders, trades
#   Order-file checks ..... reads an orders/*.json file, rejects anything
#                           malformed
#   Preflight ............. local safety checks before anything goes to Kraken
#   place ................. dry-run (the default) or live order placement
#   split ................. builds order files (ladder / chunk / iceberg);
#                           never trades
#   Withdrawals ........... saved addresses, dry-run or live withdrawal, status
#   cancel / cancel-all ... cancels orders (always asks you to confirm first)
#   Commands and options .. defines every command and option, starts everything
#
# The safety model, all in one place:
#   * Every command that touches an account needs --account. There is no
#     default, so you can never act on the wrong account by forgetting it.
#   * "place" and "withdraw" are DRY-RUNS unless you add --live. A dry-run
#     checks everything and changes nothing.
#   * Even with --live, the script stops and asks you to type CONFIRM
#     (orders) or the last 6 characters of the address (withdrawals).
#   * Every real order, cancel and withdrawal is added as one line to
#     logs/trade_log.jsonl, a permanent record shared with kraken.py.
#   * Prices and volumes use [decimal] (exact decimal math, like a
#     calculator), never floating point, and are always read and written
#     with a "." decimal point whatever your computer's region settings.
# =============================================================================

# =============================================================================
# A WALK THROUGH ONE COMMAND, start to finish
# =============================================================================
# Following "./Kraken.ps1 place orders/x.json --account main" through the
# file shows how the pieces fit together. Function names are in brackets;
# each has its own help with the details.
#
#   1. The last line of the file runs [Main] with the words you typed.
#   2. [Main] turns them into plain text [ConvertTo-Token], sees the command
#      "place", and checks the options against the rules for "place" in
#      $Commands [Read-CommandLine]. A typing mistake stops here (exit 2).
#   3. [Main] runs the function listed for "place": [Invoke-Place].
#   4. [Invoke-Place] gets a connection for "main" [Get-Api]: it prints the
#      account banner, then fetches the keys from 1Password
#      [Read-From1Password] or .env [Import-DotEnv].
#   5. It reads and checks the order file [Read-OrderFile]: right account,
#      known fields, quoted numbers, right price fields for each order type.
#   6. It runs the preflight [Invoke-Preflight]: pair rules [Get-PairInfo],
#      current prices [Get-LastPrice], balances, minimums and decimals.
#   7. Without --live: it shows the orders [Show-Orders] and has Kraken check
#      each one without placing it [Invoke-Validate]. Done; nothing placed.
#      With --live: it shows the orders, then [Invoke-PlaceLive] asks for
#      CONFIRM and sends them one by one, writing each to the log
#      [Write-TradeLog], and prints a summary [Show-PlaceSummary].
#   Every request to Kraken goes through [Invoke-KrakenPublic] (market data,
#   no key) or [Invoke-KrakenPrivate] (signed with your key), and both use
#   [Invoke-KrakenHttp], the one place that touches the network.
#   Any failed check calls [Stop-WithError], which prints "ABORTED: ..." and
#   ends the script immediately (exit 1).

# =============================================================================
# HOW TO READ POWERSHELL: a short guide to the notation in this file
# =============================================================================
#   # text              A comment: a note for people, ignored by PowerShell.
#   <# ... #>           A comment spanning several lines. One that starts with
#                       .SYNOPSIS just inside a function is that function's
#                       help (what Get-Help shows).
#
#   $name               A variable: a named value. $a.account is the field
#                       "account" inside $a. $a.'total-volume' is the same
#                       with a name containing a dash.
#   $script:name        A variable shared by the whole script, not just one
#                       function.
#   $null, $true, $false  "Nothing", yes, no.
#
#   'text'              Text, taken literally.
#   "text"              Text where $name and $( ... ) are replaced by their
#                       values: "Hi $name" -> "Hi Matt". "${label}:" uses
#                       braces so the ":" isn't read as part of the name.
#                       Inside double quotes a backtick escapes the next
#                       character: `" is a quote mark, `n starts a new line.
#
#   @(a, b, c)          A list (an "array"). @() is an empty list. Putting
#                       @( ... ) around something guarantees a list comes
#                       back, even if it has 0 or 1 items.
#   @{ k = v; k2 = v2 } A table of name -> value pairs (a "hashtable").
#                       $t['k'] or $t.k reads a value.
#   [ordered]@{ ... }   The same, but it keeps the order things were added.
#   [pscustomobject]@{ } An object with named fields, built from a table.
#
#   [decimal]x          Convert x to that type: [decimal] exact decimal
#                       number, [int] whole number, [long] big whole number,
#                       [double] approximate number, [string] text,
#                       [bool] yes/no, [string[]] list of text.
#   [Type]::Name        Use something built into .NET, the library PowerShell
#                       runs on: [Math]::Round(...), [IO.File]::ReadAllText().
#   [Type]::new(...)    Create a new object of that type, e.g. an empty list.
#   [ref]$x             Lets a .NET method fill in $x (used by TryParse: "try
#                       to read this text as a number and put it in $x").
#
#   -eq -ne             Equal, not equal.
#   -lt -le -gt -ge     Less than, less or equal, greater, greater or equal.
#   -contains -notcontains   Is this item in that list?
#   -ceq -cne -ccontains -cnotcontains   The same, but upper/lower case must
#                       match too (the plain versions ignore case).
#   -match -notmatch    Does the text fit a pattern?
#   -and -or -not       Logic. -bor combines on/off settings.
#   -is -isnot          Is this value of that type?
#   -f                  Fill values into a template: '{0} has {1}' -f 'a', 3.
#                       {0,-12} = left-aligned in 12 columns, {1,24} = right-
#                       aligned in 24. This is how the tables line up.
#
#   Name arg1 arg2      Call a function. Arguments are separated by SPACES,
#                       not commas. -Name value passes a named argument;
#                       -Switch alone turns an option on.
#   ( Name arg )        Run a call first and use its result as an argument:
#                       Format-Plain (Get-PowerOfTen 3).
#   $( ... )            The same inside double-quoted text.
#   & $name args        Run the command whose name is stored in $name.
#
#   a | b               A pipeline: everything coming out of a is handed to b,
#                       one item at a time. Inside { } in a pipeline, $_ is
#                       the current item:
#                         Where-Object { $_ -gt 0 }   keep only matching items
#                         ForEach-Object { ... }      do something with each
#                         Sort-Object / Select-Object sort / pick items
#
#   if (...) { } elseif (...) { } else { }   Decisions.
#   foreach ($x in $list) { }   Do the steps once for each item in a list.
#   for ($i = 0; $i -lt 5; $i++) { }   Count $i from 0 to 4 ($i++ adds 1).
#   while (...) { }     Repeat while something is true.
#   continue / break    Skip to the loop's next round / leave the loop.
#
#   return $x           Hand $x back to whoever called the function.
#                       PowerShell note: ANY value a line produces and doesn't
#                       store is also handed back. "$null = ..." throws a value
#                       away on purpose so that doesn't happen.
#   return ,$list       The leading comma hands a list back as one list.
#                       Without it, PowerShell unpacks lists as they leave a
#                       function (a one-item list would come back as the
#                       item).
#   $x, $y = (two values)   Put the first value in $x and the second in $y.
#
#   try { } catch { }   Run something; if it fails, run the catch part instead.
#                       catch [SomeType] only catches that kind of failure.
#   throw x             Fail on purpose, with x describing what went wrong.
#   exit 1              End the whole script now. 0 = success, 1 = a check
#                       failed, 2 = the command was typed wrong.
#
#   ` at a line's end   (a backtick) The command continues on the next line.
#   class Name : Base { }   Define a new type of object based on an existing
#                       one (used once, for the network error type).
# =============================================================================

# --- Setup ---------------------------------------------------------------------

# Stop on any unexpected error instead of carrying on, and complain about
# misspelled variable names.
Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'

# Older Windows PowerShell (5.1) may not offer the modern encryption Kraken
# requires (TLS 1.2) unless asked. Harmless elsewhere.
try {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

# File locations, all inside the folder this script lives in:
#   accounts.json            which accounts exist and where their keys are
#   logs/trade_log.jsonl     permanent record of every live action
$ScriptDir    = $PSScriptRoot
$AccountsFile = Join-Path $ScriptDir 'accounts.json'
$LogFile      = Join-Path (Join-Path $ScriptDir 'logs') 'trade_log.jsonl'

# Kraken's web address. KRAKEN_TRADES_TEST_API_URL can point it at a test
# server on THIS computer only (see Main); nothing else can change it.
$script:ApiBase = 'https://api.kraken.com'

# Numbers are always read and written the same way ("1234.5"), whatever the
# computer's region settings say.
$Inv        = [Globalization.CultureInfo]::InvariantCulture
$FloatStyle = [Globalization.NumberStyles]::Float

# A few symbols for the printed output, written as character codes so this
# file stays plain text that every PowerShell version reads correctly.
$EM     = [string][char]0x2014   # long dash
$CHECK  = [string][char]0x2713   # check mark
$CROSS  = [string][char]0x2717   # cross
$WARN   = [string][char]0x26A0   # warning sign
$APPROX = [string][char]0x2248   # "approximately"
$GE     = [string][char]0x2265   # "at least"

# Kraken AddOrder parameters we allow in order files. Anything else aborts:
# a typo like "pricee" must never be silently dropped on the way to the API.
#
# What each field means:
#   label        your own note for the order; never sent to Kraken
#   pair         the market, e.g. XBTUSD = Bitcoin priced in US dollars
#   type         "buy" or "sell"
#   ordertype    limit, market, stop-loss, ... (see $OrdertypePrices below)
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
# $RequiredOrderKeys are the four fields every order must have.
$AllowedOrderKeys = @('label', 'pair', 'type', 'ordertype', 'price', 'price2',
                      'volume', 'displayvol', 'oflags', 'trigger', 'timeinforce')
$RequiredOrderKeys = @('pair', 'type', 'ordertype', 'volume')

# For each order type: which price fields it MUST have and which it must NOT
# have. A "limit" order needs a price and must not have price2. A "market"
# order takes no price at all because it fills at whatever the market price
# is. The "*-limit" types need both: price is the trigger, price2 the limit.
$OrdertypePrices = @{
    'market'              = @{ Required = @();                  Forbidden = @('price', 'price2') }
    'limit'               = @{ Required = @('price');           Forbidden = @('price2') }
    'stop-loss'           = @{ Required = @('price');           Forbidden = @('price2') }
    'take-profit'         = @{ Required = @('price');           Forbidden = @('price2') }
    'trailing-stop'       = @{ Required = @('price');           Forbidden = @('price2') }
    'stop-loss-limit'     = @{ Required = @('price', 'price2'); Forbidden = @() }
    'take-profit-limit'   = @{ Required = @('price', 'price2'); Forbidden = @() }
    'trailing-stop-limit' = @{ Required = @('price', 'price2'); Forbidden = @() }
}
# The same names in alphabetical order, matched exactly (lowercase).
$OrdertypeNames = @('limit', 'market', 'stop-loss', 'stop-loss-limit', 'take-profit',
                    'take-profit-limit', 'trailing-stop', 'trailing-stop-limit')

# A price starting with one of these is RELATIVE (an offset from the market,
# e.g. "+5%" or "-100"), not a fixed price. Kraken checks those itself.
$RelativePricePrefixes = @('+', '-', '#')

# Kraken returns at most 50 closed orders or trades per request, and each
# request uses up part of a rate limit. --count is capped so the paging stays
# well inside it.
$MaxHistoryCount = 200

# Defaults for the 1Password field names, and how long to wait for 1Password
# (it may be waiting for you to approve an unlock prompt).
$OpDefaultKeyField    = 'api_key'
$OpDefaultSecretField = 'private_key'
$OpTimeoutSeconds     = 120

# The command exactly as typed, recorded in generated order files.
$script:CommandLine = ''

# The last "nonce" sent to Kraken. Every private request carries a number
# that must be larger than the one before (it stops replayed requests).
$script:LastNonce = [long]0

# A network failure (no connection, timeout, garbled reply) gets its own
# error type, so the live order and withdrawal steps can tell it apart from
# Kraken saying "no".
# PowerShell: 'class A : B' defines a new type A based on B. Here A is an
# error type based on .NET's general System.Exception, and the line inside
# says how to create one: with a message, passed on to the base type.
class KrakenNetworkException : System.Exception {
    KrakenNetworkException([string]$message) : base($message) { }
}


# =============================================================================
# Small helpers used everywhere
# =============================================================================
#   Say               print one line
#   Stop-WithError    print "ABORTED: <reason>" and stop the whole script at
#                     once. Every safety check uses it, so a failed check can
#                     never fall through and carry on.
#   Get-Field         read one named value from Kraken's reply or a JSON file,
#                     with a fallback if it is missing
#   Get-Entries       list the name/value pairs inside a reply or JSON object
#   ConvertTo-Number  turn text such as "0.25" into an exact number, or abort
#                     with a clear message if it isn't one
#   Get-DecimalPlaces how many decimal places a number really uses, ignoring
#                     trailing zeros: "100.50" -> 1, "0.0100" -> 2, "5" -> 0

function Say([string]$text = '') {
    <#
    .SYNOPSIS
        Prints one line of text on the screen.
    .DESCRIPTION
        Every message this script shows goes through Say, so there
        is one place that decides how text reaches the screen. It
        uses Write-Host, which always prints straight to the window
        and never becomes a "return value" of the function that
        called it.
    .PARAMETER text
        The text to print. Leave it out to print an empty line.
    .OUTPUTS
        Nothing. The text goes to the screen.
    .EXAMPLE
        PS> Say 'Pre-flight PASSED.'

        Prints: Pre-flight PASSED.
    .EXAMPLE
        PS> Say

        Prints an empty line.
    #>
    Write-Host $text
}

function Stop-WithError([string]$message) {
    <#
    .SYNOPSIS
        Prints "ABORTED: <reason>" and stops the whole script
        immediately.
    .DESCRIPTION
        Every safety check in the script calls this when something
        is wrong. Because it ends the script on the spot ("exit 1"),
        a failed check can never fall through and let the next step
        run. The exit code 1 tells whatever started the script (a
        terminal, another script, Claude) that it failed.
    .PARAMETER message
        The reason, in plain English, shown after "ABORTED:".
    .OUTPUTS
        Nothing. The script ends with exit code 1.
    .EXAMPLE
        PS> Stop-WithError 'Order file not found: orders/x.json'

        Prints an empty line, then "ABORTED: Order file not found:
        orders/x.json", and ends the script.
    .NOTES
        Exiting is deliberate: no caller ever has to remember to
        check a result.
    #>
    Write-Host ''
    Write-Host "ABORTED: $message"
    exit 1
}

function Get-UtcNow {
    <#
    .SYNOPSIS
        Returns the current time in UTC as text, e.g.
        2026-12-05T14:03:00Z.
    .DESCRIPTION
        Used for timestamps in the trade log and in generated order
        files. UTC ("Z" at the end) is the same everywhere in the
        world, so log lines from different computers sort correctly.
        The format matches kraken.py's.
    .OUTPUTS
        [string] Year-month-day, "T", hours:minutes:seconds, "Z".
    .EXAMPLE
        PS> Get-UtcNow

        Returns something like 2026-12-05T14:03:00Z.
    #>
    return [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $Inv)
}

function Test-Field($obj, [string]$name) {
    <#
    .SYNOPSIS
        Checks whether an object or table has a field with the given
        name.
    .DESCRIPTION
        Kraken's replies and JSON files arrive as objects with named
        fields. A field that is present but empty is different from
        a field that is missing, and some checks (for example "does
        this account have a 1password block?") need to know which.
        This works for both kinds of container the script uses:
        objects read from JSON, and tables (hashtables) the script
        builds itself.
    .PARAMETER obj
        The object or table to look in. $null is allowed and simply
        has no fields.
    .PARAMETER name
        The field name to look for, e.g. 'error' or '1password'.
    .OUTPUTS
        [bool] $true if the field exists (even if its value is
        empty), otherwise $false.
    .EXAMPLE
        PS> Test-Field $acct '1password'

        $true if that account's entry in accounts.json has a
        1password block.
    #>
    if ($null -eq $obj) { return $false }
    if ($obj -is [System.Collections.IDictionary]) { return $obj.Contains($name) }
    return $null -ne $obj.PSObject.Properties[$name]
}

function Get-Field($obj, [string]$name, $default = $null) {
    <#
    .SYNOPSIS
        Reads one named field from an object or table, with a
        fallback if it is missing.
    .DESCRIPTION
        The safe way to read Kraken's replies and JSON files: asking
        for a field that isn't there returns the fallback instead of
        failing.

        PowerShell note: when a function hands back a list,
        PowerShell "unpacks" it, so a list with one item comes back
        as just that item. Wherever the script expects a list
        (Kraken's error list, a list of txids), it writes
        @(Get-Field ...) so that the result is always a list.
    .PARAMETER obj
        The object or table to read from. $null is allowed.
    .PARAMETER name
        The field name, e.g. 'result' or 'ordermin'.
    .PARAMETER default
        What to return when the field is missing. $null if left out.
    .OUTPUTS
        The field's value, or the fallback.
    .EXAMPLE
        PS> Get-Field $info 'costmin' 'n/a'

        Returns the pair's minimum order cost, or 'n/a' if Kraken
        didn't send one.
    .EXAMPLE
        PS> @(Get-Field $resp 'error' @())

        Kraken's error list, always as a list (empty when there were
        no errors).
    #>
    if (-not (Test-Field $obj $name)) { return $default }
    if ($obj -is [System.Collections.IDictionary]) { return $obj[$name] }
    return $obj.PSObject.Properties[$name].Value
}

function Get-Entries($obj) {
    <#
    .SYNOPSIS
        Lists the name/value pairs inside an object or table, in
        their original order.
    .DESCRIPTION
        Many Kraken replies are "name -> details" collections, for
        example open orders keyed by order ID, or balances keyed by
        asset code. This turns one into a list of small items, each
        with a .Key (the name) and a .Value (the details), so the
        rest of the script can loop over them the same way whatever
        their source.
    .PARAMETER obj
        An object read from JSON, or a table. $null gives an empty
        list.
    .OUTPUTS
        A list of items with .Key and .Value.
    .EXAMPLE
        PS> foreach ($e in (Get-Entries $resp.result)) { Say $e.Key }

        Prints every name in Kraken's result, e.g. each asset code
        of a balance reply.
    #>
    # An empty list that can grow. ::new() creates it; .Add(x) appends to it.
    $list = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $obj) { return ,$list }
    if ($obj -is [System.Collections.IDictionary]) {
        foreach ($k in $obj.Keys) { $list.Add([pscustomobject]@{ Key = [string]$k; Value = $obj[$k] }) }
    # Objects read from JSON: .PSObject.Properties lists their fields in order.
    } elseif ($obj -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $obj.PSObject.Properties) { $list.Add([pscustomobject]@{ Key = $p.Name; Value = $p.Value }) }
    }
    # The comma keeps the list a list on the way out (see the reading guide).
    return ,$list
}

function Get-SortedText($items) {
    <#
    .SYNOPSIS
        Sorts text letter by letter (A-Z before a-z), exactly like
        kraken.py.
    .DESCRIPTION
        PowerShell's normal sorting follows the computer's language
        rules, which can differ from machine to machine. This sorts
        by the raw character codes instead, so the order of pairs,
        assets and account names is the same everywhere and
        identical to kraken.py's output.
    .PARAMETER items
        The text items to sort (any list).
    .OUTPUTS
        [string[]] A new, sorted list.
    .EXAMPLE
        PS> Get-SortedText @('XRPUSD', 'SOLUSD', 'XBTUSD')

        Returns SOLUSD, XBTUSD, XRPUSD.
    #>
    $arr = [string[]]@($items)
    [Array]::Sort($arr, [StringComparer]::Ordinal)
    return ,$arr
}

function Format-TextList($items) {
    <#
    .SYNOPSIS
        Formats a list the way kraken.py prints it: ['first',
        'second'].
    .DESCRIPTION
        Used to show Kraken's error lists and lists of field names
        in messages, so both scripts print identical messages.
    .PARAMETER items
        The items to show.
    .OUTPUTS
        [string] For example ['EOrder:Insufficient funds'], or []
        for an empty list.
    .EXAMPLE
        PS> Format-TextList @('EOrder:Insufficient funds')

        Returns ['EOrder:Insufficient funds'].
    #>
    $all = @($items)
    if ($all.Count -eq 0) { return '[]' }
    return "['" + ($all -join "', '") + "']"
}

function ConvertTo-Dec($value) {
    <#
    .SYNOPSIS
        Turns a trusted number (from Kraken, or text checked
        earlier) into an exact [decimal].
    .DESCRIPTION
        [decimal] is an exact decimal number type: 0.1 + 0.2 is
        exactly 0.3, unlike the "floating point" numbers most
        programs use. Every price, volume and balance in this script
        is a [decimal].

        The text is always read with "." as the decimal point,
        whatever the computer's region settings, so "1.5" can never
        be misread as 15.

        Use this only for values that are already known to be
        numbers. For anything you typed or anything from an order
        file, use ConvertTo-Number, which explains the problem
        instead of failing with a technical error.
    .PARAMETER value
        Text such as "0.25" or "1E-5", or a number.
    .OUTPUTS
        [decimal]
    .EXAMPLE
        PS> ConvertTo-Dec '2621094.56909206'

        Returns the exact number 2621094.56909206.
    #>
    if ($value -is [decimal]) { return $value }
    if ($value -is [double] -or $value -is [single]) { $value = $value.ToString('R', $Inv) }
    return [decimal]::Parse(([string]$value).Trim(), $FloatStyle, $Inv)
}

function ConvertTo-Number($value, [string]$what, [switch]$Positive) {
    <#
    .SYNOPSIS
        Turns text you typed (or from an order file) into an exact
        number, or aborts with a clear message.
    .DESCRIPTION
        The friendly, checked version of ConvertTo-Dec. "abc", "NaN"
        or an empty value stop the script with a plain message such
        as "ABORTED: --price 'abc' is not a number" instead of a
        technical error. With -Positive it also requires the number
        to be above zero, which is what volumes and prices need.
    .PARAMETER value
        The text to convert, e.g. "0.25".
    .PARAMETER what
        How to name the value in an error message, e.g.
        '--total-volume' or 'L1: volume'.
    .PARAMETER Positive
        Also require the number to be greater than zero.
    .OUTPUTS
        [decimal] The number. (If it isn't valid, the script stops
        instead.)
    .EXAMPLE
        PS> ConvertTo-Number '10' '--total-volume' -Positive

        Returns 10.
    .EXAMPLE
        PS> ConvertTo-Number '0' '--total-volume' -Positive

        Stops with: ABORTED: --total-volume must be greater than
        zero (got '0').
    #>
    $number = [decimal]0
    $text = ([string]$value).Trim()
    # TryParse tries to read the text as a number with "." as the decimal
    # point ($Inv). It answers yes/no, and on yes fills in $number ([ref]).
    if (-not [decimal]::TryParse($text, $FloatStyle, $Inv, [ref]$number)) {
        Stop-WithError "$what '$value' is not a number"
    }
    if ($Positive -and $number -le 0) {
        Stop-WithError "$what must be greater than zero (got '$value')"
    }
    return $number
}

function Get-DecimalPlaces($value) {
    <#
    .SYNOPSIS
        Counts the decimal places a number really uses, ignoring
        trailing zeros.
    .DESCRIPTION
        Kraken limits how many decimals a price or volume may have
        (see pair-info). "100.50" really uses 1 decimal place,
        because the trailing 0 changes nothing, so it is accepted on
        a 1-decimal pair. kraken.py uses the same rule.
    .PARAMETER value
        A number or number text.
    .OUTPUTS
        [int] The count.
    .EXAMPLE
        PS> Get-DecimalPlaces '100.50'

        Returns 1.
    .EXAMPLE
        PS> Get-DecimalPlaces '0.0100'

        Returns 2.
    .EXAMPLE
        PS> Get-DecimalPlaces '5'

        Returns 0.
    #>
    $text = (ConvertTo-Dec $value).ToString($Inv)
    # Drop trailing zeros (and a dot left alone at the end), then count what
    # remains after the dot.
    if ($text.Contains('.')) { $text = $text.TrimEnd('0').TrimEnd('.') }
    $dot = $text.IndexOf('.')
    if ($dot -lt 0) { return 0 }
    return $text.Length - $dot - 1
}

function Format-Plain([decimal]$d) {
    <#
    .SYNOPSIS
        Writes a number as plain text with a "." decimal point,
        keeping its decimals as they are.
    .DESCRIPTION
        The [decimal] type remembers how many decimals a number was
        written with, so 1.50 stays "1.50". This is how numbers are
        written into order files and sent to Kraken.
    .PARAMETER d
        The number.
    .OUTPUTS
        [string]
    .EXAMPLE
        PS> Format-Plain ([decimal]'1.50')

        Returns 1.50.
    #>
    return $d.ToString($Inv)
}

function Format-Thousands([decimal]$d) {
    <#
    .SYNOPSIS
        Writes a number with thousands separators, keeping its
        decimals: 81513340.87000 -> 81,513,340.87000.
    .DESCRIPTION
        Used for balances and totals on screen. The decimals are
        kept exactly as Kraken sent them, matching kraken.py's
        output.
    .PARAMETER d
        The number.
    .OUTPUTS
        [string]
    .EXAMPLE
        PS> Format-Thousands ([decimal]'81513340.87000')

        Returns 81,513,340.87000.
    #>
    $text = $d.ToString($Inv)
    $sign = ''
    if ($text.StartsWith('-')) { $sign = '-'; $text = $text.Substring(1) }
    $parts = $text.Split('.')
    $whole = [decimal]::Parse($parts[0], $Inv).ToString('#,0', $Inv)
    if ($parts.Count -gt 1) { return "$sign$whole.$($parts[1])" }
    return "$sign$whole"
}

function Format-Fixed([decimal]$d, [int]$decimals) {
    <#
    .SYNOPSIS
        Writes a number with exactly the given number of decimals:
        (95, 2) -> "95.00".
    .DESCRIPTION
        Used where Kraken expects a fixed number of decimals, such
        as ladder prices on a 2-decimal pair. The number should
        already be rounded (see Get-QuantizedPrice and
        Get-QuantizedDown).
    .PARAMETER d
        The number.
    .PARAMETER decimals
        How many decimals to show.
    .OUTPUTS
        [string]
    .EXAMPLE
        PS> Format-Fixed ([decimal]95) 2

        Returns 95.00.
    #>
    return $d.ToString("F$decimals", $Inv)
}

function Get-PowerOfTen([int]$n) {
    <#
    .SYNOPSIS
        Returns 10 to the power N as an exact number: 3 -> 1000.
    .DESCRIPTION
        Used to round to a given number of decimal places without
        any floating-point error.
    .PARAMETER n
        The power (0 or more).
    .OUTPUTS
        [decimal]
    .EXAMPLE
        PS> Get-PowerOfTen 8

        Returns 100000000.
    #>
    return [decimal]::Parse('1' + ('0' * $n), $Inv)
}

function Get-QuantizedDown([decimal]$value, [int]$decimals) {
    <#
    .SYNOPSIS
        Rounds a number DOWN to the given number of decimals:
        0.123456789 -> 0.12345678 (8 decimals).
    .DESCRIPTION
        Used when splitting a volume: rounding each piece down
        guarantees the pieces never add up to MORE than the total.
        Get-AllocatedVolumes then hands out the small leftover so
        the sum is exact.
    .PARAMETER value
        The number to round.
    .PARAMETER decimals
        How many decimals to keep.
    .OUTPUTS
        [decimal]
    .EXAMPLE
        PS> Get-QuantizedDown ([decimal]'0.123456789') 8

        Returns 0.12345678.
    #>
    $scale = Get-PowerOfTen $decimals
    return [decimal]::Truncate($value * $scale) / $scale
}

function Get-QuantizedPrice([decimal]$value, [int]$decimals) {
    <#
    .SYNOPSIS
        Rounds a number to the nearest value with the given
        decimals; an exact tie goes to the even digit.
    .DESCRIPTION
        Used for ladder prices and derived limit prices (price2).
        Ties go to the even digit ("banker's rounding"), the same
        rule kraken.py uses, so both scripts produce identical order
        files: 60.005 -> 60.00 and 60.015 -> 60.02 at 2 decimals.
    .PARAMETER value
        The number to round.
    .PARAMETER decimals
        How many decimals to keep.
    .OUTPUTS
        [decimal]
    .EXAMPLE
        PS> Get-QuantizedPrice ([decimal]'97.125') 2

        Returns 97.12 (a tie, so it goes to the even 2).
    #>
    return [Math]::Round($value, $decimals, [MidpointRounding]::ToEven)
}

function Test-RelativePrice([string]$price) {
    <#
    .SYNOPSIS
        Checks whether a price is RELATIVE (starts with +, - or #)
        rather than a fixed price.
    .DESCRIPTION
        Kraken lets some prices be offsets from the market, such as
        "+5%" for a trailing stop. Those are not plain numbers, so
        the decimal-place and "is it a number" checks skip them and
        Kraken checks them itself during the dry-run.
    .PARAMETER price
        The price text from an order.
    .OUTPUTS
        [bool]
    .EXAMPLE
        PS> Test-RelativePrice '+5%'

        Returns $true.
    .EXAMPLE
        PS> Test-RelativePrice '95.00'

        Returns $false.
    #>
    foreach ($prefix in $RelativePricePrefixes) {
        if ($price.StartsWith($prefix)) { return $true }
    }
    return $false
}

function Read-Answer([string]$prompt) {
    <#
    .SYNOPSIS
        Asks a question and reads one line typed by you.
    .DESCRIPTION
        Used for the safety confirmations (CONFIRM, y/N, the last 6
        characters of an address). If nothing can be read, for
        example because no keyboard is attached or the input ended,
        the answer is empty, which every caller treats as "no". So a
        missing answer can never confirm anything.
    .PARAMETER prompt
        The question, shown without a line break so you type right
        after it.
    .OUTPUTS
        [string] What was typed (without the Enter), or an empty
        string.
    .EXAMPLE
        PS> $answer = Read-Answer 'Type CONFIRM to continue: '

        Waits for you to type a line and press Enter.
    #>
    Write-Host -NoNewline $prompt
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { Write-Host ''; return '' }
    return $line
}


# =============================================================================
# Talking to Kraken
# =============================================================================
# Public requests (prices, pair rules) need no key. Private requests
# (balances, orders, withdrawals) are "signed": the request, a fresh nonce
# and your Private Key are combined into a signature (HMAC-SHA512), so
# Kraken knows the request is yours and wasn't altered or replayed. This is
# the same signing kraken.py's krakenex library does. The Private Key itself
# is never sent.

function Get-Nonce {
    <#
    .SYNOPSIS
        Returns a number that only ever goes up, for signing private
        requests.
    .DESCRIPTION
        Kraken requires every private request to carry a "nonce": a
        number larger than the one in the previous request made with
        the same key. That stops anyone from replaying an old
        request. This uses the current time in milliseconds (the
        same kind of number kraken.py uses), nudged up by one if two
        requests happen in the same millisecond.
    .OUTPUTS
        [long] The nonce.
    .EXAMPLE
        PS> Get-Nonce

        Returns something like 1764943380123.
    .NOTES
        If Kraken ever answers "EAPI:Invalid nonce", another program
        used the same key at the same instant. Wait a few seconds
        and try again.
    #>
    $n = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    # $script:LastNonce lives for the whole run, so it remembers the previous
    # request's nonce between calls to this function.
    if ($n -le $script:LastNonce) { $n = $script:LastNonce + 1 }
    $script:LastNonce = $n
    return $n
}

function ConvertTo-FormBody($params) {
    <#
    .SYNOPSIS
        Turns name/value pairs into the "a=1&b=2" text Kraken
        expects in a request.
    .DESCRIPTION
        Every value is "percent-encoded" so that spaces and symbols
        survive the trip, e.g. "My Ledger" becomes "My%20Ledger".
        Kraken decodes it back.
    .PARAMETER params
        A table of names and values, in the order to send them.
        $null gives empty text.
    .OUTPUTS
        [string]
    .EXAMPLE
        PS> ConvertTo-FormBody ([ordered]@{ pair = 'SOLUSD'; count = '5' })

        Returns pair=SOLUSD&count=5.
    #>
    if ($null -eq $params) { return '' }
    # Everything the loop produces (one "name=value" per pair) is collected
    # into $parts, which is then joined with "&".
    $parts = foreach ($k in $params.Keys) {
        [Uri]::EscapeDataString([string]$k) + '=' + [Uri]::EscapeDataString([string]$params[$k])
    }
    return (@($parts) -join '&')
}

function Invoke-KrakenHttp([string]$uri, [string]$body, [hashtable]$headers) {
    <#
    .SYNOPSIS
        Sends one request to Kraken over HTTPS and returns Kraken's
        reply.
    .DESCRIPTION
        The single place where the script talks to the network.
        Kraken answers with JSON, which PowerShell turns into an
        object with an "error" field and a "result" field.

        If no proper reply arrives (no internet connection, a
        timeout after 30 seconds, or an error page instead of JSON),
        it raises a KrakenNetworkException. That special error type
        lets the live-order and withdrawal steps tell "the
        connection dropped, so we don't know what happened" apart
        from "Kraken said no".
    .PARAMETER uri
        The full web address, e.g.
        https://api.kraken.com/0/public/Ticker.
    .PARAMETER body
        The request content, from ConvertTo-FormBody.
    .PARAMETER headers
        Extra request headers. For private requests: the API key and
        signature.
    .OUTPUTS
        Kraken's reply: an object with an error list and a result.
    .EXAMPLE
        PS> Invoke-KrakenHttp 'https://api.kraken.com/0/public/Time' '' @{}

        Returns Kraken's server time reply.
    #>
    try {
        # Invoke-RestMethod sends the request and turns Kraken's JSON answer into
        # an object. The backtick (`) at the end of a line continues the command
        # on the next line. -TimeoutSec 30 gives up after 30 seconds.
        $resp = Invoke-RestMethod -Method Post -Uri $uri -Body $body -Headers $headers `
            -ContentType 'application/x-www-form-urlencoded' -UserAgent 'kraken-trades-ps/1.0' `
            -TimeoutSec 30 -UseBasicParsing
    } catch {
        # Inside catch, $_ is the failure that happened. Re-raise it as our own
        # network error type, keeping its message.
        throw [KrakenNetworkException]::new($_.Exception.Message)
    }
    if ($null -eq $resp -or $resp -is [string]) {
        throw [KrakenNetworkException]::new('Kraken sent a reply that could not be read')
    }
    return $resp
}

function Invoke-KrakenPublic([string]$method, $params = $null) {
    <#
    .SYNOPSIS
        Calls one of Kraken's public endpoints (no account or key
        needed).
    .DESCRIPTION
        Public endpoints give market data anyone can see: prices
        (Ticker), pair rules (AssetPairs) and asset names (Assets).
        Nothing about your account is sent.
    .PARAMETER method
        The endpoint name, e.g. 'Ticker' or 'AssetPairs'.
    .PARAMETER params
        Optional request values, e.g. [ordered]@{ pair = 'SOLUSD' }.
    .OUTPUTS
        Kraken's reply (see Invoke-KrakenHttp).
    .EXAMPLE
        PS> Invoke-KrakenPublic 'Ticker' ([ordered]@{ pair = 'SOLUSD' })

        Returns the current SOL/USD ticker.
    #>
    return Invoke-KrakenHttp "$($script:ApiBase)/0/public/$method" (ConvertTo-FormBody $params) @{}
}

function Invoke-KrakenPrivate($api, [string]$method, $params = $null) {
    <#
    .SYNOPSIS
        Calls one of Kraken's private endpoints, signed with the
        account's keys.
    .DESCRIPTION
        Private endpoints read or change your account: balances,
        orders, cancels, withdrawals. Each request is signed:

            signature = HMAC-SHA512( Private Key,  path + SHA256(nonce + body) )

        and sent with the API Key and that signature. Kraken
        recomputes the signature with its copy of the key; if
        anything was changed on the way, or the nonce is reused,
        Kraken rejects it. The Private Key itself never leaves this
        computer. This is exactly the signing kraken.py's krakenex
        library does.
    .PARAMETER api
        The connection from Get-Api (holds the API Key and the
        decoded Private Key).
    .PARAMETER method
        The endpoint name, e.g. 'Balance', 'AddOrder',
        'CancelOrder'.
    .PARAMETER params
        Optional request values, e.g. an order's fields.
    .OUTPUTS
        Kraken's reply (see Invoke-KrakenHttp).
    .EXAMPLE
        PS> Invoke-KrakenPrivate $api 'Balance'

        Returns the account's balances.
    .NOTES
        Whether a call is harmless or real depends only on the
        endpoint and its values. AddOrder with validate=true only
        checks an order; AddOrder without it places one.
    #>
    $nonce = [string](Get-Nonce)
    $all = [ordered]@{ nonce = $nonce }
    if ($null -ne $params) { foreach ($k in $params.Keys) { $all[$k] = $params[$k] } }
    $body = ConvertTo-FormBody $all
    $path = "/0/private/$method"
    # Signature = HMAC-SHA512( Private Key, path + SHA256(nonce + body) )
    $sha256 = [Security.Cryptography.SHA256]::Create()
    # The signature, step by step: text becomes bytes (UTF8.GetBytes), bytes
    # are hashed, and the hash is signed with the Private Key. Base64 turns
    # the resulting bytes back into text that can travel in a header.
    $digest = $sha256.ComputeHash([Text.Encoding]::UTF8.GetBytes($nonce + $body))
    $message = [byte[]]([Text.Encoding]::UTF8.GetBytes($path) + $digest)
    $hmac = [Security.Cryptography.HMACSHA512]::new($api.SecretBytes)
    $signature = [Convert]::ToBase64String($hmac.ComputeHash($message))
    return Invoke-KrakenHttp "$($script:ApiBase)$path" $body @{ 'API-Key' = $api.Key; 'API-Sign' = $signature }
}

function Assert-NoError($resp, [string]$endpoint) {
    <#
    .SYNOPSIS
        Stops the script if Kraken's reply contains an error.
    .DESCRIPTION
        Every Kraken reply has an "error" list. An empty list means
        success. Anything in it (e.g. "EOrder:Insufficient funds")
        stops the script with Kraken's own message.
    .PARAMETER resp
        Kraken's reply.
    .PARAMETER endpoint
        The endpoint name, used in the message.
    .OUTPUTS
        Nothing. Returns quietly if there was no error.
    .EXAMPLE
        PS> Assert-NoError $resp 'Balance'

        Stops with "ABORTED: Kraken Balance returned error: [...]"
        if Kraken reported one.
    #>
    $errs = @(Get-Field $resp 'error' @())
    if ($errs.Count -gt 0) {
        Stop-WithError "Kraken $endpoint returned error: $(Format-TextList $errs)"
    }
}


# =============================================================================
# Accounts
# =============================================================================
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
#      1Password is locked, it asks you to unlock it (Touch ID, Windows
#      Hello or password) first. The keys are used for the connection and
#      never printed, logged or saved anywhere.
#
#   2. The .env file (an account with "key_env" and "secret_env"):
#        "second": { "key_env": "KRAKEN_API_KEY_2",
#                    "secret_env": "KRAKEN_API_SECRET_2", ... }
#      Those are the NAMES of two lines in .env; the keys sit in .env.
#
#   Get-Api takes the name you gave with --account, fetches its two keys
#   from the right place and prepares the signed connection to Kraken. If
#   anything is missing, it aborts rather than guess which account you meant.

function Get-Accounts {
    <#
    .SYNOPSIS
        Reads accounts.json and returns its list of accounts.
    .DESCRIPTION
        accounts.json (next to this script) says which accounts
        exist and where each one's keys are stored. It never
        contains the keys themselves. A missing or broken file stops
        the script with a clear message.
    .OUTPUTS
        An object with one field per account name, such as main and
        second.
    .EXAMPLE
        PS> (Get-Accounts).main.description

        Returns "Primary Kraken account".
    #>
    if (-not (Test-Path -LiteralPath $AccountsFile)) {
        Stop-WithError "accounts.json not found at $AccountsFile"
    }
    try {
        $doc = [IO.File]::ReadAllText($AccountsFile) | ConvertFrom-Json
    } catch {
        Stop-WithError "accounts.json is not valid JSON: $($_.Exception.Message)"
    }
    $accounts = Get-Field $doc 'accounts'
    if ($accounts -isnot [System.Management.Automation.PSCustomObject]) {
        Stop-WithError 'accounts.json has no "accounts" section'
    }
    return $accounts
}

function Get-Api([string]$accountName) {
    <#
    .SYNOPSIS
        Prepares a signed connection for the account named with
        --account.
    .DESCRIPTION
        Steps:
          1. Look up the name in accounts.json. An unknown name stops the script
             and lists the valid names. There is no default account on purpose.
          2. Print the "Account: ..." banner, so it is always visible which
             account is about to be used. It appears before 1Password asks to be
             unlocked, so you know what you are approving.
          3. Fetch the two keys (Get-Credentials) from 1Password or .env.
          4. Decode the Private Key, which Kraken gives out in base64 form.
    .PARAMETER accountName
        The --account value, e.g. 'main'.
    .OUTPUTS
        A table with .Key (the API Key) and .SecretBytes (the
        decoded Private Key). Never printed.
    .EXAMPLE
        PS> $api = Get-Api 'main'

        Prints the account banner and returns the connection for
        'main'.
    #>
    $accounts = Get-Accounts
    if (-not (Test-Field $accounts $accountName)) {
        $names = Get-SortedText ((Get-Entries $accounts) | ForEach-Object { $_.Key })
        Stop-WithError "Unknown account '$accountName'. Valid accounts: $($names -join ', ')"
    }
    $acct = Get-Field $accounts $accountName
    # The banner comes first, so if 1Password asks to be unlocked you can
    # already see which account it is for.
    Say "Account: $accountName $EM $(Get-Field $acct 'description' '')"
    Say ''
    $creds = Get-Credentials $accountName $acct
    try {
        # Kraken's Private Key is base64 text. Decode it to the raw bytes used for
        # signing; a key that isn't valid base64 fails here, in the catch below.
        $secretBytes = [Convert]::FromBase64String($creds[1])
    } catch {
        Stop-WithError "The Private Key for account '$accountName' is not valid. It should be the long Private Key string Kraken showed you"
    }
    return @{ Key = $creds[0]; SecretBytes = $secretBytes }
}

function Get-Credentials([string]$accountName, $acct) {
    <#
    .SYNOPSIS
        Fetches an account's API Key and Private Key from 1Password
        or from the .env file.
    .DESCRIPTION
        Which source is used depends only on accounts.json:
          - a "1password" block: both keys are read from 1Password with "op read"
            (see Read-From1Password);
          - "key_env" and "secret_env": both keys are read from the .env file;
          - neither: the script stops and says what to add.
    .PARAMETER accountName
        The account's name, for messages.
    .PARAMETER acct
        That account's entry from accounts.json.
    .OUTPUTS
        Two values: the API Key, then the Private Key.
    .EXAMPLE
        PS> $key, $secret = Get-Credentials 'main' $acct

        Puts the two keys into $key and $secret.
    .NOTES
        The keys are only ever kept in memory for this run. They are
        never printed, logged or written to a file.
    #>
    if (Test-Field $acct '1password') {
        $refs = Get-OnePasswordRefs $accountName $acct
        $key = Read-From1Password $refs.KeyRef $refs.Account $accountName
        $secret = Read-From1Password $refs.SecretRef $refs.Account $accountName
        return @($key, $secret)
    }
    $keyEnv = Get-Field $acct 'key_env'
    $secretEnv = Get-Field $acct 'secret_env'
    if ($keyEnv -and $secretEnv) {
        Import-DotEnv
        $key = [Environment]::GetEnvironmentVariable($keyEnv)
        $secret = [Environment]::GetEnvironmentVariable($secretEnv)
        if (-not $key -or -not $secret) {
            Stop-WithError "Account '$accountName' needs $keyEnv and $secretEnv set in .env"
        }
        return @($key, $secret)
    }
    Stop-WithError ("Account '$accountName' in accounts.json needs either a " +
        '"1password" block or "key_env" and "secret_env". See SETUP.md')
}

function Import-DotEnv {
    <#
    .SYNOPSIS
        Loads the .env file (if there is one) into this run's
        settings.
    .DESCRIPTION
        The .env file is plain text with lines like
        KRAKEN_API_KEY=..., kept next to this script. Lines starting
        with # are ignored, quotes around a value are removed, and a
        setting that already exists is left alone (the same rules as
        kraken.py's python-dotenv). The settings only last until the
        script ends.
    .OUTPUTS
        Nothing.
    .EXAMPLE
        PS> Import-DotEnv

        Makes KRAKEN_API_KEY and friends available to this run.
    #>
    $path = Join-Path $ScriptDir '.env'
    if (-not (Test-Path -LiteralPath $path)) { return }
    foreach ($raw in [IO.File]::ReadAllLines($path)) {
        $line = $raw.Trim()
        if ($line -eq '' -or $line.StartsWith('#')) { continue }
        if ($line.StartsWith('export ')) { $line = $line.Substring(7).Trim() }
        # Split the line at its first "=": the name is before it, the value
        # after. IndexOf gives the position, or -1 if there is no "=".
        $eq = $line.IndexOf('=')
        if ($eq -lt 1) { continue }
        $name = $line.Substring(0, $eq).Trim()
        $value = $line.Substring($eq + 1).Trim()
        if ($value.Length -ge 2 -and (($value.StartsWith('"') -and $value.EndsWith('"')) -or
                                      ($value.StartsWith("'") -and $value.EndsWith("'")))) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        if (-not [Environment]::GetEnvironmentVariable($name)) {
            [Environment]::SetEnvironmentVariable($name, $value)
        }
    }
}

function Get-OnePasswordRefs([string]$accountName, $acct) {
    <#
    .SYNOPSIS
        Builds the two 1Password addresses (secret references) for
        an account.
    .DESCRIPTION
        A secret reference says WHERE a secret lives in 1Password:

            op://<vault>/<item>/<field>    e.g. op://Crypto/Kraken_Query_Orders/API Key

        It is not a secret itself, so it is safe to show (the
        accounts command prints them). The field names default to
        api_key and private_key when accounts.json doesn't name
        them. A vault or item name containing "/" can't be used in a
        reference, so the script asks you to rename it or use the
        item's ID instead.
    .PARAMETER accountName
        The account's name, for messages.
    .PARAMETER acct
        That account's entry from accounts.json.
    .OUTPUTS
        A table with .KeyRef, .SecretRef and .Account (the 1Password
        account, or $null).
    .EXAMPLE
        PS> (Get-OnePasswordRefs 'main' $acct).KeyRef

        Returns op://Crypto/Kraken_Query_Orders/API Key.
    #>
    $op = Get-Field $acct '1password'
    if ($op -isnot [System.Management.Automation.PSCustomObject] -or
            -not (Get-Field $op 'vault') -or -not (Get-Field $op 'item')) {
        Stop-WithError ("Account '$accountName': the `"1password`" block in " +
            'accounts.json needs at least "vault" and "item"')
    }
    foreach ($part in @('vault', 'item')) {
        $value = [string](Get-Field $op $part)
        if ($value.Contains('/')) {
            Stop-WithError ("Account '$accountName': 1Password $part name '$value' contains '/'. " +
                'Rename it in 1Password, or put its ID in accounts.json instead of its name')
        }
    }
    $base = "op://$(Get-Field $op 'vault')/$(Get-Field $op 'item')"
    $keyField = Get-Field $op 'key_field' $OpDefaultKeyField
    $secretField = Get-Field $op 'secret_field' $OpDefaultSecretField
    return @{
        KeyRef    = "$base/$keyField"
        SecretRef = "$base/$secretField"
        Account   = (Get-Field $op 'account')
    }
}

function ConvertTo-ProcessArgument([string]$arg) {
    <#
    .SYNOPSIS
        Wraps one argument in quotes when needed, so spaces survive
        when starting another program.
    .DESCRIPTION
        Needed because the 1Password field names can contain spaces
        ("API Key"). Without quotes, the op program would receive
        "API" and "Key" as two separate arguments.
    .PARAMETER arg
        The argument text.
    .OUTPUTS
        [string] The argument, quoted if it contains spaces or
        quotes.
    .EXAMPLE
        PS> ConvertTo-ProcessArgument 'op://Crypto/Item/API Key'

        Returns "op://Crypto/Item/API Key" (with the quotes).
    #>
    if ($arg.Length -gt 0 -and $arg -notmatch '[\s"]') { return $arg }
    $escaped = $arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Read-From1Password([string]$ref, $opAccount, [string]$accountName) {
    <#
    .SYNOPSIS
        Asks the 1Password program "op" for one secret and returns
        it.
    .DESCRIPTION
        Runs:  op read <reference>  [--account <account>]

        If 1Password is locked, op makes the 1Password app ask you
        to unlock it (Touch ID, Windows Hello or your password), so
        nothing is read without your approval. Only op's normal
        output (the secret) is captured, and it goes straight back
        to the caller; it is never printed. op's own messages
        (unlock prompts, errors) still appear on screen, and contain
        no secrets.

        The script stops with a clear message if op is not
        installed, doesn't answer within 120 seconds, reports an
        error, or returns an empty value.
    .PARAMETER ref
        The secret reference, e.g.
        op://Crypto/Kraken_Query_Orders/API Key.
    .PARAMETER opAccount
        Which 1Password account to use, or $null when you only have
        one.
    .PARAMETER accountName
        The Kraken account's name, for messages.
    .OUTPUTS
        [string] The secret.
    .EXAMPLE
        PS> $key = Read-From1Password 'op://Crypto/Kraken_Query_Orders/API Key' $null 'main'

        Reads the API Key from 1Password into $key.
    .NOTES
        Never call this just to look at a key: the value must not be
        printed or shared.
    #>
    $op = Get-Command 'op' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $op) {
        Stop-WithError ("The 1Password command-line tool (op) is not installed. See " +
            "'Optional. Keep your keys in 1Password' in SETUP.md")
    }
    $opArgs = @('read', $ref)
    if ($opAccount) { $opArgs += @('--account', [string]$opAccount) }
    # Start op as a separate program. RedirectStandardOutput captures what op
    # prints normally (the secret) instead of showing it; op's error messages
    # are not captured, so they still reach the screen.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $op.Source
    $psi.Arguments = (@($opArgs | ForEach-Object { ConvertTo-ProcessArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $process = [System.Diagnostics.Process]::Start($psi)
    # Start collecting op's output in the background, then wait for op to
    # finish, but no longer than $OpTimeoutSeconds (WaitForExit takes
    # milliseconds, hence * 1000).
    $reader = $process.StandardOutput.ReadToEndAsync()
    if (-not $process.WaitForExit($OpTimeoutSeconds * 1000)) {
        try { $process.Kill() } catch { }
        Stop-WithError ("1Password did not answer within $OpTimeoutSeconds seconds. " +
            'Unlock 1Password and approve its prompt, then try again')
    }
    $process.WaitForExit()
    $output = $reader.Result
    if ($process.ExitCode -ne 0) {
        Stop-WithError ("1Password could not read $ref for account '$accountName' " +
            "(its reason is shown above). Check that 1Password is unlocked, that " +
            "'Integrate with 1Password CLI' is on in its Developer settings, and that " +
            'the vault, item and field names in accounts.json match 1Password exactly')
    }
    $value = ([string]$output).Trim()
    if (-not $value) {
        Stop-WithError "1Password returned an empty value for $ref. Paste the key into that field in 1Password"
    }
    return $value
}


# =============================================================================
# Market data helpers
# =============================================================================
# Kraken publishes rules for every market ("pair"):
#   ordermin       the smallest order size allowed
#   lot_decimals   how many decimal places a volume may have
#   pair_decimals  how many decimal places a price may have
#   base / quote   the two assets, e.g. XBTUSD has base XXBT and quote ZUSD
# Get-PairInfo gets those rules. Kraken sometimes answers under a different
# name than the one asked for (ask XBTUSD, get XXBTZUSD back), so the loop
# matches each answer back to the name you used.

function Get-PairInfo($pairs) {
    <#
    .SYNOPSIS
        Fetches Kraken's rules for one or more markets (pairs).
    .DESCRIPTION
        For each pair, Kraken publishes:
          ordermin       the smallest order size allowed
          lot_decimals   how many decimal places a volume may have
          pair_decimals  how many decimal places a price may have
          base / quote   the two assets, e.g. XBTUSD has base XXBT and quote ZUSD

        Kraken sometimes answers under a different name than the one
        asked for (ask XBTUSD, get XXBTZUSD back), so each answer is
        matched back to the name you used through its "altname" or
        "wsname". A pair Kraken doesn't know stops the script.
    .PARAMETER pairs
        One or more pair names, e.g. @('SOLUSD', 'XRPUSD').
    .OUTPUTS
        A table of pair name (as you wrote it) -> that pair's rules.
    .EXAMPLE
        PS> (Get-PairInfo @('SOLUSD'))['SOLUSD'].ordermin

        Returns SOL/USD's minimum order size, e.g. 0.02.
    #>
    $pairs = @($pairs)
    $resp = Invoke-KrakenPublic 'AssetPairs' ([ordered]@{ pair = ($pairs -join ',') })
    Assert-NoError $resp 'AssetPairs'
    $results = @((Get-Entries $resp.result) | ForEach-Object { $_.Value })
    $out = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($req in $pairs) {
        $match = $null
        foreach ($info in $results) {
            $altname = [string](Get-Field $info 'altname' '')
            $wsname = ([string](Get-Field $info 'wsname' '')).Replace('/', '')
            # -ceq: exact, case-sensitive match. break leaves the inner loop once found.
            if ($req -ceq $altname -or $req -ceq $wsname) { $match = $info; break }
        }
        if ($null -eq $match -and $pairs.Count -eq 1 -and $results.Count -eq 1) { $match = $results[0] }
        if ($null -eq $match) { Stop-WithError "Pair '$req' not found in AssetPairs response" }
        $out[$req] = $match
    }
    return ,$out
}

function Get-LastPrice([string]$pair) {
    <#
    .SYNOPSIS
        Returns the price of the most recent trade on a pair.
    .DESCRIPTION
        Used by the preflight to estimate the cost of buys that have
        no fixed price (market orders and relative prices). In
        Kraken's ticker reply, field "c" holds [last price, last
        volume]; [0] picks the price.
    .PARAMETER pair
        The pair name, e.g. 'SOLUSD'.
    .OUTPUTS
        [decimal] The last trade price.
    .EXAMPLE
        PS> Get-LastPrice 'SOLUSD'

        Returns something like 54.32.
    #>
    $resp = Invoke-KrakenPublic 'Ticker' ([ordered]@{ pair = $pair })
    Assert-NoError $resp 'Ticker'
    $ticker = (Get-Entries $resp.result)[0].Value
    return ConvertTo-Dec $ticker.c[0]
}


# =============================================================================
# Read-only commands
# =============================================================================
# These commands only LOOK. None of them can place, change or cancel
# anything. Each follows the same pattern: connect, ask Kraken, print a table.
# "$a" is everything you typed on the command line, e.g. $a.account.

function Invoke-Accounts($a) {
    <#
    .SYNOPSIS
        The "accounts" command: lists every account and where its
        keys come from.
    .DESCRIPTION
        For each account in accounts.json it shows the description
        and either the two 1Password references, or the two .env
        names and whether they are filled in. It never reads or
        shows the keys themselves, and never calls 1Password, so it
        is always safe to run, including by Claude, to check setup.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. This command has no
        options.
    .OUTPUTS
        Nothing. Prints the list.
    .EXAMPLE
        PS> ./Kraken.ps1 accounts

        Shows main and second and where their keys are stored.
    #>
    $accounts = Get-Accounts
    $opInstalled = $null -ne (Get-Command 'op' -CommandType Application -ErrorAction SilentlyContinue)
    $names = Get-SortedText ((Get-Entries $accounts) | ForEach-Object { $_.Key })
    foreach ($name in $names) {
        $acct = Get-Field $accounts $name
        Say "$name  $EM  $(Get-Field $acct 'description' '')"
        if (Test-Field $acct '1password') {
            $refs = Get-OnePasswordRefs $name $acct
            $suffix = ''
            if ($refs.Account) { $suffix = " (account $($refs.Account))" }
            Say "    Keys from : 1Password$suffix"
            Say "    API Key   : $($refs.KeyRef)"
            Say "    Private   : $($refs.SecretRef)"
            if (-not $opInstalled) { Say '    WARNING   : the 1Password CLI (op) is not installed' }
        } elseif ((Get-Field $acct 'key_env') -and (Get-Field $acct 'secret_env')) {
            Import-DotEnv
            $keyEnv = Get-Field $acct 'key_env'
            $secretEnv = Get-Field $acct 'secret_env'
            $state = 'NOT set'
            if ([Environment]::GetEnvironmentVariable($keyEnv) -and
                [Environment]::GetEnvironmentVariable($secretEnv)) { $state = 'set' }
            Say "    Keys from : .env ($keyEnv, $secretEnv) $EM $state"
        } else {
            Say '    Keys from : NOT CONFIGURED'
        }
        Say ''
    }
    Say 'To test an account, run: ./Kraken.ps1 balance --account NAME'
}

function Invoke-Balance($a) {
    <#
    .SYNOPSIS
        The "balance" command: shows every non-zero balance on an
        account.
    .DESCRIPTION
        Read-only. Asks Kraken for all balances, leaves out the
        zeros, and prints the rest sorted by asset code. These are
        TOTAL balances: funds held by open orders are included (the
        preflight in "place" shows what is actually available).

        Kraken uses its own asset codes: XXBT is Bitcoin, XXRP is
        XRP, XXLM is Stellar, ZUSD is US dollars.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: account.
    .OUTPUTS
        Nothing. Prints the table.
    .EXAMPLE
        PS> ./Kraken.ps1 balance --account main

        Prints the balances of the main account.
    #>
    $api = Get-Api $a.account
    $resp = Invoke-KrakenPrivate $api 'Balance'
    Assert-NoError $resp 'Balance'
    # A table that keeps its names sorted (letter by letter, like kraken.py)
    # and holds one exact number per asset.
    $nonzero = [System.Collections.Generic.SortedDictionary[string, decimal]]::new([StringComparer]::Ordinal)
    foreach ($e in (Get-Entries $resp.result)) {
        $value = ConvertTo-Dec $e.Value
        if ($value -ne 0) { $nonzero[$e.Key] = $value }
    }
    if ($nonzero.Count -eq 0) { Say 'No non-zero balances.'; return }
    Say ('{0,-12} {1,24}' -f 'Asset', 'Balance')
    Say ('-' * 38)
    foreach ($asset in $nonzero.Keys) {
        Say ('{0,-12} {1,24}' -f $asset, (Format-Thousands $nonzero[$asset]))
    }
}

function Invoke-Ticker($a) {
    <#
    .SYNOPSIS
        The "ticker" command: shows current prices for one or more
        pairs (public, no account).
    .DESCRIPTION
        For each pair: the last trade price, best bid (the highest
        price a buyer is offering), best ask (the lowest price a
        seller is asking), and the last 24 hours' low, high and
        volume. An unknown pair prints Kraken's error on its line
        and the others still show.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: pairs (a list of
        pair names).
    .OUTPUTS
        Nothing. Prints one line per pair.
    .EXAMPLE
        PS> ./Kraken.ps1 ticker XBTUSD SOLUSD

        Prints the Bitcoin and Solana prices in US dollars.
    #>
    foreach ($pair in $a.pairs) {
        $resp = Invoke-KrakenPublic 'Ticker' ([ordered]@{ pair = $pair })
        $errs = @(Get-Field $resp 'error' @())
        if ($errs.Count -gt 0) {
            Say ('{0,-12} ERROR: {1}' -f $pair, (Format-TextList $errs))
            continue
        }
        $t = (Get-Entries $resp.result)[0].Value
        Say (('{0,-12} last={1}  bid={2}  ask={3}  24h: low={4} high={5} vol={6}') -f $pair,
            [string]$t.c[0], [string]$t.b[0], [string]$t.a[0],
            [string]$t.l[1], [string]$t.h[1], [string]$t.v[1])
    }
}

function Invoke-PairInfo($a) {
    <#
    .SYNOPSIS
        The "pair-info" command: shows one market's rules (public,
        no account).
    .DESCRIPTION
        Shows the minimum order size and cost, and how many decimals
        volumes and prices may have, so orders can be built to fit.
        Check this before writing an order file by hand.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: pair.
    .OUTPUTS
        Nothing. Prints the rules.
    .EXAMPLE
        PS> ./Kraken.ps1 pair-info LUNAUSD

        Shows the rules for Terra Classic in US dollars.
    #>
    $info = (Get-PairInfo @($a.pair))[$a.pair]
    Say "Pair            : $($a.pair) ($(Get-Field $info 'wsname' ''))"
    Say "Base / Quote    : $(Get-Field $info 'base') / $(Get-Field $info 'quote')"
    Say "Min order size  : $(Get-Field $info 'ordermin')"
    Say "Min order cost  : $(Get-Field $info 'costmin' 'n/a')"
    Say "Lot decimals    : $(Get-Field $info 'lot_decimals')  (volume precision)"
    Say "Pair decimals   : $(Get-Field $info 'pair_decimals')  (price precision)"
    Say "Order types     : $($OrdertypeNames -join ', ')"
}

function Show-OrderRows($entries) {
    <#
    .SYNOPSIS
        Prints orders as a table: ID, pair, side, type, price,
        volume, filled, status.
    .DESCRIPTION
        Shared by open-orders, closed-orders, cancel and cancel-all
        so that every order list looks the same (and the same as
        kraken.py's). "Filled" is how much of the order has traded
        so far.
    .PARAMETER entries
        A list of items with .Key (the order ID) and .Value
        (Kraken's details for that order).
    .OUTPUTS
        Nothing. Prints the table, or "(none)".
    .EXAMPLE
        PS> Show-OrderRows (Get-Entries $resp.result.open)

        Prints the open orders from an OpenOrders reply.
    #>
    $entries = @($entries)
    if ($entries.Count -eq 0) { Say '(none)'; return }
    $format = '{0,-22} {1,-10} {2,-5} {3,-20} {4,14} {5,18} {6,18} {7,-8}'
    Say ($format -f 'TxID', 'Pair', 'Type', 'Ordertype', 'Price', 'Volume', 'Filled', 'Status')
    Say ('-' * 122)
    foreach ($e in $entries) {
        $o = $e.Value
        $d = Get-Field $o 'descr' $null
        Say ($format -f $e.Key, [string](Get-Field $d 'pair' ''), [string](Get-Field $d 'type' ''),
            [string](Get-Field $d 'ordertype' ''), [string](Get-Field $d 'price' ''),
            [string](Get-Field $o 'vol' ''), [string](Get-Field $o 'vol_exec' ''),
            [string](Get-Field $o 'status' 'open'))
    }
}

function Invoke-OpenOrders($a) {
    <#
    .SYNOPSIS
        The "open-orders" command: lists orders currently waiting on
        the order book.
    .DESCRIPTION
        Read-only. Use it after placing orders to see them and their
        IDs, and before re-running an order file after a partial
        failure, to see which orders already exist.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: account.
    .OUTPUTS
        Nothing. Prints the count and the table.
    .EXAMPLE
        PS> ./Kraken.ps1 open-orders --account main

        Lists main's open orders.
    #>
    $api = Get-Api $a.account
    $resp = Invoke-KrakenPrivate $api 'OpenOrders'
    Assert-NoError $resp 'OpenOrders'
    $orders = Get-Entries (Get-Field $resp.result 'open')
    Say "Open orders: $($orders.Count)"
    Say ''
    Show-OrderRows $orders
}

function Get-RecentHistory($api, [string]$endpoint, [string]$key, [string]$timeField, [int]$count) {
    <#
    .SYNOPSIS
        Fetches the most recent closed orders or trades, page by
        page.
    .DESCRIPTION
        Kraken hands back history at most 50 entries per request,
        newest first. This asks again and again, each time skipping
        what it already has (the "ofs" value), until it has enough
        entries or Kraken has no more. Then it sorts them newest
        first and keeps the first COUNT.

        The --count limit of 200 keeps this to at most 4 requests,
        well inside Kraken's rate limit.
    .PARAMETER api
        The connection from Get-Api.
    .PARAMETER endpoint
        'ClosedOrders' or 'TradesHistory'.
    .PARAMETER key
        Where the entries sit in Kraken's reply: 'closed' or
        'trades'.
    .PARAMETER timeField
        The field holding each entry's time: 'closetm' or 'time'.
    .PARAMETER count
        How many entries are wanted.
    .OUTPUTS
        A list of items with .Key (ID) and .Value (details), newest
        first.
    .EXAMPLE
        PS> Get-RecentHistory $api 'ClosedOrders' 'closed' 'closetm' 60

        Returns the 60 most recent closed orders (two requests).
    #>
    $items = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $order = [System.Collections.Generic.List[string]]::new()
    # Ask for the next page until there are enough entries. $items remembers
    # what we already have, so a repeated entry is never counted twice.
    while ($items.Count -lt $count) {
        $resp = Invoke-KrakenPrivate $api $endpoint ([ordered]@{ ofs = [string]$items.Count })
        Assert-NoError $resp $endpoint
        $added = 0
        foreach ($e in (Get-Entries (Get-Field $resp.result $key))) {
            if (-not $items.ContainsKey($e.Key)) { $items[$e.Key] = $e.Value; $order.Add($e.Key); $added++ }
        }
        if ($added -eq 0) { break }
        if ($items.Count -ge [int](Get-Field $resp.result 'count' 0)) { break }
    }
    $index = 0
    $rows = foreach ($k in $order) {
        [pscustomobject]@{ Key = $k; Value = $items[$k]
                           Time = [double](Get-Field $items[$k] $timeField 0); Index = $index }
        $index++
    }
    # Newest first; entries with the same time keep Kraken's order (Index).
    $sorted = @($rows | Sort-Object -Property @{ Expression = 'Time'; Descending = $true },
                                              @{ Expression = 'Index'; Descending = $false })
    return ,@($sorted | Select-Object -First $count)
}

function Invoke-ClosedOrders($a) {
    <#
    .SYNOPSIS
        The "closed-orders" command: lists recently filled,
        cancelled or expired orders.
    .DESCRIPTION
        Read-only. Newest first, cut to --count (default 20, at most
        200).
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: account, count.
    .OUTPUTS
        Nothing. Prints the table.
    .EXAMPLE
        PS> ./Kraken.ps1 closed-orders --account main --count 10

        Lists main's 10 most recent closed orders.
    #>
    $api = Get-Api $a.account
    $items = Get-RecentHistory $api 'ClosedOrders' 'closed' 'closetm' $a.count
    Say "Closed orders (most recent $($items.Count)):"
    Say ''
    Show-OrderRows $items
}

function Format-UnixTime($seconds) {
    <#
    .SYNOPSIS
        Turns a Kraken time (seconds since 1 January 1970, UTC) into
        readable text.
    .DESCRIPTION
        Kraken reports times as a count of seconds. This shows them
        as year-month-day hours:minutes:seconds in UTC, the same as
        kraken.py.
    .PARAMETER seconds
        The Kraken time, e.g. 1764943380.1234.
    .OUTPUTS
        [string] e.g. 2025-12-05 14:03:00
    .EXAMPLE
        PS> Format-UnixTime 0

        Returns 1970-01-01 00:00:00.
    #>
    $ms = [long][Math]::Floor([double]$seconds * 1000)
    return [DateTimeOffset]::FromUnixTimeMilliseconds($ms).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss', $Inv)
}

function Invoke-Trades($a) {
    <#
    .SYNOPSIS
        The "trades" command: lists recent fills.
    .DESCRIPTION
        Read-only. A fill is one piece of an order trading; a large
        order can fill in several pieces. Each row shows time, pair,
        side, price, volume, total cost and the fee Kraken charged.
        Newest first, cut to --count (default 20, at most 200).
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: account, count.
    .OUTPUTS
        Nothing. Prints the table.
    .EXAMPLE
        PS> ./Kraken.ps1 trades --account main --count 5

        Lists main's 5 most recent fills.
    #>
    $api = Get-Api $a.account
    $items = Get-RecentHistory $api 'TradesHistory' 'trades' 'time' $a.count
    Say "Recent fills (most recent $($items.Count)):"
    Say ''
    if ($items.Count -eq 0) { Say '(none)'; return }
    $format = '{0,-20} {1,-10} {2,-5} {3,14} {4,18} {5,14} {6,10}'
    Say ($format -f 'Time (UTC)', 'Pair', 'Type', 'Price', 'Volume', 'Cost', 'Fee')
    Say ('-' * 98)
    foreach ($row in $items) {
        $t = $row.Value
        Say ($format -f (Format-UnixTime (Get-Field $t 'time' 0)), [string](Get-Field $t 'pair' ''),
            [string](Get-Field $t 'type' ''), [string](Get-Field $t 'price' ''),
            [string](Get-Field $t 'vol' ''), [string](Get-Field $t 'cost' ''),
            [string](Get-Field $t 'fee' ''))
    }
}


# =============================================================================
# Order-file loading and validation
# =============================================================================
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
# Read-OrderFile checks it in this order and aborts at the first problem.
# Nothing in this section talks to Kraken.

function Get-JsonTypeName($value) {
    <#
    .SYNOPSIS
        Names the kind of a JSON value the way kraken.py does (int,
        float, bool, list, dict, NoneType).
    .DESCRIPTION
        Used in the "must be a quoted string" message, so that it
        reads the same in both scripts, e.g. "value for 'price' must
        be a quoted string (got int)".
    .PARAMETER value
        The value read from an order file.
    .OUTPUTS
        [string]
    .EXAMPLE
        PS> Get-JsonTypeName 95

        Returns int.
    #>
    if ($null -eq $value) { return 'NoneType' }
    if ($value -is [bool]) { return 'bool' }
    if ($value -is [int] -or $value -is [long] -or $value -is [System.Numerics.BigInteger]) { return 'int' }
    if ($value -is [double] -or $value -is [decimal] -or $value -is [single]) { return 'float' }
    if ($value -is [array]) { return 'list' }
    return 'dict'
}

function Read-OrderFile([string]$path, [string]$account) {
    <#
    .SYNOPSIS
        Reads an order file and checks every order in it, stopping
        at the first problem.
    .DESCRIPTION
        An order file (orders/*.json) looks like this:

            {
              "account": "main",
              "description": "what this batch is for",
              "orders": [
                { "label": "L1", "pair": "XBTUSD", "type": "buy",
                  "ordertype": "limit", "price": "60000", "volume": "0.01" }
              ]
            }

        Checks, in order (nothing here talks to Kraken):
          1. The file exists and is valid JSON.
          2. Its "account" matches the --account you typed, so a file made for
             one account can never be placed on the other.
          3. It has a non-empty "orders" list.
          4. For each order:
             a. no unknown fields (catches typos such as "pricee");
             b. the four required fields are there (pair, type, ordertype, volume);
             c. every value is quoted text ("0.01", not 0.01), so no number is
                ever rounded on its way to Kraken;
             d. type is exactly buy or sell, and the order type is supported;
             e. the order type has exactly the price fields it needs;
             f. volume, displayvol and fixed prices are numbers above zero;
             g. a trailing stop's price is an offset starting with "+".
    .PARAMETER path
        The order file's path, e.g.
        orders/2026-09-07_main_SOLUSD_buy-ladder.json.
    .PARAMETER account
        The --account value the file must match.
    .OUTPUTS
        A table with .Account, .Description and .Orders (each order
        as an ordered table of its fields).
    .EXAMPLE
        PS> $doc = Read-OrderFile 'orders/x.json' 'main'

        Loads and checks orders/x.json for the main account.
    #>
    # Check 1: the file exists and is valid JSON.
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        Stop-WithError "Order file not found: $path"
    }
    # Turn a path like orders/x.json into the full path, so it is read from
    # the folder you are in.
    $fullPath = (Resolve-Path -LiteralPath $path).ProviderPath
    try {
        $doc = [IO.File]::ReadAllText($fullPath) | ConvertFrom-Json
    } catch {
        Stop-WithError "Order file is not valid JSON: $($_.Exception.Message)"
    }
    if ($doc -isnot [System.Management.Automation.PSCustomObject]) {
        Stop-WithError "Order file must be a JSON object with 'account' and 'orders'"
    }

    # Check 2: the file's "account" must match the --account you typed. This
    # stops a file made for one account from being placed on the other.
    $fileAccount = Get-Field $doc 'account'
    if ([string]$fileAccount -cne $account) {
        Stop-WithError ("Account mismatch: order file says account " +
            "'$fileAccount' but --account is '$account'. " +
            'Both must agree before anything is sent.')
    }

    # Check 3: there is a non-empty list of orders.
    $orders = $null
    if (Test-Field $doc 'orders') { $orders = $doc.PSObject.Properties['orders'].Value }
    if ($orders -isnot [array] -or $orders.Count -eq 0) {
        Stop-WithError "Order file has no 'orders' list"
    }

    # Check 4: each order, one at a time ($i counts 1, 2, 3, ...).
    $checked = [System.Collections.Generic.List[object]]::new()
    $i = 0
    foreach ($o in $orders) {
        $i++
        if ($o -isnot [System.Management.Automation.PSCustomObject]) {
            Stop-WithError "order ${i}: must be a JSON object { ... }"
        }
        # Keep the order as an ordered list of fields, in the file's order.
        $order = [ordered]@{}
        foreach ($p in $o.PSObject.Properties) { $order[$p.Name] = $p.Value }
        $label = [string](Get-Field $order 'label' "order $i")

        # 4a. No unknown fields (catches typos such as "pricee").
        # Keep each field name ($_) that is NOT in the allowed list (case must
        # match exactly).
        $unknown = @($order.Keys | Where-Object { $AllowedOrderKeys -cnotcontains $_ })
        if ($unknown.Count -gt 0) {
            Stop-WithError ("${label}: unknown key(s) $(Format-TextList (Get-SortedText $unknown)) $EM " +
                "allowed: $(Format-TextList (Get-SortedText $AllowedOrderKeys))")
        }
        # 4b. All required fields are present.
        $missing = @($RequiredOrderKeys | Where-Object { @($order.Keys) -cnotcontains $_ })
        if ($missing.Count -gt 0) {
            Stop-WithError "${label}: missing required key(s) $(Format-TextList (Get-SortedText $missing))"
        }
        # 4c. Every value is quoted text, e.g. "0.01" not 0.01. Unquoted
        #     numbers can be silently rounded; quoted text is sent as written.
        foreach ($k in @($order.Keys)) {
            $v = $order[$k]
            if ($v -isnot [string]) {
                Stop-WithError ("${label}: value for '$k' must be a quoted string " +
                    "(got $(Get-JsonTypeName $v)) $EM numbers as strings, always")
            }
        }
        # 4d. Side is buy or sell, and the order type is one we support.
        if (@('buy', 'sell') -cnotcontains $order['type']) {
            Stop-WithError "${label}: type must be 'buy' or 'sell'"
        }
        $ot = $order['ordertype']
        if ($OrdertypeNames -cnotcontains $ot) {
            Stop-WithError "${label}: unsupported ordertype '$ot'. Supported: $($OrdertypeNames -join ', ')"
        }
        # 4e. The order type has exactly the price fields it needs
        #     (see $OrdertypePrices near the top of the file).
        foreach ($field in $OrdertypePrices[$ot].Required) {
            if (-not $order.Contains($field)) { Stop-WithError "${label}: ordertype '$ot' requires '$field'" }
        }
        foreach ($field in $OrdertypePrices[$ot].Forbidden) {
            if ($order.Contains($field)) { Stop-WithError "${label}: ordertype '$ot' must not have '$field'" }
        }
        # 4f. Numbers really are numbers. Volume (and displayvol) must be
        #     above zero, and so must any fixed price. Relative prices such
        #     as "+5%" are left for Kraken's own check during the dry-run.
        # "$null =" because only the check matters here, not the number itself.
        # "${label}" uses braces so the ":" after it isn't read as part of the name.
        $null = ConvertTo-Number $order['volume'] "${label}: volume" -Positive
        if ($order.Contains('displayvol')) {
            $null = ConvertTo-Number $order['displayvol'] "${label}: displayvol" -Positive
        }
        foreach ($field in @('price', 'price2')) {
            if ($order.Contains($field) -and -not (Test-RelativePrice $order[$field])) {
                $null = ConvertTo-Number $order[$field] "${label}: $field" -Positive
            }
        }
        # 4g. A trailing stop's price is how far the stop trails the market,
        #     written with a leading "+", e.g. "+5%" or "+150". A bare
        #     number would be read as a fixed price, which Kraken rejects.
        if ($ot.StartsWith('trailing-stop') -and -not $order['price'].StartsWith('+')) {
            Stop-WithError ("${label}: '$ot' price must be an offset starting with '+', " +
                "e.g. `"+5%`" (got `"$($order['price'])`")")
        }
        $checked.Add($order)
    }
    return @{
        Account     = $fileAccount
        Description = (Get-Field $doc 'description')
        Orders      = $checked
    }
}

function Get-ApiParams($order) {
    <#
    .SYNOPSIS
        Returns the exact fields sent to Kraken for one order:
        everything except the private "label".
    .DESCRIPTION
        The label is your own note; Kraken never sees it. The other
        fields go to Kraken unchanged, as the same text that is in
        the file.
    .PARAMETER order
        One order (an ordered table of its fields).
    .OUTPUTS
        An ordered table of field name -> text.
    .EXAMPLE
        PS> Get-ApiParams $order

        Returns pair, type, ordertype, price, volume, ... without
        label.
    #>
    $params = [ordered]@{}
    foreach ($k in $order.Keys) { if ($k -cne 'label') { $params[$k] = $order[$k] } }
    return $params
}


# =============================================================================
# Preflight: local checks before anything is sent to Kraken
# =============================================================================
# Invoke-Preflight runs before BOTH a dry-run and a live run, in four steps:
#   [1/4] fetch each pair's rules (minimum size, allowed decimals)
#   [2/4] fetch each pair's current price
#   [3/4] check balances. Sells MUST be covered or the script aborts. Buys
#         only print a warning if they look short, because their cost is an
#         estimate (a market order's final price isn't known in advance).
#   [4/4] check every order's volume and prices against the pair's rules
# Any failure aborts before a single order reaches Kraken.

function Invoke-Preflight($api, $doc) {
    <#
    .SYNOPSIS
        Runs the four local safety checks before any order reaches
        Kraken.
    .DESCRIPTION
        Runs before BOTH a dry-run and a live run:

          [1/4] Fetch each pair's rules (minimum size, allowed decimals).
          [2/4] Fetch each pair's current price.
          [3/4] Check balances. Uses "BalanceEx" so funds already held by open
                orders don't count as available. Sells MUST be covered or the
                script stops. Buys only get a warning if they look short, because
                their cost is an estimate (a market order's final price isn't
                known in advance).
          [4/4] Check every order's volume and prices against the pair's rules:
                at least the minimum, no more decimals than allowed, and an
                iceberg's visible part between the minimum and the full volume.

        Any failure stops the script before a single order is sent.
    .PARAMETER api
        The connection from Get-Api.
    .PARAMETER doc
        The checked order file from Read-OrderFile.
    .OUTPUTS
        Nothing. Prints each step and "Pre-flight PASSED." (or stops
        the script).
    .EXAMPLE
        PS> Invoke-Preflight $api $doc

        Runs the four checks for that order file.
    #>
    $orders = $doc.Orders
    # A HashSet keeps each pair name once, however many orders use it.
    $unique = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($o in $orders) { $null = $unique.Add($o['pair']) }
    $pairs = Get-SortedText $unique

    Say ('=' * 60)
    Say 'PRE-FLIGHT CHECKS'
    Say ('=' * 60)

    Say ''
    Say "[1/4] Fetching pair specifications for $($pairs -join ', ')..."
    $pairInfo = Get-PairInfo $pairs
    foreach ($pair in $pairs) {
        $info = $pairInfo[$pair]
        Say ("      ${pair}: min=$(Get-Field $info 'ordermin')  " +
             "lot_decimals=$(Get-Field $info 'lot_decimals')  " +
             "pair_decimals=$(Get-Field $info 'pair_decimals')")
    }

    Say ''
    Say '[2/4] Fetching current prices...'
    $prices = [System.Collections.Generic.Dictionary[string, decimal]]::new([StringComparer]::Ordinal)
    foreach ($pair in $pairs) {
        $prices[$pair] = Get-LastPrice $pair
        Say "      ${pair}: last = $(Format-Plain $prices[$pair])"
    }

    Say ''
    Say '[3/4] Checking balances...'
    # BalanceEx, not Balance: funds reserved by open orders (hold_trade) are
    # not spendable, and Kraken rejects new orders against them.
    $resp = Invoke-KrakenPrivate $api 'BalanceEx'
    Assert-NoError $resp 'BalanceEx'
    $balances = [System.Collections.Generic.Dictionary[string, decimal]]::new([StringComparer]::Ordinal)
    foreach ($e in (Get-Entries $resp.result)) {
        $balances[$e.Key] = (ConvertTo-Dec (Get-Field $e.Value 'balance' '0')) -
                            (ConvertTo-Dec (Get-Field $e.Value 'hold_trade' '0'))
    }

    # Add up what the whole batch needs, per asset:
    #   a sell of XBTUSD needs BTC (the base asset): add up the volumes.
    #   a buy of XBTUSD needs USD (the quote asset): add up price x volume.
    # For a buy with no fixed price (a market order, or a relative price
    # starting with + or -), the current price stands in as the estimate.
    $sellNeeded = [ordered]@{}   # base asset -> volume required
    $buyCost = [ordered]@{}      # quote asset -> estimated cost
    foreach ($o in $orders) {
        $info = $pairInfo[$o['pair']]
        if ($o['type'] -ceq 'sell') {
            $base = [string](Get-Field $info 'base')
            $sofar = [decimal]0
            if ($sellNeeded.Contains($base)) { $sofar = $sellNeeded[$base] }
            $sellNeeded[$base] = $sofar + (ConvertTo-Dec $o['volume'])
        } else {
            $quote = [string](Get-Field $info 'quote')
            $priceText = [string](Get-Field $o 'price' '')
            if ($priceText -and -not (Test-RelativePrice $priceText)) {
                $price = ConvertTo-Dec $priceText
            } else {
                $price = $prices[$o['pair']]
            }
            $sofar = [decimal]0
            if ($buyCost.Contains($quote)) { $sofar = $buyCost[$quote] }
            $buyCost[$quote] = $sofar + $price * (ConvertTo-Dec $o['volume'])
        }
    }

    # Compare needs with what is available: abort on a short sell, warn on a
    # possibly short buy.
    foreach ($asset in $sellNeeded.Keys) {
        $needed = [decimal]$sellNeeded[$asset]
        $have = [decimal]0
        if ($balances.ContainsKey($asset)) { $have = $balances[$asset] }
        if ($have -lt $needed) {
            Stop-WithError ("Insufficient $asset to sell. " +
                "Required: $(Format-Thousands $needed), Available: $(Format-Thousands $have)")
        }
        Say "      $CHECK ${asset}: selling $(Format-Thousands $needed) of $(Format-Thousands $have) available"
    }
    foreach ($asset in $buyCost.Keys) {
        $cost = [decimal]$buyCost[$asset]
        $have = [decimal]0
        if ($balances.ContainsKey($asset)) { $have = $balances[$asset] }
        $flag = $CHECK; $note = ''
        if ($have -lt $cost) { $flag = $WARN; $note = '  (WARNING: may be insufficient)' }
        Say ("      $flag ${asset}: buys cost $APPROX $($cost.ToString('#,0.00', $Inv)), " +
             "available $($have.ToString('#,0.00', $Inv))$note")
    }

    Say ''
    Say '[4/4] Validating order precision and minimums...'
    foreach ($order in $orders) {
        $label = [string](Get-Field $order 'label' $order['pair'])
        $info = $pairInfo[$order['pair']]
        $orderMin = ConvertTo-Dec (Get-Field $info 'ordermin' '0')
        $lotDecimals = [int](Get-Field $info 'lot_decimals' 8)
        $pairDecimals = [int](Get-Field $info 'pair_decimals' 8)

        # Volume: at least the pair minimum, and no more decimal places than
        # the pair allows (trailing zeros don't count).
        $vol = ConvertTo-Dec $order['volume']
        if ($vol -lt $orderMin) {
            Stop-WithError "${label}: volume $(Format-Plain $vol) is below minimum $(Format-Plain $orderMin)"
        }
        $used = Get-DecimalPlaces $order['volume']
        if ($used -gt $lotDecimals) {
            Stop-WithError "${label}: volume has $used decimal places but pair allows $lotDecimals"
        }
        # Iceberg visible size: at least the minimum, at most the full volume.
        if ($order.Contains('displayvol')) {
            $dvol = ConvertTo-Dec $order['displayvol']
            if ($dvol -lt $orderMin) {
                Stop-WithError "${label}: displayvol $(Format-Plain $dvol) is below minimum $(Format-Plain $orderMin)"
            }
            if ($dvol -gt $vol) {
                Stop-WithError "${label}: displayvol $(Format-Plain $dvol) exceeds volume $(Format-Plain $vol)"
            }
        }
        # Fixed prices: no more decimal places than the pair allows (trailing
        # zeros don't count). Relative prices (trailing-stop offsets like
        # "+18.0%") skip this check; Kraken validates those server-side.
        # Read-OrderFile already made sure fixed prices are numbers.
        foreach ($priceField in @('price', 'price2')) {
            $p = [string](Get-Field $order $priceField '')
            if ($p -and -not (Test-RelativePrice $p)) {
                $used = Get-DecimalPlaces $p
                if ($used -gt $pairDecimals) {
                    Stop-WithError "${label}: $priceField=$p has $used decimal places but pair allows $pairDecimals"
                }
            }
        }
        Say "      $CHECK $label"
    }

    Say ''
    Say 'Pre-flight PASSED.'
    Say ''
}


# =============================================================================
# place: dry-run and live
# =============================================================================
# What "./Kraken.ps1 place FILE --account X" does (see Invoke-Place below):
#   1. Connect to the account, then load and check the order file.
#   2. Run the preflight checks.
#   3a. WITHOUT --live (a dry-run): show the orders, then ask Kraken to check
#       each one with validate=true. Kraken inspects the order and places
#       nothing. Finally, print the --live command to use next.
#   3b. WITH --live: show the orders, wait for you to type CONFIRM, then send
#       them one at a time, logging each. Stop at the first failure.

function Show-Orders($doc, [string]$heading) {
    <#
    .SYNOPSIS
        Prints every order with exactly the fields that will be sent
        to Kraken.
    .DESCRIPTION
        Shown before the server check in a dry-run, and again before
        the CONFIRM question in a live run, so you see precisely
        what will be sent.
    .PARAMETER doc
        The checked order file.
    .PARAMETER heading
        The title above the list, e.g. "DRY-RUN - Orders that WOULD
        be sent to Kraken".
    .OUTPUTS
        Nothing. Prints the list.
    .EXAMPLE
        PS> Show-Orders $doc 'LIVE MODE'

        Prints the orders under a LIVE MODE heading.
    #>
    Say ('=' * 60)
    Say $heading
    Say ('=' * 60)
    $i = 0
    foreach ($order in $doc.Orders) {
        $i++
        Say ''
        Say "  [$i] $(Get-Field $order 'label' '(no label)')"
        $params = Get-ApiParams $order
        foreach ($k in $params.Keys) { Say ('        {0,-14} = {1}' -f $k, $params[$k]) }
    }
    Say ''
}

function Invoke-Validate($api, $doc) {
    <#
    .SYNOPSIS
        The server half of a dry-run: asks Kraken to check every
        order WITHOUT placing it.
    .DESCRIPTION
        Sends each order to Kraken's AddOrder endpoint with
        validate=true. Kraken runs all its own checks (permissions,
        balances, price rules) and answers OK or with an error, but
        places nothing. Any failure stops the script, and nothing is
        placed.

        For each OK order it also shows "Kraken reads this as: ...",
        Kraken's own one-line description of the order, a good final
        check that it means what you intended.
    .PARAMETER api
        The connection from Get-Api.
    .PARAMETER doc
        The checked order file.
    .OUTPUTS
        Nothing. Prints OK or FAILED for each order.
    .EXAMPLE
        PS> Invoke-Validate $api $doc

        Has Kraken check each order in the file.
    .NOTES
        This is what makes the default dry-run safe: validate=true
        is added to every order here.
    #>
    Say ('=' * 60)
    Say "SERVER VALIDATION $EM validate=true (no orders placed)"
    Say ('=' * 60)
    $failures = 0
    $count = $doc.Orders.Count
    $i = 0
    foreach ($order in $doc.Orders) {
        $i++
        $label = [string](Get-Field $order 'label' "order $i")
        $params = Get-ApiParams $order
        # validate=true tells Kraken: check this order but do NOT place it.
        $params['validate'] = 'true'
        $resp = Invoke-KrakenPrivate $api 'AddOrder' $params
        $errs = @(Get-Field $resp 'error' @())
        if ($errs.Count -gt 0) {
            Say "  [$i/$count] FAILED  $label"
            Say "        $(Format-TextList $errs)"
            $failures++
        } else {
            $descr = [string](Get-Field (Get-Field $resp.result 'descr') 'order' '')
            Say "  [$i/$count] OK      $label"
            if ($descr) { Say "        Kraken reads this as: $descr" }
        }
    }
    Say ''
    if ($failures -gt 0) {
        Stop-WithError "$failures order(s) failed server validation $EM nothing was placed"
    }
    Say 'All orders passed server validation.'
    Say ''
}

function Write-TradeLog($entry) {
    <#
    .SYNOPSIS
        Adds one line to logs/trade_log.jsonl, the permanent record
        of live actions.
    .DESCRIPTION
        Each line is one JSON object: a live order, a cancel or a
        withdrawal, with its time, account, the exact values sent,
        Kraken's answer and any error. The file is only ever added
        to: earlier lines are never changed or removed. kraken.py
        writes to the same file in the same way, so the history is
        complete whichever script you use. The logs folder is
        created if needed.
    .PARAMETER entry
        The record to add, as an ordered table.
    .OUTPUTS
        Nothing.
    .EXAMPLE
        PS> Write-TradeLog ([ordered]@{ ts = (Get-UtcNow); event = 'cancel_order'; txid = 'OABC' })

        Appends that record as one line.
    #>
    $dir = Split-Path -Parent $LogFile
    if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir }
    $line = ConvertTo-Json -InputObject $entry -Compress -Depth 10
    # AppendAllText only ever adds to the end of the file. "`n" ends the line.
    # UTF8Encoding($false) writes plain UTF-8 text, the same as kraken.py.
    [IO.File]::AppendAllText($LogFile, $line + "`n", (New-Object Text.UTF8Encoding($false)))
}

function Get-LogErrors($errs) {
    <#
    .SYNOPSIS
        Turns Kraken's error list into plain text for the log, or
        $null when there was no error.
    .DESCRIPTION
        So that the log's "error" field is either null (success) or
        a list of messages, exactly as kraken.py writes it.
    .PARAMETER errs
        Kraken's error list (may be empty or $null).
    .OUTPUTS
        [string[]] The messages, or $null.
    .EXAMPLE
        PS> Get-LogErrors @()

        Returns $null.
    .EXAMPLE
        PS> Get-LogErrors @('EOrder:Insufficient funds')

        Returns that one message as a list.
    #>
    $all = @($errs | Where-Object { $null -ne $_ })
    if ($all.Count -eq 0) { return $null }
    return ,[string[]]@($all | ForEach-Object { [string]$_ })
}

function Invoke-PlaceLive($api, $doc, [string]$account, [string]$sourceFile) {
    <#
    .SYNOPSIS
        Places REAL orders. The only function that does.
    .DESCRIPTION
        Steps:
          1. Print a warning and wait for you to type CONFIRM exactly (capital
             letters). Anything else, including just pressing Enter, stops here
             with nothing sent.
          2. Send the orders one at a time. After each, write a log line, whether
             it succeeded or failed, and show the order ID Kraken assigned.
          3. On the first failure, print a summary and stop. Orders already sent
             before the failure STAY on Kraken, so the summary warns not to run
             the same file again as it is (those orders would be placed twice).

        If the connection drops while an order is being sent, nobody
        can know whether Kraken received it. That is logged as
        "outcome unknown" and the summary says to check open-orders
        before doing anything else.
    .PARAMETER api
        The connection from Get-Api.
    .PARAMETER doc
        The checked order file (it has already passed the
        preflight).
    .PARAMETER account
        The account name, for the warning and the log.
    .PARAMETER sourceFile
        The order file's path, recorded in the log.
    .OUTPUTS
        Nothing. Ends the script with exit 1 on a failure, or exit 0
        if you don't confirm.
    .EXAMPLE
        PS> ./Kraken.ps1 place orders/x.json --account main --live

        The way this is reached: preflight, the order list, then the
        CONFIRM question.
    .NOTES
        Per CLAUDE.md, only you run --live. Claude prepares and
        dry-runs the file and hands you the command.
    #>
    $orders = $doc.Orders
    $count = $orders.Count
    Say ('!' * 60)
    Say "  WARNING: This will place $count REAL order(s) on the"
    Say "  '$account' Kraken account."
    Say ('!' * 60)
    Say ''
    $answer = Read-Answer "Type CONFIRM to place all $count orders, or anything else to abort: "
    if ($answer.Trim() -cne 'CONFIRM') {
        Say 'Aborted.'
        exit 0
    }
    Say ''

    Say ('=' * 60)
    Say 'PLACING ORDERS'
    Say ('=' * 60)
    $results = [System.Collections.Generic.List[object]]::new()
    $i = 0
    foreach ($order in $orders) {
        $i++
        $label = [string](Get-Field $order 'label' "order $i")
        Say ''
        Say "[$i/$count] $label"
        $params = Get-ApiParams $order
        # This line places the real order.
        try {
            # This catch below only handles network failures; anything else still
            # stops the script through Main.
            $resp = Invoke-KrakenPrivate $api 'AddOrder' $params
        } catch [KrakenNetworkException] {
            # Network failure mid-request: the order may or may not exist.
            $reason = $_.Exception.Message
            Write-TradeLog ([ordered]@{
                ts = (Get-UtcNow); event = 'add_order'; account = $account
                source_file = $sourceFile; label = $label; params = $params
                txid = $null; descr = ''; outcome = 'unknown'
                error = @("network error, outcome unknown: $reason")
            })
            Say "  NETWORK ERROR: $reason"
            Say '  Kraken may or may not have received this order.'
            Show-PlaceSummary $results $label $true
            exit 1
        }
        $ts = Get-UtcNow
        $errs = Get-LogErrors (Get-Field $resp 'error' @())
        $txid = $null
        $descr = ''
        if ($null -eq $errs) {
            $txids = @(Get-Field $resp.result 'txid' @())
            if ($txids.Count -gt 0) { $txid = ($txids -join ', ') }
            $descr = [string](Get-Field (Get-Field $resp.result 'descr') 'order' '')
        }
        Write-TradeLog ([ordered]@{
            ts = $ts; event = 'add_order'; account = $account
            source_file = $sourceFile; label = $label; params = $params
            txid = $txid; descr = $descr; error = $errs
        })
        if ($null -ne $errs) {
            Say "  FAILED: $(Format-TextList $errs)"
            Show-PlaceSummary $results $label $false
            exit 1
        }
        $shownId = $txid
        if (-not $shownId) { $shownId = '(no txid returned)' }
        Say "  Order ID  : $shownId"
        Say '  Status    : open'
        Say "  Timestamp : $ts"
        $results.Add(@{ Label = $label; Txid = $txid; Order = $order })
    }
    Show-PlaceSummary $results $null $false
}

function Show-PlaceSummary($results, $failedAt, [bool]$outcomeUnknown) {
    <#
    .SYNOPSIS
        Prints the summary after a live run: what was placed, where
        it stopped, totals.
    .DESCRIPTION
        Lists each order that went through with its Kraken ID, where
        the run stopped (if it did), and the total volume placed per
        pair and side. If it stopped partway after placing
        something, or the outcome of an order is unknown, it adds
        the "DO NOT re-run this order file as it is" warning.
    .PARAMETER results
        The orders placed so far (label, txid, order).
    .PARAMETER failedAt
        The label of the order where it stopped, or $null if all
        went through.
    .PARAMETER outcomeUnknown
        $true if that order's connection dropped, so it may or may
        not exist.
    .OUTPUTS
        Nothing. Prints the summary.
    .EXAMPLE
        PS> Show-PlaceSummary $results 'O2' $false

        Summary for a run that stopped at order O2.
    #>
    Say ''
    Say ('=' * 60)
    Say 'SUMMARY'
    Say ('=' * 60)
    $totals = [ordered]@{}
    foreach ($r in $results) {
        Say "  OK       $($r.Label)"
        Say "           ID: $($r.Txid)"
        $o = $r.Order
        $key = "$($o['pair'])|$($o['type'])"
        $sofar = [decimal]0
        if ($totals.Contains($key)) { $sofar = $totals[$key] }
        $totals[$key] = $sofar + (ConvertTo-Dec $o['volume'])
    }
    if ($failedAt) {
        Say ''
        Say "  STOPPED at: $failedAt"
    }
    foreach ($key in $totals.Keys) {
        # The key was built as "PAIR|side"; Split('|') gives the two parts back,
        # and they go into $pair and $side.
        $pair, $side = $key.Split('|')
        Say ''
        Say "  Total $side volume placed on ${pair}: $(Format-Thousands $totals[$key])"
    }
    if ($failedAt -and ($results.Count -gt 0 -or $outcomeUnknown)) {
        Say ''
        Say '  !! DO NOT re-run this order file as it is. !!'
        if ($results.Count -gt 0) {
            Say "  The $($results.Count) order(s) marked OK above ARE placed and stay open."
        }
        if ($outcomeUnknown) {
            Say "  '$failedAt' lost its connection mid-request and may or may not have been placed."
        }
        Say '  Run open-orders first, then remove the orders that are already'
        Say '  on Kraken from the file (or make a new file) before placing the rest.'
    }
    Say ('=' * 60)
}

function Invoke-Place($a) {
    <#
    .SYNOPSIS
        The "place" command: dry-run (the default) or live placement
        of an order file.
    .DESCRIPTION
        Steps:
          1. Connect to the account (Get-Api), then load and check the order file
             (Read-OrderFile).
          2. Run the preflight checks (Invoke-Preflight).
          3a. WITHOUT --live (a dry-run): show the orders, have Kraken check each
              one with validate=true (Invoke-Validate), and print the --live
              command to use next. Nothing is placed.
          3b. WITH --live: show the orders and hand over to Invoke-PlaceLive,
              which asks for CONFIRM before sending anything.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: file, account,
        live.
    .OUTPUTS
        Nothing. Prints the checks and results.
    .EXAMPLE
        PS> ./Kraken.ps1 place orders/2026-09-07_main_SOLUSD_buy-ladder.json --account main

        A dry-run: checks everything, places nothing.
    .EXAMPLE
        PS> ./Kraken.ps1 place orders/2026-09-07_main_SOLUSD_buy-ladder.json --account main --live

        Places the orders for real after you type CONFIRM.
    .NOTES
        Re-run the dry-run after ANY change to an order file.
    #>
    $api = Get-Api $a.account
    $doc = Read-OrderFile $a.file $a.account
    if ($doc.Description) {
        Say "Order file : $($a.file)"
        Say "Description: $($doc.Description)"
        Say ''
    }

    Invoke-Preflight $api $doc

    # Dry-run is the default: without --live the function ends here.
    if (-not $a.live) {
        Show-Orders $doc "DRY-RUN $EM Orders that WOULD be sent to Kraken"
        Invoke-Validate $api $doc
        Say 'Dry-run complete. Nothing was placed.'
        Say 'To place for real, run:'
        Say "  ./Kraken.ps1 place $($a.file) --account $($a.account) --live"
        return
    }

    Show-Orders $doc "LIVE MODE $EM Orders to be placed on Kraken"
    Invoke-PlaceLive $api $doc $a.account $a.file
}


# =============================================================================
# split: generate order files (never touches the private API)
# =============================================================================
# "split" builds an order file and stops there. It reads only public pair
# rules and never connects to an account. Three shapes:
#   ladder   one total spread across several prices, e.g. buy 1 BTC as five
#            orders stepping from 60,000 down to 56,000
#   chunk    one total cut into N equal orders at the SAME price
#   iceberg  one order that shows only part of its size in the order book
# The split is exact: the pieces always add up to the total you asked for.
# The next step is always a dry-run of the file it wrote.

function Get-AllocatedVolumes([decimal]$total, $weights, [int]$lotDecimals) {
    <#
    .SYNOPSIS
        Splits a total volume into pieces proportional to weights,
        adding up EXACTLY to the total.
    .DESCRIPTION
        Example: total 1.0 split three equal ways with 8 decimals.
          Step 1. Each piece gets its exact share rounded down:
                  0.33333333, 0.33333333, 0.33333333 (sum 0.99999999).
          Step 2. The leftover 0.00000001 goes, one smallest unit at a time, to
                  the pieces that lost the most in rounding (ties: earliest first):
                  0.33333334, 0.33333333, 0.33333333 (sum exactly 1.0).
          Step 3. Double-check the sum is exact; stop if it ever isn't.

        The total must itself fit the pair's decimals (a multiple of
        the "quantum", the smallest step, e.g. 0.00000001 for 8
        decimals), and every weight must be above zero.
    .PARAMETER total
        The total volume to split.
    .PARAMETER weights
        One weight per piece, e.g. 1,1,2 gives the last piece twice
        as much.
    .PARAMETER lotDecimals
        How many decimals a volume may have on this pair.
    .OUTPUTS
        [decimal[]] One volume per weight, each with exactly
        lotDecimals decimals.
    .EXAMPLE
        PS> Get-AllocatedVolumes ([decimal]1) @(1, 1, 1) 8

        Returns 0.33333334, 0.33333333, 0.33333333.
    #>
    $weights = @($weights)
    if ($weights.Count -eq 0 -or @($weights | Where-Object { $_ -le 0 }).Count -gt 0) {
        Stop-WithError 'Need at least one piece, and every weight must be greater than zero'
    }
    # Example: total 1.0 split three equal ways with 8 decimals.
    #   Step 1. Each level gets its exact share rounded down:
    #           0.33333333, 0.33333333, 0.33333333 (sum 0.99999999).
    #   Step 2. The leftover 0.00000001 goes, one smallest unit at a time,
    #           to the levels that lost the most in rounding:
    #           0.33333334, 0.33333333, 0.33333333 (sum exactly 1.0).
    #   Step 3. Double-check the sum is exact; stop if it ever isn't.
    # "quantum" is the smallest step allowed, e.g. 0.00000001 for 8 decimals.
    $quantum = [decimal]1 / (Get-PowerOfTen $lotDecimals)
    if ($total % $quantum -ne 0) {
        Stop-WithError "Total volume $(Format-Plain $total) is not a multiple of the lot size $(Format-Plain $quantum)"
    }
    $wsum = [decimal]0
    foreach ($w in $weights) { $wsum += $w }
    $raw = [decimal[]]::new($weights.Count)
    $shares = [decimal[]]::new($weights.Count)
    $allocated = [decimal]0
    for ($i = 0; $i -lt $weights.Count; $i++) {
        $raw[$i] = $total * $weights[$i] / $wsum
        $shares[$i] = Get-QuantizedDown $raw[$i] $lotDecimals
        $allocated += $shares[$i]
    }
    $remainder = $total - $allocated
    $ranked = @(0..($weights.Count - 1) | ForEach-Object {
        [pscustomobject]@{ Index = $_; Lost = $raw[$_] - $shares[$_] }
    } | Sort-Object -Property @{ Expression = 'Lost'; Descending = $true },
                              @{ Expression = 'Index'; Descending = $false })
    $n = 0
    while ($remainder -gt 0) {
        # % is the remainder after division, so this cycles through the ranked
        # pieces: 0, 1, 2, 0, 1, 2, ...
        $target = $ranked[$n % $ranked.Count].Index
        $shares[$target] += $quantum
        $remainder -= $quantum
        $n++
    }
    $sum = [decimal]0
    foreach ($s in $shares) { $sum += $s }
    if ($sum -ne $total) { Stop-WithError 'allocation invariant violated' }
    for ($i = 0; $i -lt $shares.Count; $i++) {
        $shares[$i] = [decimal]::Parse((Format-Fixed $shares[$i] $lotDecimals), $Inv)
    }
    return ,$shares
}

function Get-OffsetFactor([string]$offset) {
    <#
    .SYNOPSIS
        Turns a percentage offset into a multiplier: '-3%' -> 0.97,
        '+2.5%' -> 1.025.
    .DESCRIPTION
        Used by --limit-offset to derive price2 from price for the
        *-limit order types: a trigger at 100 with -3% gives a limit
        of 97.
    .PARAMETER offset
        The offset text, e.g. '-3%'.
    .OUTPUTS
        [decimal]
    .EXAMPLE
        PS> Get-OffsetFactor '-3%'

        Returns 0.97.
    #>
    $text = $offset.Trim().TrimEnd('%')
    $value = [decimal]0
    if (-not [decimal]::TryParse($text, $FloatStyle, $Inv, [ref]$value)) {
        Stop-WithError "Bad --limit-offset '$offset' (expected e.g. -3%)"
    }
    return [decimal]1 + $value / 100
}

function Write-OrderDoc($a, $orders, [string]$description) {
    <#
    .SYNOPSIS
        Saves a generated order file.
    .DESCRIPTION
        The file records the account, a description, the exact
        command that made it ("generated_by") and when ("created"),
        followed by the orders. It refuses to overwrite an existing
        file unless --force was given, and creates the folder if
        needed. The file is written as UTF-8 without a byte-order
        mark, so kraken.py can read it too.

        Afterwards it prints the dry-run command to run next.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: account, output,
        force.
    .PARAMETER orders
        The orders to save.
    .PARAMETER description
        A one-line summary, e.g. "SOLUSD buy ladder - 5 levels,
        total 10".
    .OUTPUTS
        Nothing. Writes the file and prints its name.
    .EXAMPLE
        PS> Write-OrderDoc $a $orders 'SOLUSD buy split into 3 chunks @ 50'

        Writes the file named by --output.
    #>
    $orderArray = [object[]]::new($orders.Count)
    $n = 0
    foreach ($o in $orders) { $orderArray[$n] = $o; $n++ }
    $doc = [ordered]@{
        version      = 1
        account      = $a.account
        description  = $description
        generated_by = $script:CommandLine
        created      = (Get-UtcNow)
        orders       = $orderArray
    }
    $out = $a.output
    # The full path of the file to write (it doesn't have to exist yet).
    $fullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($out)
    $parent = Split-Path -Parent $fullPath
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        $null = New-Item -ItemType Directory -Path $parent -Force
    }
    if ((Test-Path -LiteralPath $fullPath) -and -not $a.force) {
        Stop-WithError "$out already exists $EM pass --force to overwrite"
    }
    $json = ConvertTo-Json -InputObject $doc -Depth 10
    [IO.File]::WriteAllText($fullPath, $json + "`n", (New-Object Text.UTF8Encoding($false)))
    Say ''
    Say "Wrote $out"
    Say 'Review it, then dry-run:'
    Say "  ./Kraken.ps1 place $out --account $($a.account)"
}

function Show-SplitTable($rows, [decimal]$total) {
    <#
    .SYNOPSIS
        Prints a split as a table with a running total and an
        exactness check.
    .DESCRIPTION
        One row per order: price, volume, share of the total, and
        running sum. The last line says "exact" (with a check mark)
        when the pieces add up to the total. "MISMATCH" would mean
        something is wrong: stop and don't use the file.
    .PARAMETER rows
        One item per order with .Price (text) and .Volume (number).
    .PARAMETER total
        The total the volumes must add up to.
    .OUTPUTS
        Nothing. Prints the table.
    .EXAMPLE
        PS> Show-SplitTable $rows ([decimal]10)

        Prints the table for a 10-unit split.
    #>
    Say ''
    Say ('{0,-3} {1,16} {2,20} {3,10}   {4,20}' -f '#', 'Price', 'Volume', '% of total', 'Running sum')
    Say ('-' * 76)
    $running = [decimal]0
    $i = 0
    foreach ($row in $rows) {
        $i++
        $running += $row.Volume
        $pct = Format-Fixed (Get-QuantizedPrice ($row.Volume / $total * 100) 2) 2
        Say ('{0,-3} {1,16} {2,20} {3,9}%   {4,20}' -f $i, $row.Price, (Format-Plain $row.Volume),
             $pct, (Format-Plain $running))
    }
    $match = "$CROSS MISMATCH"
    if ($running -eq $total) { $match = "$CHECK exact" }
    Say ''
    Say "Total: $(Format-Plain $running) / $(Format-Plain $total)  $match"
}

function Invoke-SplitLadder($a) {
    <#
    .SYNOPSIS
        The "split ladder" command: spreads one total across several
        prices and writes an order file.
    .DESCRIPTION
        Places nothing and never connects to an account; it only reads
        public pair rules. Steps:
          1. Fetch the pair's rules.
          2. Work out the prices: your explicit --prices list, or evenly spaced
             from --price-start to --price-end (start 100, end 80, 5 levels gives
             100, 95, 90, 85, 80), rounded to the pair's decimals.
          3. Work out the weights: equal by default, or --weights (1,2,3 puts
             three times as much at the last price as at the first).
          4. Split the total by those weights (Get-AllocatedVolumes). Every piece
             must meet the pair minimum.
          5. Build one order per level. With --limit-offset, price2 is derived
             from price (trigger 100 with -3% gives a limit of 97).
          6. Print the table and write the file.

        Trailing stops are refused: their "price" is an offset such
        as +5%, not a price level, so a ladder of prices doesn't
        apply. Write those by hand.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: pair, side,
        total-volume, levels, price-start, price-end, prices,
        weights, ordertype, limit-offset, trigger, oflags, tif,
        account, output, force.
    .OUTPUTS
        Nothing. Prints the table and writes the order file.
    .EXAMPLE
        PS> ./Kraken.ps1 split ladder --pair SOLUSD --side buy --total-volume 10 --levels 5 --price-start 95 --price-end 75 --oflags post --account main -o orders/2026-09-07_main_SOLUSD_buy-ladder.json

        Five post-only buys of 2 SOL each, from 95 down to 75.
    #>
    if ($a.ordertype.StartsWith('trailing-stop')) {
        Stop-WithError ("split ladder can't build '$($a.ordertype)' orders: their price " +
            "is an offset such as `"+5%`", not a price level. Write that order " +
            "file by hand (see 'A note on trailing stops' in README.md)")
    }
    $total = ConvertTo-Number $a.'total-volume' '--total-volume' -Positive
    $info = (Get-PairInfo @($a.pair))[$a.pair]
    $lotDecimals = [int](Get-Field $info 'lot_decimals')
    $pairDecimals = [int](Get-Field $info 'pair_decimals')
    $orderMin = ConvertTo-Dec (Get-Field $info 'ordermin' '0')

    $prices = [System.Collections.Generic.List[decimal]]::new()
    if ($a.prices) {
        foreach ($p in $a.prices.Split(',')) { $prices.Add((ConvertTo-Number $p '--prices entry' -Positive)) }
        $levels = $prices.Count
    } else {
        if (-not ($a.'price-start' -and $a.'price-end' -and $a.levels)) {
            Stop-WithError 'Provide either --prices, or --price-start/--price-end/--levels'
        }
        $levels = [int]$a.levels
        $start = ConvertTo-Number $a.'price-start' '--price-start' -Positive
        $end = ConvertTo-Number $a.'price-end' '--price-end' -Positive
        if ($levels -lt 2) {
            Stop-WithError '--levels must be at least 2 (use split iceberg/chunk for one order)'
        }
        $step = ($end - $start) / ($levels - 1)
        for ($i = 0; $i -lt $levels; $i++) {
            $q = Get-QuantizedPrice ($start + $step * $i) $pairDecimals
            $prices.Add([decimal]::Parse((Format-Fixed $q $pairDecimals), $Inv))
        }
    }

    # No price may have more decimal places than the pair allows (trailing
    # zeros don't count, the same rule the preflight uses).
    foreach ($p in $prices) {
        if ((Get-DecimalPlaces $p) -gt $pairDecimals) {
            Stop-WithError "Price $(Format-Plain $p) exceeds $pairDecimals decimal places for $($a.pair)"
        }
    }

    $weights = [System.Collections.Generic.List[decimal]]::new()
    if ($a.weights) {
        foreach ($w in $a.weights.Split(',')) { $weights.Add((ConvertTo-Number $w '--weights entry' -Positive)) }
        if ($weights.Count -ne $levels) {
            Stop-WithError "--weights has $($weights.Count) entries but there are $levels levels"
        }
    } else {
        for ($i = 0; $i -lt $levels; $i++) { $weights.Add([decimal]1) }
    }
    $wsum = [decimal]0
    foreach ($w in $weights) { $wsum += $w }

    $shares = Get-AllocatedVolumes $total $weights $lotDecimals
    for ($i = 0; $i -lt $shares.Count; $i++) {
        if ($shares[$i] -lt $orderMin) {
            Stop-WithError ("Level $($i + 1) volume $(Format-Plain $shares[$i]) is below pair minimum " +
                "$(Format-Plain $orderMin) $EM use fewer levels or adjust weights")
        }
    }

    $factor = $null
    if ($a.'limit-offset') { $factor = Get-OffsetFactor $a.'limit-offset' }
    $rule = $OrdertypePrices[$a.ordertype]
    $orders = [System.Collections.Generic.List[object]]::new()
    $rows = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $levels; $i++) {
        $price = $prices[$i]
        $pct = Format-Fixed (Get-QuantizedPrice ($weights[$i] / $wsum * 100) 1) 1
        $order = [ordered]@{
            label     = "L$($i + 1) $EM $($a.ordertype) $($a.side) $pct% @ $(Format-Plain $price)"
            pair      = $a.pair
            type      = $a.side
            ordertype = $a.ordertype
            price     = (Format-Plain $price)
            volume    = (Format-Plain $shares[$i])
        }
        if ($null -ne $factor) {
            $order['price2'] = Format-Fixed (Get-QuantizedPrice ($price * $factor) $pairDecimals) $pairDecimals
        }
        if ($a.trigger) { $order['trigger'] = $a.trigger }
        if ($a.oflags) { $order['oflags'] = $a.oflags }
        $order['timeinforce'] = $a.tif
        # Make price2 fit the order type: required types without
        # --limit-offset abort; types that forbid price2 have it removed.
        if ($rule.Required -ccontains 'price2' -and -not $order.Contains('price2')) {
            Stop-WithError "ordertype '$($a.ordertype)' needs --limit-offset to derive price2"
        }
        if ($rule.Forbidden -ccontains 'price2' -and $order.Contains('price2')) { $order.Remove('price2') }
        $orders.Add($order)
        $rows.Add([pscustomobject]@{ Price = (Format-Plain $price); Volume = $shares[$i] })
    }

    Show-SplitTable $rows $total
    Write-OrderDoc $a $orders "$($a.pair) $($a.side) ladder $EM $levels levels, total $(Format-Plain $total)"
}

function Invoke-SplitChunk($a) {
    <#
    .SYNOPSIS
        The "split chunk" command: cuts one total into N equal limit
        orders at the same price.
    .DESCRIPTION
        Places nothing. Useful to stay under a size limit, or to be
        able to cancel part of a position later. The pieces add up
        exactly to the total, and each must meet the pair minimum.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: pair, side, price,
        total-volume, chunks, oflags, tif, account, output, force.
    .OUTPUTS
        Nothing. Prints the table and writes the order file.
    .EXAMPLE
        PS> ./Kraken.ps1 split chunk --pair XRPUSD --side sell --price 3.10 --total-volume 100 --chunks 3 --account main -o orders/2026-12-05_main_XRPUSD_chunks.json

        Three sells: 33.33333334, 33.33333333 and 33.33333333 XRP at
        3.10.
    #>
    $total = ConvertTo-Number $a.'total-volume' '--total-volume' -Positive
    $null = ConvertTo-Number $a.price '--price' -Positive
    $info = (Get-PairInfo @($a.pair))[$a.pair]
    $lotDecimals = [int](Get-Field $info 'lot_decimals')
    $orderMin = ConvertTo-Dec (Get-Field $info 'ordermin' '0')

    $chunks = [int]$a.chunks
    $weights = @(1..$chunks | ForEach-Object { [decimal]1 })
    $shares = Get-AllocatedVolumes $total $weights $lotDecimals
    for ($i = 0; $i -lt $shares.Count; $i++) {
        if ($shares[$i] -lt $orderMin) {
            Stop-WithError "Chunk $($i + 1) volume $(Format-Plain $shares[$i]) is below pair minimum $(Format-Plain $orderMin)"
        }
    }

    $orders = [System.Collections.Generic.List[object]]::new()
    $rows = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $shares.Count; $i++) {
        $order = [ordered]@{
            label       = "C$($i + 1)/$chunks $EM limit $($a.side) @ $($a.price)"
            pair        = $a.pair
            type        = $a.side
            ordertype   = 'limit'
            price       = $a.price
            volume      = (Format-Plain $shares[$i])
            timeinforce = $a.tif
        }
        if ($a.oflags) { $order['oflags'] = $a.oflags }
        $orders.Add($order)
        $rows.Add([pscustomobject]@{ Price = $a.price; Volume = $shares[$i] })
    }

    Show-SplitTable $rows $total
    Write-OrderDoc $a $orders "$($a.pair) $($a.side) split into $chunks chunks @ $($a.price)"
}

function Invoke-SplitIceberg($a) {
    <#
    .SYNOPSIS
        The "split iceberg" command: one limit order that shows only
        part of its size in the order book.
    .DESCRIPTION
        Places nothing. The order is for the full --total-volume,
        but only --display of it is visible at a time; as the
        visible part fills, Kraken shows the next piece. Kraken
        requires the visible part to be at least the pair minimum,
        at most the full volume, and at least 1/25 of it.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: pair, side, price,
        total-volume, display, oflags, tif, account, output, force.
    .OUTPUTS
        Nothing. Prints the table and writes the order file.
    .EXAMPLE
        PS> ./Kraken.ps1 split iceberg --pair XBTUSD --side buy --price 75000 --total-volume 0.5 --display 0.05 --account main -o orders/2026-12-05_main_XBTUSD_iceberg.json

        Buy 0.5 BTC at 75,000, showing 0.05 at a time.
    #>
    $vol = ConvertTo-Number $a.'total-volume' '--total-volume' -Positive
    $dvol = ConvertTo-Number $a.display '--display' -Positive
    $null = ConvertTo-Number $a.price '--price' -Positive
    $info = (Get-PairInfo @($a.pair))[$a.pair]
    $orderMin = ConvertTo-Dec (Get-Field $info 'ordermin' '0')

    if ($dvol -lt $orderMin) {
        Stop-WithError "Display volume $(Format-Plain $dvol) is below pair minimum $(Format-Plain $orderMin)"
    }
    if ($dvol -gt $vol) {
        Stop-WithError "Display volume $(Format-Plain $dvol) exceeds total volume $(Format-Plain $vol)"
    }
    if ($dvol -lt $vol / 25) {
        $minimum = Get-QuantizedDown ($vol / 25) ([int](Get-Field $info 'lot_decimals'))
        Stop-WithError "Kraken requires display volume $GE 1/25 of total ($(Format-Plain $minimum))"
    }

    $order = [ordered]@{
        label       = "Iceberg $EM limit $($a.side) $($a.'total-volume') @ $($a.price) (display $($a.display))"
        pair        = $a.pair
        type        = $a.side
        ordertype   = 'limit'
        price       = $a.price
        volume      = $a.'total-volume'
        displayvol  = $a.display
        timeinforce = $a.tif
    }
    if ($a.oflags) { $order['oflags'] = $a.oflags }

    Show-SplitTable @([pscustomobject]@{ Price = $a.price; Volume = $vol }) $vol
    Write-OrderDoc $a @($order) "$($a.pair) $($a.side) iceberg @ $($a.price), display $($a.display)"
}


# =============================================================================
# Withdrawals. Available whenever the account's API key has Kraken's
# "Withdraw Funds" permission; without it Kraken refuses and we explain how
# to turn it on. Funds can only go to addresses already saved (and
# email-verified) in the Kraken web UI. The API cannot add addresses; it
# refers to them by the name ("key") you gave them there. Dry-run unless
# --live.
# =============================================================================

function Assert-WithdrawOk($resp, [string]$endpoint) {
    <#
    .SYNOPSIS
        Like Assert-NoError, but explains how to turn withdrawals on
        when Kraken says "Permission denied".
    .DESCRIPTION
        Withdrawals only work if the account's API key has Kraken's
        "Withdraw Funds" permission. That checkbox on Kraken's
        website is the on/off switch. When it is off, this points
        you to "Optional. Withdrawals" in SETUP.md instead of
        showing Kraken's bare error.
    .PARAMETER resp
        Kraken's reply.
    .PARAMETER endpoint
        The endpoint name, used in the message.
    .OUTPUTS
        Nothing. Returns quietly if there was no error.
    .EXAMPLE
        PS> Assert-WithdrawOk $resp 'WithdrawAddresses'

        Stops with the explanation if withdrawals are off.
    #>
    $errs = @(Get-Field $resp 'error' @())
    if (@($errs | Where-Object { ([string]$_).Contains('Permission denied') }).Count -gt 0) {
        Stop-WithError ("Kraken ${endpoint}: permission denied. Withdrawals are off for " +
            "this account's API key. To turn them on, edit the key on Kraken " +
            "and enable 'Withdraw Funds'. See 'Optional. Withdrawals' in SETUP.md")
    }
    Assert-NoError $resp $endpoint
}

function Resolve-Asset([string]$asset) {
    <#
    .SYNOPSIS
        Turns an asset name you typed into Kraken's two names for
        it.
    .DESCRIPTION
        Kraken has a short name people type (BTC is "XBT") and a
        balance code (XBT's is "XXBT"). Asking for "BTC" gets an
        answer under a non-balance name, so the function asks a
        second time by the short name to get the balance code. An
        unknown asset stops the script.
    .PARAMETER asset
        What you typed, e.g. 'BTC', 'sol' or 'XRP'.
    .OUTPUTS
        Two values: the short name, then the balance code.
    .EXAMPLE
        PS> $name, $code = Resolve-Asset 'BTC'

        $name becomes XBT and $code becomes XXBT.
    #>
    $resp = Invoke-KrakenPublic 'Assets' ([ordered]@{ asset = $asset.ToUpperInvariant() })
    $errs = @(Get-Field $resp 'error' @())
    if ($errs.Count -gt 0) { Stop-WithError "Unknown asset '$asset': $(Format-TextList $errs)" }
    $altname = [string](Get-Field (Get-Entries $resp.result)[0].Value 'altname')
    $resp = Invoke-KrakenPublic 'Assets' ([ordered]@{ asset = $altname })
    Assert-NoError $resp 'Assets'
    return @($altname, (Get-Entries $resp.result)[0].Key)
}

function Get-AssetDisplayNames {
    <#
    .SYNOPSIS
        Maps Kraken's internal asset codes to the names people type:
        XXRP -> XRP, ZUSD -> USD.
    .DESCRIPTION
        Used by withdraw-status to show readable asset names. If
        Kraken can't be asked, it returns an empty table and the raw
        codes are shown instead.
    .OUTPUTS
        A table of code -> name.
    .EXAMPLE
        PS> (Get-AssetDisplayNames)['XXRP']

        Returns XRP.
    #>
    $names = @{}
    $resp = Invoke-KrakenPublic 'Assets'
    if (@(Get-Field $resp 'error' @()).Count -gt 0) { return $names }
    foreach ($e in (Get-Entries $resp.result)) { $names[$e.Key] = [string](Get-Field $e.Value 'altname' $e.Key) }
    return $names
}

function Format-Aligned($value, [int]$intWidth = 15, [int]$fracWidth = 10) {
    <#
    .SYNOPSIS
        Formats a number so that decimal points line up in a column.
    .DESCRIPTION
        The whole part is right-aligned and the decimals
        left-aligned, so amounts with different numbers of decimals
        still line up under each other (used by withdraw-status).
    .PARAMETER value
        The number (or number text).
    .PARAMETER intWidth
        Columns for the whole part (default 15).
    .PARAMETER fracWidth
        Columns for the decimals (default 10).
    .OUTPUTS
        [string] The padded text.
    .EXAMPLE
        PS> Format-Aligned '1234.5'

        Returns '          1,234.5         '.
    #>
    $text = Format-Thousands (ConvertTo-Dec $value)
    $dot = $text.IndexOf('.')
    if ($dot -lt 0) { return $text.PadLeft($intWidth) + (' ' * ($fracWidth + 1)) }
    return $text.Substring(0, $dot).PadLeft($intWidth) + '.' + $text.Substring($dot + 1).PadRight($fracWidth)
}

function Get-WithdrawAddresses($api, $asset) {
    <#
    .SYNOPSIS
        Fetches the withdrawal addresses saved on Kraken's website,
        optionally for one asset.
    .DESCRIPTION
        The API can't add addresses. It can only use ones you saved
        and email-confirmed on Kraken's website, referred to by the
        name you gave them there.
    .PARAMETER api
        The connection from Get-Api.
    .PARAMETER asset
        Only this asset's addresses (Kraken's short name, e.g. XRP),
        or $null for all.
    .OUTPUTS
        A list of saved addresses (key = name, asset, address,
        method, verified, memo).
    .EXAMPLE
        PS> Get-WithdrawAddresses $api 'XRP'

        Returns the saved XRP addresses.
    #>
    $params = $null
    if ($asset) { $params = [ordered]@{ asset = $asset } }
    $resp = Invoke-KrakenPrivate $api 'WithdrawAddresses' $params
    Assert-WithdrawOk $resp 'WithdrawAddresses'
    return ,@(Get-Field $resp 'result' @())
}

function Invoke-WithdrawAddresses($a) {
    <#
    .SYNOPSIS
        The "withdraw-addresses" command: lists saved withdrawal
        addresses (read-only).
    .DESCRIPTION
        Shows each saved address with the name to use with --to, the
        asset, whether it has been email-verified, the network, and
        the address (plus memo/tag if any). Use it to copy a name
        exactly for the withdraw command.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: account, asset.
    .OUTPUTS
        Nothing. Prints the table.
    .EXAMPLE
        PS> ./Kraken.ps1 withdraw-addresses --account main --asset XRP

        Lists main's saved XRP addresses.
    #>
    $api = Get-Api $a.account
    $asset = $null
    if ($a.asset) { $asset = (Resolve-Asset $a.asset)[0] }
    $rows = Get-WithdrawAddresses $api $asset
    if ($rows.Count -eq 0) {
        $suffix = '.'
        if ($asset) { $suffix = " for $asset." }
        Say "No saved withdrawal addresses$suffix"
        Say 'Add them in the Kraken web UI: Funding > Withdraw > Add address.'
        return
    }
    $format = '{0,-28} {1,-6} {2,-9} {3,-22} {4}'
    Say ($format -f 'Name (use with --to)', 'Asset', 'Verified', 'Method', 'Address')
    Say ('-' * 110)
    $sorted = $rows | Sort-Object -Property @{ Expression = { [string](Get-Field $_ 'asset' '') } },
                                            @{ Expression = { [string](Get-Field $_ 'key' '') } }
    foreach ($r in $sorted) {
        $addr = [string](Get-Field $r 'address' '')
        if (Get-Field $r 'memo') { $addr += "  memo=$(Get-Field $r 'memo')" }
        $verified = 'NO'
        if (Get-Field $r 'verified') { $verified = 'yes' }
        Say ($format -f [string](Get-Field $r 'key' ''), [string](Get-Field $r 'asset' ''), $verified,
             [string](Get-Field $r 'method' ''), $addr)
    }
}

function Invoke-Withdraw($a) {
    <#
    .SYNOPSIS
        The "withdraw" command: dry-run (the default) or live
        withdrawal to a saved address.
    .DESCRIPTION
        Steps 1-7 are the dry-run and change nothing:
          1. The amount must be a positive number.
          2. Turn the asset name you typed into Kraken's codes (BTC -> XBT / XXBT).
          3. Find the saved address whose Kraken name equals --to. It must match
             exactly one address, and that address must be verified.
          4. The amount must not exceed your balance minus funds held by open
             orders.
          5. The amount must meet Kraken's minimum for that network.
          6. Ask Kraken for a fee quote; stop if it is above --max-fee (if given).
          7. Print the summary: address, network, fee and what will arrive.
             Without --live, stop here.
          8. With --live: you type the address's last 6 characters (proof that you
             looked at it). The request is sent with the address and fee pinned,
             so Kraken itself rejects it if either changed since the quote. The
             result is logged. If the connection drops mid-request, that is logged
             as "outcome unknown" and you are told to check withdraw-status before
             retrying.

        The amount includes Kraken's fee, so slightly less arrives.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: asset, amount, to,
        account, max-fee, live.
    .OUTPUTS
        Nothing. Prints the summary and, for --live, the reference
        ID.
    .EXAMPLE
        PS> ./Kraken.ps1 withdraw XRP 100 --to "My Ledger XRP" --account main

        Dry-run: shows the full address, network, fee and amount
        that would arrive.
    .EXAMPLE
        PS> ./Kraken.ps1 withdraw XRP 100 --to "My Ledger XRP" --account main --live

        Sends for real after you type the address's last 6
        characters.
    .NOTES
        Crypto withdrawals cannot be reversed. Only save addresses
        you control. Per CLAUDE.md, only you run --live.
    #>
    # Step 1
    $amount = ConvertTo-Number $a.amount 'Amount'
    if ($amount -le 0) { Stop-WithError 'Amount must be positive' }
    $maxFee = $null
    if ($null -ne $a.'max-fee') {
        $maxFee = ConvertTo-Number $a.'max-fee' '--max-fee'
        if ($maxFee -lt 0) { Stop-WithError "--max-fee can't be negative" }
    }

    # Step 2
    $api = Get-Api $a.account
    # Resolve-Asset hands back two values; the first goes into $asset, the
    # second into $balanceCode.
    $asset, $balanceCode = Resolve-Asset $a.asset

    # Step 3
    # Keep the saved addresses whose name is exactly --to. (Named $matches_
    # because $matches is a name PowerShell itself uses.)
    $matches_ = @((Get-WithdrawAddresses $api $asset) | Where-Object { [string](Get-Field $_ 'key') -ceq $a.to })
    if ($matches_.Count -eq 0) {
        Stop-WithError ("No saved $asset withdrawal address named '$($a.to)' on " +
            "'$($a.account)'. List them with:`n" +
            "  ./Kraken.ps1 withdraw-addresses --account $($a.account) --asset $asset")
    }
    if ($matches_.Count -gt 1) {
        Stop-WithError "'$($a.to)' matches $($matches_.Count) saved addresses. Rename them in Kraken so the name is unique"
    }
    $dest = $matches_[0]
    if (-not (Get-Field $dest 'verified')) {
        Stop-WithError "Address '$($a.to)' is not verified yet. Confirm it via the Kraken email before withdrawing"
    }

    # Step 4
    $resp = Invoke-KrakenPrivate $api 'BalanceEx'
    Assert-NoError $resp 'BalanceEx'
    $bal = Get-Field $resp.result $balanceCode
    if ($null -eq $bal) { $bal = Get-Field $resp.result $asset }
    $available = [decimal]0
    if ($null -ne $bal) {
        $available = (ConvertTo-Dec (Get-Field $bal 'balance' '0')) - (ConvertTo-Dec (Get-Field $bal 'hold_trade' '0'))
    }
    if ($amount -gt $available) {
        Stop-WithError ("Amount $(Format-Thousands $amount) $asset exceeds available balance " +
            "$(Format-Thousands $available) (balance minus funds held in open orders)")
    }

    # Step 5
    # Kraken answers a below-minimum WithdrawInfo with a bare "Invalid
    # arguments", so check the per-network minimum ourselves first.
    $resp = Invoke-KrakenPrivate $api 'WithdrawMethods' ([ordered]@{ asset = $asset })
    Assert-WithdrawOk $resp 'WithdrawMethods'
    $method = @(@(Get-Field $resp 'result' @()) | Where-Object { (Get-Field $_ 'method') -ceq (Get-Field $dest 'method') })
    $minimum = $null
    if ($method.Count -gt 0 -and (Get-Field $method[0] 'minimum')) { $minimum = ConvertTo-Dec (Get-Field $method[0] 'minimum') }
    if ($null -ne $minimum -and $amount -lt $minimum) {
        Stop-WithError ("Amount $(Format-Thousands $amount) $asset is below Kraken's minimum withdrawal " +
            "of $(Format-Thousands $minimum) $asset on $(Get-Field $dest 'method')")
    }

    # Step 6
    $resp = Invoke-KrakenPrivate $api 'WithdrawInfo' ([ordered]@{ asset = $asset; key = $a.to; amount = $a.amount })
    Assert-WithdrawOk $resp 'WithdrawInfo'
    $info = $resp.result
    $fee = ConvertTo-Dec (Get-Field $info 'fee')
    if ($null -ne $maxFee -and $fee -gt $maxFee) {
        Stop-WithError "Quoted fee $(Format-Thousands $fee) $asset exceeds --max-fee $($a.'max-fee')"
    }

    # Step 7
    $mode = 'DRY-RUN'
    if ($a.live) { $mode = 'LIVE MODE' }
    $network = Get-Field $dest 'method'
    if (-not $network) { $network = Get-Field $info 'method' '' }
    Say ('=' * 60)
    Say "$mode $EM Withdrawal"
    Say ('=' * 60)
    Say "  Asset        : $asset"
    Say "  Amount       : $(Format-Thousands $amount)  (fee comes out of this)"
    Say "  Kraken fee   : $(Format-Thousands $fee)"
    Say "  Arrives      : $(Format-Thousands (ConvertTo-Dec (Get-Field $info 'amount')))"
    Say "  Limit        : $(Format-Thousands (ConvertTo-Dec (Get-Field $info 'limit')))  (max withdrawable now)"
    Say "  To (name)    : $($a.to)"
    Say "  To (address) : $(Get-Field $dest 'address')"
    if (Get-Field $dest 'memo') { Say "  Memo / tag   : $(Get-Field $dest 'memo')" }
    Say "  Network      : $network"
    Say "  Available    : $(Format-Thousands $available) $asset"
    Say ''

    if (-not $a.live) {
        Say 'Dry-run complete. Nothing was withdrawn.'
        Say 'To withdraw for real, run:'
        Say "  ./Kraken.ps1 withdraw $asset $($a.amount) --to `"$($a.to)`" --account $($a.account) --live"
        return
    }

    # Step 8 (live only). Typing the last 6 characters proves you looked at
    # the destination address, not just pressed Enter.
    $address = [string](Get-Field $dest 'address')
    # The last 6 characters: Substring(start) keeps everything from position
    # "length minus 6" onwards.
    $tail = $address.Substring([Math]::Max(0, $address.Length - 6))
    Say ('!' * 60)
    Say "  WARNING: This sends REAL funds off the '$($a.account)' account."
    Say '  Crypto withdrawals cannot be reversed.'
    Say ('!' * 60)
    Say ''
    $answer = Read-Answer 'Type the LAST 6 characters of the destination address to withdraw, or anything else to abort: '
    if ($answer.Trim() -cne $tail) {
        Say 'Aborted.'
        exit 0
    }

    # address + max_fee make Kraken itself reject the request if the saved
    # address changed or the fee rose since the quote shown above.
    $params = [ordered]@{
        asset = $asset; key = $a.to; amount = $a.amount
        address = $address; max_fee = [string](Get-Field $info 'fee')
    }
    # This line sends the real withdrawal. If the connection drops mid-request
    # nobody can know whether Kraken received it, so log that and say to check
    # before retrying (a blind retry could send the money twice).
    try {
        $resp = Invoke-KrakenPrivate $api 'Withdraw' $params
    } catch [KrakenNetworkException] {
        $reason = $_.Exception.Message
        Write-TradeLog ([ordered]@{
            ts = (Get-UtcNow); event = 'withdraw'; account = $a.account
            params = $params; refid = $null; outcome = 'unknown'
            error = @("network error, outcome unknown: $reason")
        })
        Stop-WithError ("Network error while sending the withdrawal: $reason`n" +
            "Kraken may or may not have received it. Do NOT retry until you have checked:`n" +
            "  ./Kraken.ps1 withdraw-status --account $($a.account) --asset $asset")
    }
    $errs = Get-LogErrors (Get-Field $resp 'error' @())
    $refid = $null
    if ($null -eq $errs) { $refid = Get-Field $resp.result 'refid' }
    Write-TradeLog ([ordered]@{
        ts = (Get-UtcNow); event = 'withdraw'; account = $a.account
        params = $params; refid = $refid; error = $errs
    })
    if ($null -ne $errs) { Stop-WithError "Withdraw failed: $(Format-TextList $errs)" }
    Say ''
    Say "Withdrawal submitted. Reference ID: $refid"
    Say "Track it with: ./Kraken.ps1 withdraw-status --account $($a.account) --asset $asset"
}

function Invoke-WithdrawStatus($a) {
    <#
    .SYNOPSIS
        The "withdraw-status" command: recent withdrawals and their
        status (read-only).
    .DESCRIPTION
        Newest first, with amount, fee, status, Kraken's reference
        ID and the blockchain transaction ID once there is one.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: account, asset.
    .OUTPUTS
        Nothing. Prints the table.
    .EXAMPLE
        PS> ./Kraken.ps1 withdraw-status --account main --asset XRP

        Shows main's recent XRP withdrawals.
    #>
    $api = Get-Api $a.account
    $params = $null
    if ($a.asset) { $params = [ordered]@{ asset = (Resolve-Asset $a.asset)[0] } }
    $resp = Invoke-KrakenPrivate $api 'WithdrawStatus' $params
    Assert-WithdrawOk $resp 'WithdrawStatus'
    $rows = @(Get-Field $resp 'result' @())
    if ($rows.Count -eq 0) { Say 'No recent withdrawals.'; return }
    $names = Get-AssetDisplayNames
    Say ('{0,-20} {1,-6} {2,26} {3,22}  {4,-10} {5,-31} {6}' -f 'Time (UTC)', 'Asset', 'Amount', 'Fee',
         'Status', 'RefID', 'TxID')
    Say ('-' * 150)
    $sorted = $rows | Sort-Object -Property @{ Expression = { [double](Get-Field $_ 'time' 0) }; Descending = $true }
    foreach ($r in $sorted) {
        $code = [string](Get-Field $r 'asset' '')
        $assetName = $code
        if ($names.ContainsKey($code)) { $assetName = $names[$code] }
        $txid = Get-Field $r 'txid'
        if (-not $txid) { $txid = '' }
        Say ('{0,-20} {1,-6} {2} {3}  {4,-10} {5,-31} {6}' -f (Format-UnixTime (Get-Field $r 'time' 0)),
             $assetName, (Format-Aligned (Get-Field $r 'amount' '0')), (Format-Aligned (Get-Field $r 'fee' '0') 11),
             [string](Get-Field $r 'status' ''), [string](Get-Field $r 'refid' ''), [string]$txid)
    }
}


# =============================================================================
# cancel / cancel-all
# =============================================================================

# cancel: cancels specific orders by ID.
#   1. Look up the IDs and show them; abort if any is not on this account.
#   2. Ask "Cancel N order(s)? [y/N]". Only "y" continues.
#   3. Cancel each one and log the result. One failure doesn't stop the rest.

function Invoke-CancelOne($api, [string]$account, [string]$txid, [string]$via) {
    <#
    .SYNOPSIS
        Cancels one order, logs the result and prints OK or FAILED.
    .DESCRIPTION
        Shared by cancel and cancel-all. A failure (for example, the
        order filled a moment ago) is printed and logged but doesn't
        stop the caller.
    .PARAMETER api
        The connection from Get-Api.
    .PARAMETER account
        The account name, for the log.
    .PARAMETER txid
        The order ID to cancel.
    .PARAMETER via
        Which command asked: 'cancel' or 'cancel-all' (recorded in
        the log).
    .OUTPUTS
        [bool] $true if Kraken cancelled it.
    .EXAMPLE
        PS> Invoke-CancelOne $api 'main' 'OABC12-XXXXX-YYYYYY' 'cancel'

        Cancels that order on main.
    #>
    $resp = Invoke-KrakenPrivate $api 'CancelOrder' ([ordered]@{ txid = $txid })
    $errs = Get-LogErrors (Get-Field $resp 'error' @())
    Write-TradeLog ([ordered]@{
        ts = (Get-UtcNow); event = 'cancel_order'; account = $account
        txid = $txid; via = $via; error = $errs
    })
    if ($null -ne $errs) {
        Say "  FAILED  ${txid}: $(Format-TextList $errs)"
        return $false
    }
    Say "  OK      $txid cancelled"
    return $true
}

function Invoke-Cancel($a) {
    <#
    .SYNOPSIS
        The "cancel" command: cancels specific orders by ID, after
        you confirm.
    .DESCRIPTION
        Steps:
          1. Look up the IDs and show them. Any ID not found on this account
             stops the script before anything is cancelled.
          2. Ask "Cancel N order(s)? [y/N]". Only "y" continues; just pressing
             Enter means no.
          3. Cancel each one and log the result. One failure doesn't stop the rest.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: txids (a list of
        order IDs), account.
    .OUTPUTS
        Nothing. Prints the orders and results.
    .EXAMPLE
        PS> ./Kraken.ps1 cancel OABC12-XXXXX-YYYYYY --account main

        Shows that order and asks before cancelling it.
    .NOTES
        Per CLAUDE.md, cancelling is your call: Claude hands you the
        command.
    #>
    $api = Get-Api $a.account
    $resp = Invoke-KrakenPrivate $api 'QueryOrders' ([ordered]@{ txid = ($a.txids -join ',') })
    Assert-NoError $resp 'QueryOrders'
    $found = Get-Entries $resp.result
    Say 'Orders to cancel:'
    Say ''
    Show-OrderRows $found
    $foundIds = @($found | ForEach-Object { $_.Key })
    $missing = @($a.txids | Where-Object { $foundIds -cnotcontains $_ })
    if ($missing.Count -gt 0) {
        Stop-WithError "TxID(s) not found on this account: $($missing -join ', ')"
    }
    Say ''
    $answer = Read-Answer "Cancel $($a.txids.Count) order(s)? [y/N] "
    if ($answer.Trim().ToLowerInvariant() -ne 'y') {
        Say 'Aborted.'
        return
    }
    foreach ($txid in $a.txids) {
        $null = Invoke-CancelOne $api $a.account $txid 'cancel'
    }
}

function Invoke-CancelAll($a) {
    <#
    .SYNOPSIS
        The "cancel-all" command: cancels every open order on an
        account, after you type CONFIRM.
    .DESCRIPTION
        Steps:
          1. Show all open orders; you must type CONFIRM.
          2. Cancel exactly the orders that were shown, one at a time, logging
             each. An order placed after the list was shown is NOT touched,
             because you never saw it and so never confirmed it.
          3. Check again and report anything still open.
    .PARAMETER a
        The options you typed, already checked by Read-CommandLine,
        as a table of option name -> value. Uses: account.
    .OUTPUTS
        Nothing. Prints the orders and results.
    .EXAMPLE
        PS> ./Kraken.ps1 cancel-all --account main

        Lists main's open orders and asks for CONFIRM.
    .NOTES
        Per CLAUDE.md, cancelling is your call: Claude hands you the
        command.
    #>
    $api = Get-Api $a.account
    $resp = Invoke-KrakenPrivate $api 'OpenOrders'
    Assert-NoError $resp 'OpenOrders'
    $orders = Get-Entries (Get-Field $resp.result 'open')
    if ($orders.Count -eq 0) {
        Say 'No open orders to cancel.'
        return
    }
    Say "This will cancel ALL $($orders.Count) open order(s) on '$($a.account)':"
    Say ''
    Show-OrderRows $orders
    Say ''
    $answer = Read-Answer 'Type CONFIRM to cancel all of these orders: '
    if ($answer.Trim() -cne 'CONFIRM') {
        Say 'Aborted.'
        return
    }
    Say ''
    $cancelled = 0
    foreach ($e in $orders) {
        if (Invoke-CancelOne $api $a.account $e.Key 'cancel-all') { $cancelled++ }
    }
    Say ''
    Say "Cancelled $cancelled of $($orders.Count) order(s)."
    if ($cancelled -lt $orders.Count) {
        Say 'Some could not be cancelled; an order may have filled meanwhile.'
    }

    $resp = Invoke-KrakenPrivate $api 'OpenOrders'
    Assert-NoError $resp 'OpenOrders'
    $stillOpen = Get-Entries (Get-Field $resp.result 'open')
    if ($stillOpen.Count -gt 0) {
        Say ''
        Say "$($stillOpen.Count) order(s) are still open (including any placed after the list above was shown):"
        Say ''
        Show-OrderRows $stillOpen
        Say ''
        Say 'Run cancel-all again to review and cancel them.'
    } else {
        Say 'No open orders remain.'
    }
}


# =============================================================================
# Commands and options
# =============================================================================
# $Commands lists every command and the options each one accepts:
#   Handler      the function that runs for that command
#   Positional   values given without an option name, in order
#                (e.g. the FILE in "place FILE"); Variadic = one or more
#   Options      each option; Required means the command won't run without
#                it; Type is value (needs a value), flag (on/off), or int
#                (a whole number, optionally between Min and Max)
# Main reads what you typed, checks it against this list, runs the matching
# function, and turns network failures into a clean "ABORTED" message.
# Running "./Kraken.ps1 COMMAND --help" prints this list for a command.

$AccountOption = @{ Type = 'value'; Required = $true; Meta = 'ACCOUNT'
                    Help = 'Account name from accounts.json (e.g. main). Required.' }
$CountOption = @{ Type = 'int'; Min = 1; Max = $MaxHistoryCount; Default = 20; Meta = 'COUNT'
                  Help = "How many to show, 1-$MaxHistoryCount (default 20)" }

function New-SplitOptions([bool]$withPrice) {
    <#
    .SYNOPSIS
        Builds the list of options shared by the three split
        commands.
    .DESCRIPTION
        All three split kinds take --pair, --side, --total-volume,
        --oflags, --tif, --account, --output (or -o) and --force.
        Chunk and iceberg also need one --price for all their
        orders; ladder works out its own prices instead.
    .PARAMETER withPrice
        $true to include the --price option (chunk and iceberg).
    .OUTPUTS
        An ordered table of option name -> option rules.
    .EXAMPLE
        PS> $options = New-SplitOptions $true

        The shared options plus --price.
    #>
    $options = [ordered]@{
        pair           = @{ Type = 'value'; Required = $true; Meta = 'PAIR' }
        side           = @{ Type = 'value'; Required = $true; Choices = @('buy', 'sell'); Meta = '{buy,sell}' }
        'total-volume' = @{ Type = 'value'; Required = $true; Meta = 'VOLUME' }
    }
    if ($withPrice) { $options['price'] = @{ Type = 'value'; Required = $true; Meta = 'PRICE' } }
    $options['oflags'] = @{ Type = 'value'; Meta = 'OFLAGS'; Help = "e.g. 'post' for post-only maker orders" }
    $options['tif'] = @{ Type = 'value'; Default = 'GTC'; Meta = 'TIF'; Help = 'timeinforce (default GTC)' }
    $options['account'] = $AccountOption
    $options['output'] = @{ Type = 'value'; Required = $true; Meta = 'FILE'
                            Help = 'Output order file, e.g. orders/2026-09-07_main_SOLUSD_ladder.json' }
    $options['force'] = @{ Type = 'flag'; Help = 'Overwrite the output file if it exists' }
    return $options
}

# Each entry below is: 'command' = @{ ...its rules... }. Tables inside
# tables: the outer one is keyed by command name, each inner one holds
# Handler (the function to run), Help, and Options (itself a table of
# option name -> that option's rules, e.g. $AccountOption).
$Commands = [ordered]@{
    'accounts' = @{
        Handler = 'Invoke-Accounts'; Help = 'List accounts and where their keys come from (never shows the keys)'
        Options = [ordered]@{ }
    }
    'balance' = @{
        Handler = 'Invoke-Balance'; Help = 'Show non-zero balances'
        Options = [ordered]@{ account = $AccountOption }
    }
    'ticker' = @{
        Handler = 'Invoke-Ticker'; Help = 'Show current prices (public)'
        Variadic = 'pairs'; VariadicMeta = 'PAIR'; Options = [ordered]@{ }
    }
    'pair-info' = @{
        Handler = 'Invoke-PairInfo'; Help = 'Show pair minimums and precision (public)'
        Positional = @('pair'); PositionalMeta = @('PAIR'); Options = [ordered]@{ }
    }
    'open-orders' = @{
        Handler = 'Invoke-OpenOrders'; Help = 'List open orders'
        Options = [ordered]@{ account = $AccountOption }
    }
    'closed-orders' = @{
        Handler = 'Invoke-ClosedOrders'; Help = 'List recent closed orders'
        Options = [ordered]@{ account = $AccountOption; count = $CountOption }
    }
    'trades' = @{
        Handler = 'Invoke-Trades'; Help = 'List recent fills'
        Options = [ordered]@{ account = $AccountOption; count = $CountOption }
    }
    'place' = @{
        Handler = 'Invoke-Place'; Help = 'Place orders from a JSON order file (dry-run unless --live)'
        Positional = @('file'); PositionalMeta = @('FILE')
        Options = [ordered]@{
            account = $AccountOption
            live    = @{ Type = 'flag'; Help = 'Place real orders (requires typing CONFIRM)' }
        }
    }
    'split' = @{ Help = 'Generate an order file (places nothing): ladder, chunk or iceberg' }
    'cancel' = @{
        Handler = 'Invoke-Cancel'; Help = 'Cancel order(s) by TxID'
        Variadic = 'txids'; VariadicMeta = 'TXID'
        Options = [ordered]@{ account = $AccountOption }
    }
    'cancel-all' = @{
        Handler = 'Invoke-CancelAll'; Help = 'Cancel ALL open orders on an account'
        Options = [ordered]@{ account = $AccountOption }
    }
    'withdraw-addresses' = @{
        Handler = 'Invoke-WithdrawAddresses'; Help = 'List withdrawal addresses saved in Kraken (by name)'
        Options = [ordered]@{
            account = $AccountOption
            asset   = @{ Type = 'value'; Meta = 'ASSET'; Help = 'Filter by asset, e.g. SOL, BTC' }
        }
    }
    'withdraw' = @{
        Handler = 'Invoke-Withdraw'; Help = 'Withdraw to a saved address (dry-run unless --live)'
        Positional = @('asset', 'amount'); PositionalMeta = @('ASSET', 'AMOUNT')
        Options = [ordered]@{
            to        = @{ Type = 'value'; Required = $true; Meta = 'NAME'
                           Help = 'Saved address name exactly as shown by withdraw-addresses' }
            account   = $AccountOption
            'max-fee' = @{ Type = 'value'; Meta = 'FEE'; Help = "Abort if Kraken's quoted fee is above this" }
            live      = @{ Type = 'flag'; Help = "Send for real (requires typing the address's last 6 chars)" }
        }
    }
    'withdraw-status' = @{
        Handler = 'Invoke-WithdrawStatus'; Help = 'Recent withdrawals and their status'
        Options = [ordered]@{
            account = $AccountOption
            asset   = @{ Type = 'value'; Meta = 'ASSET'; Help = 'Filter by asset' }
        }
    }
}

$LadderOptions = New-SplitOptions $false
$LadderOptions['ordertype'] = @{ Type = 'value'; Default = 'limit'; Meta = 'ORDERTYPE'
                                 Choices = @($OrdertypeNames | Where-Object { $_ -cne 'market' })
                                 Help = 'Trailing-stop types are refused here; write them by hand' }
$LadderOptions['levels'] = @{ Type = 'int'; Min = 2; Meta = 'N' }
$LadderOptions['price-start'] = @{ Type = 'value'; Meta = 'PRICE' }
$LadderOptions['price-end'] = @{ Type = 'value'; Meta = 'PRICE' }
$LadderOptions['prices'] = @{ Type = 'value'; Meta = 'P1,P2,...'
                              Help = 'Explicit comma-separated price list (overrides start/end/levels)' }
$LadderOptions['weights'] = @{ Type = 'value'; Meta = 'W1,W2,...'; Help = 'Comma-separated weights, default equal' }
$LadderOptions['limit-offset'] = @{ Type = 'value'; Meta = 'PCT'
                                    Help = 'Derive price2 from price, e.g. --limit-offset=-3% (for *-limit trigger types)' }
$LadderOptions['trigger'] = @{ Type = 'value'; Choices = @('last', 'index'); Meta = '{last,index}' }

$ChunkOptions = New-SplitOptions $true
$ChunkOptions['chunks'] = @{ Type = 'int'; Min = 1; Required = $true; Meta = 'N' }

$IcebergOptions = New-SplitOptions $true
$IcebergOptions['display'] = @{ Type = 'value'; Required = $true; Meta = 'VOLUME'; Help = 'Visible volume (>= 1/25 of total)' }

$SplitCommands = [ordered]@{
    'ladder'  = @{ Handler = 'Invoke-SplitLadder'; Help = 'Split volume across N price levels'
                   Options = $LadderOptions; Aliases = @{ o = 'output' } }
    'chunk'   = @{ Handler = 'Invoke-SplitChunk'; Help = 'Split volume into N equal limit orders'
                   Options = $ChunkOptions; Aliases = @{ o = 'output' } }
    'iceberg' = @{ Handler = 'Invoke-SplitIceberg'; Help = 'Single limit order showing only part of its volume'
                   Options = $IcebergOptions; Aliases = @{ o = 'output' } }
}

function Get-UsageLine([string]$name, $spec) {
    <#
    .SYNOPSIS
        Builds the one-line "usage:" summary of a command from its
        option rules.
    .DESCRIPTION
        Required options are shown bare, optional ones in
        [brackets], and values as CAPITALS, e.g. "usage: Kraken.ps1
        place FILE --account ACCOUNT [--live]".
    .PARAMETER name
        The command, e.g. 'place' or 'split ladder'.
    .PARAMETER spec
        That command's rules from $Commands or $SplitCommands.
    .OUTPUTS
        [string]
    .EXAMPLE
        PS> Get-UsageLine 'balance' $Commands['balance']

        Returns usage: Kraken.ps1 balance --account ACCOUNT.
    #>
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add("usage: Kraken.ps1 $name")
    if ($spec.ContainsKey('PositionalMeta')) { foreach ($m in $spec.PositionalMeta) { $parts.Add($m) } }
    if ($spec.ContainsKey('VariadicMeta')) { $parts.Add("$($spec.VariadicMeta) [$($spec.VariadicMeta) ...]") }
    foreach ($optName in $spec.Options.Keys) {
        $o = $spec.Options[$optName]
        $text = "--$optName"
        if ($o.Type -ne 'flag') { $text += " $($o.Meta)" }
        if (-not $o.Required) { $text = "[$text]" }
        $parts.Add($text)
    }
    return ($parts -join ' ')
}

function Show-CommandHelp([string]$name, $spec) {
    <#
    .SYNOPSIS
        Prints one command's usage line, description and options
        (what --help shows).
    .DESCRIPTION
        Reached by typing --help (or -h) after a command.
    .PARAMETER name
        The command, e.g. 'place'.
    .PARAMETER spec
        That command's rules.
    .OUTPUTS
        Nothing. Prints the help.
    .EXAMPLE
        PS> ./Kraken.ps1 place --help

        Shows the options of the place command.
    #>
    Say (Get-UsageLine $name $spec)
    Say ''
    Say $spec.Help
    if ($spec.Options.Count -gt 0) {
        Say ''
        Say 'options:'
        foreach ($optName in $spec.Options.Keys) {
            $o = $spec.Options[$optName]
            $left = "--$optName"
            if ($o.Type -ne 'flag') { $left += " $($o.Meta)" }
            $help = ''
            if ($o.ContainsKey('Help')) { $help = $o.Help }
            Say ('  {0,-28} {1}' -f $left, $help)
        }
    }
}

function Show-MainHelp {
    <#
    .SYNOPSIS
        Prints the list of all commands (what "help" shows).
    .DESCRIPTION
        Reached by running the script with no command, or with help,
        -h or --help.
    .OUTPUTS
        Nothing. Prints the list.
    .EXAMPLE
        PS> ./Kraken.ps1 help

        Lists every command with a one-line description.
    #>
    Say 'usage: Kraken.ps1 COMMAND [options]'
    Say ''
    Say "Kraken trading CLI $EM dry-run by default, --live requires CONFIRM."
    Say ''
    Say 'commands:'
    foreach ($name in $Commands.Keys) { Say ('  {0,-20} {1}' -f $name, $Commands[$name].Help) }
    Say ''
    Say 'split kinds:'
    foreach ($name in $SplitCommands.Keys) { Say ('  split {0,-14} {1}' -f $name, $SplitCommands[$name].Help) }
    Say ''
    Say 'Run "./Kraken.ps1 COMMAND --help" for one command''s options.'
}

function Stop-WithUsage([string]$name, $spec, [string]$message) {
    <#
    .SYNOPSIS
        Stops the script because the command was typed wrong,
        showing the right form.
    .DESCRIPTION
        Prints the command's usage line and what was wrong, then
        exits with code 2, the same code kraken.py uses for typing
        mistakes (1 means a check failed).
    .PARAMETER name
        The command, e.g. 'balance'.
    .PARAMETER spec
        That command's rules.
    .PARAMETER message
        What was wrong, e.g. "the following arguments are required:
        --account".
    .OUTPUTS
        Nothing. The script ends with exit code 2.
    .EXAMPLE
        PS> ./Kraken.ps1 balance

        Shows the usage line and "error: the following arguments are
        required: --account".
    #>
    Say (Get-UsageLine $name $spec)
    Say "Kraken.ps1 ${name}: error: $message"
    exit 2
}

function Read-CommandLine([string]$name, $spec, [string[]]$tokens) {
    <#
    .SYNOPSIS
        Checks what was typed against a command's option rules and
        returns the values.
    .DESCRIPTION
        Rules, the same as kraken.py's:
          - Options start with "-" or "--": --account main, --account=main and
            -Account main all mean the same. Option names ignore upper/lower case.
          - Flags such as --live and --force take no value.
          - A value may start with "-" (for example --limit-offset -3%), because
            the word after an option is always taken as its value.
          - Unknown options, missing values, invalid choices, out-of-range whole
            numbers and missing required options all stop with exit code 2 and
            the usage line.
          - Words without a "-" fill the command's positional values in order,
            e.g. the FILE of "place FILE".
          - --help or -h prints the command's help instead.
    .PARAMETER name
        The command, e.g. 'place'.
    .PARAMETER spec
        That command's rules.
    .PARAMETER tokens
        The words typed after the command.
    .OUTPUTS
        A table of option name -> value, e.g. account -> 'main',
        live -> $true.
    .EXAMPLE
        PS> Read-CommandLine 'balance' $Commands['balance'] @('--account', 'main')

        Returns a table with account = main.
    #>
    $result = @{}
    foreach ($optName in $spec.Options.Keys) {
        $o = $spec.Options[$optName]
        if ($o.Type -eq 'flag') { $result[$optName] = $false }
        elseif ($o.ContainsKey('Default')) { $result[$optName] = $o.Default }
        else { $result[$optName] = $null }
    }
    $positional = [System.Collections.Generic.List[string]]::new()
    $i = 0
    while ($i -lt $tokens.Count) {
        $t = $tokens[$i]
        if (@('-h', '--help', '-help') -contains $t) { Show-CommandHelp $name $spec; exit 0 }
        if ($t.Length -gt 1 -and $t.StartsWith('-')) {
            # "--account=main" -> name "account", value "main" (TrimStart removes
            # the leading dashes; IndexOf finds the "=").
            $optName = $t.TrimStart('-')
            $inline = $null
            $eq = $optName.IndexOf('=')
            if ($eq -ge 0) { $inline = $optName.Substring($eq + 1); $optName = $optName.Substring(0, $eq) }
            $optName = $optName.ToLowerInvariant()
            if ($spec.ContainsKey('Aliases') -and $spec.Aliases.ContainsKey($optName)) { $optName = $spec.Aliases[$optName] }
            if (-not $spec.Options.Contains($optName)) { Stop-WithUsage $name $spec "unrecognized option: $t" }
            $o = $spec.Options[$optName]
            if ($o.Type -eq 'flag') {
                if ($null -ne $inline) { Stop-WithUsage $name $spec "--$optName takes no value" }
                $result[$optName] = $true
                $i++
                continue
            }
            if ($null -ne $inline) {
                $value = $inline
            } else {
                if ($i + 1 -ge $tokens.Count) { Stop-WithUsage $name $spec "--$optName needs a value" }
                $i++
                $value = $tokens[$i]
            }
            if ($o.ContainsKey('Choices') -and $o.Choices -cnotcontains $value) {
                Stop-WithUsage $name $spec ("--${optName}: invalid choice: '$value' (choose from " +
                    "$(($o.Choices | ForEach-Object { "'$_'" }) -join ', '))")
            }
            if ($o.Type -eq 'int') {
                $n = 0
                if (-not [int]::TryParse($value, [Globalization.NumberStyles]::Integer, $Inv, [ref]$n)) {
                    Stop-WithUsage $name $spec "--${optName}: '$value' is not a whole number"
                }
                $tooHigh = $o.ContainsKey('Max') -and $n -gt $o.Max
                if ($n -lt $o.Min -or $tooHigh) {
                    $limit = "at least $($o.Min)"
                    if ($o.ContainsKey('Max')) { $limit = "between $($o.Min) and $($o.Max)" }
                    Stop-WithUsage $name $spec "--${optName}: must be $limit (got $n)"
                }
                $value = $n
            }
            $result[$optName] = $value
            $i++
            continue
        }
        $positional.Add($t)
        $i++
    }

    $names = @()
    $metas = @()
    if ($spec.ContainsKey('Positional')) { $names = @($spec.Positional); $metas = @($spec.PositionalMeta) }
    $needed = $names.Count
    if ($spec.ContainsKey('Variadic')) { $needed++ }
    if ($positional.Count -lt $needed) {
        $want = @($metas)
        if ($spec.ContainsKey('Variadic')) { $want += $spec.VariadicMeta }
        Stop-WithUsage $name $spec "the following arguments are required: $($want[$positional.Count..($want.Count - 1)] -join ', ')"
    }
    if (-not $spec.ContainsKey('Variadic') -and $positional.Count -gt $names.Count) {
        Stop-WithUsage $name $spec "unrecognized arguments: $($positional[$names.Count..($positional.Count - 1)] -join ' ')"
    }
    for ($k = 0; $k -lt $names.Count; $k++) { $result[$names[$k]] = $positional[$k] }
    if ($spec.ContainsKey('Variadic')) {
        $result[$spec.Variadic] = [string[]]@($positional[$names.Count..($positional.Count - 1)])
    }
    $missing = @($spec.Options.Keys | Where-Object { $spec.Options[$_].Required -and $null -eq $result[$_] })
    if ($missing.Count -gt 0) {
        Stop-WithUsage $name $spec "the following arguments are required: $(($missing | ForEach-Object { "--$_" }) -join ', ')"
    }
    return $result
}

function ConvertTo-Token($value) {
    <#
    .SYNOPSIS
        Turns one command-line value into text exactly as it was
        typed.
    .DESCRIPTION
        When the script is called from inside a PowerShell window,
        PowerShell reads some values itself before the script sees
        them: 95,90,85 without quotes arrives as a list, and 0.5
        arrives as a number. This turns them back into the text
        "95,90,85" and "0.5", so the rest of the script works the
        same however it was started. Numbers are converted with a
        "." decimal point and without any rounding.
    .PARAMETER value
        One value as PowerShell handed it over.
    .OUTPUTS
        [string]
    .EXAMPLE
        PS> ConvertTo-Token @(95, 90, 85)

        Returns 95,90,85.
    .EXAMPLE
        PS> ConvertTo-Token 0.5

        Returns 0.5.
    #>
    if ($value -is [array]) { return (@($value | ForEach-Object { ConvertTo-Token $_ }) -join ',') }
    if ($value -is [double] -or $value -is [single]) { return $value.ToString('R', $Inv) }
    if ($value -is [IFormattable]) { return $value.ToString($null, $Inv) }
    return [string]$value
}

function Main([object[]]$rawArgs) {
    <#
    .SYNOPSIS
        The starting point: reads the command line, picks the
        command, runs it.
    .DESCRIPTION
        Steps:
          1. If KRAKEN_TRADES_TEST_API_URL is set, use that test server instead of
             Kraken, but only if it is on this computer (http://127.0.0.1 or
             localhost), and announce it. Anything else stops the script.
          2. Turn everything typed into plain text (ConvertTo-Token) and remember
             the full command for generated order files.
          3. No command, or help: show the list of commands.
          4. "split" is followed by a kind (ladder, chunk or iceberg); every other
             command is looked up directly in $Commands. Unknown commands stop
             with exit code 2.
          5. Check the options (Read-CommandLine) and run the command's function.
          6. A network failure becomes "ABORTED: Network error talking to
             Kraken: ...". Any other unexpected failure becomes "ABORTED:
             Unexpected error: ..." with the line number; set KRAKEN_TRADES_DEBUG=1
             to also see the full trail of where it happened.
    .PARAMETER rawArgs
        Everything typed after the script's name.
    .OUTPUTS
        Nothing. The script's exit code tells the result: 0 success,
        1 a check or Kraken failed, 2 the command was typed wrong.
    .EXAMPLE
        PS> ./Kraken.ps1 balance --account main

        Main picks "balance", checks --account, and runs
        Invoke-Balance.
    #>
    # A test server can stand in for Kraken, but only on this computer, and
    # it is always announced, so real keys can never be sent anywhere else.
    $testUrl = [Environment]::GetEnvironmentVariable('KRAKEN_TRADES_TEST_API_URL')
    if ($testUrl) {
        if ($testUrl -notmatch '^http://(127\.0\.0\.1|localhost)(:\d+)?$') {
            Stop-WithError 'KRAKEN_TRADES_TEST_API_URL may only point at this computer (http://127.0.0.1:PORT)'
        }
        $script:ApiBase = $testUrl
        Say "*** TEST MODE: talking to $testUrl, not Kraken ***"
    }

    # Every word typed, as plain text (see ConvertTo-Token's help).
    $tokens = [string[]]@($rawArgs | ForEach-Object { ConvertTo-Token $_ })
    $script:CommandLine = 'Kraken.ps1 ' + ($tokens -join ' ')
    if ($tokens.Count -eq 0) { Show-MainHelp; exit 2 }
    if (@('help', '-h', '--help', '-help') -contains $tokens[0]) { Show-MainHelp; exit 0 }

    $command = $tokens[0]
    $rest = @()
    # 1..N is the list of numbers 1 to N, so $tokens[1..N] is every word after
    # the first (the command).
    if ($tokens.Count -gt 1) { $rest = $tokens[1..($tokens.Count - 1)] }
    if ($command -ceq 'split') {
        $kinds = ($SplitCommands.Keys -join ', ')
        if ($rest.Count -eq 0 -or @('-h', '--help', '-help') -contains $rest[0]) {
            Say "usage: Kraken.ps1 split {$($kinds -replace ', ', ',')} ..."
            foreach ($name in $SplitCommands.Keys) { Say ('  {0,-10} {1}' -f $name, $SplitCommands[$name].Help) }
            if ($rest.Count -eq 0) { exit 2 }
            exit 0
        }
        if (-not $SplitCommands.Contains($rest[0])) {
            Say "Kraken.ps1 split: error: invalid choice: '$($rest[0])' (choose from $kinds)"
            exit 2
        }
        $name = "split $($rest[0])"
        $spec = $SplitCommands[$rest[0]]
        $rest = @($rest | Select-Object -Skip 1)
    } elseif ($Commands.Contains($command)) {
        $name = $command
        $spec = $Commands[$command]
    } else {
        Show-MainHelp
        Say ''
        Say "Kraken.ps1: error: invalid command: '$command'"
        exit 2
    }

    $parsed = Read-CommandLine $name $spec ([string[]]$rest)
    try {
        # & runs the function whose NAME is stored in $spec.Handler, e.g.
        # Invoke-Balance, handing it the checked options.
        & $spec.Handler $parsed
    } catch [KrakenNetworkException] {
        Stop-WithError "Network error talking to Kraken: $($_.Exception.Message)"
    } catch {
        # Set KRAKEN_TRADES_DEBUG=1 to see exactly where it happened.
        if ([Environment]::GetEnvironmentVariable('KRAKEN_TRADES_DEBUG')) { Write-Host $_.ScriptStackTrace }
        Stop-WithError "Unexpected error: $($_.Exception.Message) (Kraken.ps1 line $($_.InvocationInfo.ScriptLineNumber))"
    }
}

# Start here: when you run "./Kraken.ps1 ...", PowerShell runs Main.
# $args is everything typed after the script's name. The check skips Main
# when the file is only being loaded with ". ./Kraken.ps1" (to read the
# functions' help), so loading never runs a command.
if ($MyInvocation.InvocationName -ne '.') { Main $args }
