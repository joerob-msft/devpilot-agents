#requires -Version 7.0

<#
.SYNOPSIS
    Launches DevPilot agents and observes them in one dashboard.

.DESCRIPTION
    Starts the reviewer, review-handler, or both in isolated child processes
    and observes their event streams. Runs are preview-only unless Operational
    is passed. Operational binds the agents' fixed production capability set;
    notification delivery remains independently opt-in per role. By default
    each selected agent runs one cycle. Continuous keeps the agents cycling
    until the dashboard exits, then stops every process tree owned by this
    launcher. AttachOnly observes an existing state root without launching an
    agent.

    Golden selects the recommended full workstation setup in one switch: both
    agents, cycling continuously, operational, both manual dashboard roles with
    manual reviewer writes and the review-handler code-update tier. It never
    enables Teams notifications, the reviewer approval vote, or review-handler
    auto-complete. PreviewOnly is a terminal ceiling that outranks every other
    switch, including Golden: it strips every write and notification capability
    from the automatic agents and from both manual broker roles, and locks the
    delegable capability so no grant can ever widen it back for that launch.
    Once forces a single cycle even under Golden.

    The GitHub Copilot app canvas bridge is ON by default whenever the launch has a
    trusted manual broker (-Golden or an -EnableManual* role): the 'DevPilot
    Operations' canvas in src\DevPilot.CopilotCanvas can then observe this
    dashboard and stage manual runs. The dashboard serves an authenticated
    127.0.0.1 bridge through its own trusted broker client and publishes
    canvas-bridge.v1.json in the private watch-state root. The broker, its launch
    provenance and the dashboard argv are unchanged. A launch without a broker
    turns the bridge off with a notice. TerminalOnly opts out: the terminal
    dashboard runs alone and no bridge file is published. CanvasBridge is still
    accepted for compatibility (it is the default); passed explicitly it still
    requires the manual broker.

    Headless runs the same trusted dashboard and broker without a terminal UI, so
    the Copilot app canvas can start and stop the watch; it implies the bridge and
    cannot be combined with TerminalOnly. The broker accepts that pinned headless
    dashboard for Golden automatic workers but never for interactive capability
    widening, which stays terminal-only.

    History: the dashboard also reloads up to 20 recent prior launches, but only
    launches recorded for the SAME consumer repository (repository.v1.json in each
    watch-state root). Older launches without that record are treated as unknown
    and are not reloaded. Preview-only launches are capped separately so they can
    never evict operational history.

    PruneHistory is a human-run cleanup: it keeps the PruneKeep most recent
    launch roots per repository (plus every unknown-repository root unless
    -PruneUnknown), never touches a root whose watch is still running, honours
    -WhatIf, and starts nothing.

.EXAMPLE
    .\tools\Watch-DevPilotAgents.ps1 -Golden
.EXAMPLE
    .\tools\Watch-DevPilotAgents.ps1 -Golden -TerminalOnly
.EXAMPLE
    .\tools\Watch-DevPilotAgents.ps1 -Golden -Headless
.EXAMPLE
    .\tools\Watch-DevPilotAgents.ps1 -PruneHistory -PruneKeep 10 -WhatIf
.EXAMPLE
    .\tools\Watch-DevPilotAgents.ps1 -Agent Both -Continuous

.EXAMPLE
    .\tools\Watch-DevPilotAgents.ps1 -Agent ReviewHandler -Continuous -IntervalSeconds 60

.EXAMPLE
    .\tools\Watch-DevPilotAgents.ps1 -Golden

.EXAMPLE
    .\tools\Watch-DevPilotAgents.ps1 -Golden -PreviewOnly

.EXAMPLE
    .\tools\Watch-DevPilotAgents.ps1 -AttachOnly -StateDir C:\DevPilot\watch
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low', DefaultParameterSetName = 'Launch')]
param(
    [Parameter(ParameterSetName = 'Launch')]
    [ValidateSet('Reviewer', 'ReviewHandler', 'Both')]
    [string]$Agent = 'Both',

    [Parameter(Mandatory, ParameterSetName = 'Attach')]
    [switch]$AttachOnly,

    [Parameter(ParameterSetName = 'Launch')]
    [Parameter(Mandatory, ParameterSetName = 'Attach')]
    [ValidateNotNullOrEmpty()]
    [string]$StateDir,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidateNotNullOrEmpty()]
    [string]$DurableStateRoot,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidateNotNullOrEmpty()]
    [string]$LeaseRoot,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidateNotNullOrEmpty()]
    [string]$ReviewerConfigFile,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidateNotNullOrEmpty()]
    [string]$ReviewHandlerConfigFile,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidateRange(0, 2147483647)]
    [int]$ReviewerPullRequestId = 0,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidateRange(0, 2147483647)]
    [int]$ReviewHandlerPullRequestId = 0,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$Continuous,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$Once,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$Golden,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$PreviewOnly,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$Operational,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$EnableReviewerTeamsNotifications,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$EnableReviewHandlerTeamsNotifications,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$EnableReviewHandlerTeamsPrReferenceWrites,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$EnableReviewHandlerCodeUpdates,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$EnableManualReviewer,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$EnableManualReviewHandler,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$EnableManualReviewerWrites,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$EnableManualReviewHandlerCodeUpdates,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidateRange(30, 86400)]
    [int]$IntervalSeconds = 900,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidatePattern('^[A-Za-z0-9._-]+$')]
    [string]$OperatorAlias,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidatePattern('^[A-Za-z0-9._-]+$')]
    [string]$ReviewerAgentName,

    [Parameter(ParameterSetName = 'Launch')]
    [ValidatePattern('^[A-Za-z0-9._-]+$')]
    [string]$ReviewHandlerAgentName,

    # Explicit default: headless Copilot CLI can fail to resolve the user's own default model
    # ("No supported model available"), which fails every cycle before any work.
    [Parameter(ParameterSetName = 'Launch')]
    [string]$ReviewerModel = 'claude-opus-5.5',

    [Parameter(ParameterSetName = 'Launch')]
    [string]$ReviewHandlerModel = 'claude-opus-5.5',

    # Optional Copilot CLI `--reasoning-effort` per role; '' (default) omits the flag. Supported
    # levels depend on the model.
    [Parameter(ParameterSetName = 'Launch')]
    [ValidateSet('', 'none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max')]
    [string]$ReviewerReasoningEffort = '',

    [Parameter(ParameterSetName = 'Launch')]
    [ValidateSet('', 'none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max')]
    [string]$ReviewHandlerReasoningEffort = '',

    # Skips the one-shot "can this model answer?" probe run before agents start.
    [Parameter(ParameterSetName = 'Launch')]
    [switch]$SkipModelPreflight,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$IncludeOwnPullRequests,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$CanvasBridge,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$TerminalOnly,

    [Parameter(ParameterSetName = 'Launch')]
    [switch]$Headless,

    [Parameter(Mandatory, ParameterSetName = 'Prune')]
    [switch]$PruneHistory,

    [Parameter(ParameterSetName = 'Prune')]
    [ValidateRange(1, 1000)]
    [int]$PruneKeep = 20,

    [Parameter(ParameterSetName = 'Prune')]
    [switch]$PruneUnknown
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$toolkitRoot = Split-Path $PSScriptRoot -Parent
$harnessManifest = Join-Path $toolkitRoot 'src\DevPilot.AgentHarness\DevPilot.AgentHarness.psd1'
Import-Module $harnessManifest -Force
$dashboardLauncher = Join-Path $PSScriptRoot 'Start-DevPilotDashboard.ps1'
$reviewerScript = Join-Path $toolkitRoot 'src\Agents\reviewer\Start-ReviewerAgent.ps1'
$reviewHandlerScript = Join-Path $toolkitRoot 'src\Agents\review-handler\Start-ReviewHandlerAgent.ps1'
# Sourced from the harness's single-source-of-truth descriptor rather than declared here, so this
# script can never independently drift from the broker/child ceilings (see
# Get-AgentHarnessCapabilityDescriptor).
$reviewerCapabilityDescriptor = Get-AgentHarnessCapabilityDescriptor -Role reviewer
$reviewHandlerCapabilityDescriptor = Get-AgentHarnessCapabilityDescriptor -Role review-handler
$reviewerOperationalCapabilities = @($reviewerCapabilityDescriptor.operationalTiers.base)
$reviewHandlerOperationalCapabilities = @($reviewHandlerCapabilityDescriptor.operationalTiers.base)
$reviewHandlerCodeUpdateCapabilities = @($reviewHandlerCapabilityDescriptor.operationalTiers.codeUpdate)
# The one capability each role is never granted by default (and the only one delegation could ever
# widen) is always denied for both the automatic and the manual ceiling.
$reviewerMandatoryDenies = @($reviewerCapabilityDescriptor.delegableDefaultOff)
$reviewHandlerMandatoryDenies = @($reviewHandlerCapabilityDescriptor.delegableDefaultOff)
# The terminal preview-only lock for each role, projected by the same single-source-of-truth
# descriptor (issue #114). Nothing is declared here either: a preview launch can only ever lock
# names the harness already knows this role could otherwise be granted.
$reviewerPreviewAbsoluteDenies = @((Get-AgentHarnessCapabilityDescriptor -Role reviewer -PreviewOnly).absoluteDenies)
$reviewHandlerPreviewAbsoluteDenies = @((Get-AgentHarnessCapabilityDescriptor -Role review-handler -PreviewOnly).absoluteDenies)

function Close-OwnedAgentProcess {
    param(
        [Parameter(Mandatory)][System.Diagnostics.Process]$Process,
        [Parameter(Mandatory)][string]$Role
    )
    $Process.Refresh()
    if ($Process.HasExited) { return }
    Write-Host "Stopping $Role PID $($Process.Id)." -ForegroundColor Yellow
    try {
        $Process.Kill($true)
    }
    catch [System.InvalidOperationException] {
        $Process.Refresh()
        if (-not $Process.HasExited) { throw }
    }
    if (-not $Process.WaitForExit(5000)) {
        throw "$Role PID $($Process.Id) could not be stopped."
    }
}

function Resolve-WatchLaunchPolicy {
    <#
        issue #114: the ONE place that turns the operator's switches into the effective launch
        policy. Everything downstream -- the automatic agents' argv, the broker descriptor's manual
        role entries, the pre-spawn disclosure, and the dashboard's LaunchMode -- is derived from
        this single result, so an automatic child and a manual (broker-dispatched) child of the same
        launch can never end up with different ceilings.

        Pure: no file system, no process, no host output. Every conflicting or impossible switch
        combination is reported as an actionable failure string rather than thrown, so the caller
        can aggregate them with the rest of its static preflight and report all of them at once.

        Precedence, applied in this order:
          1. Golden supplies defaults only (operational, continuous, both manual roles, manual
             reviewer writes, the review-handler code-update tier). It never enables Teams
             notifications, the reviewer approval vote, or review-handler auto-complete.
          2. Explicit switches override those defaults (-Once overrides Golden's continuity).
          3. PreviewOnly is terminal and applied LAST: it strips every write/notification
             capability from the automatic argv and from both manual role entries, and records the
             role's whole lockable capability set (including its one delegable capability) as
             absolute denies for the life of the launch. Combining it with an EXPLICIT switch that
             asks for a write is a conflict, never a silent strip.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Reviewer', 'ReviewHandler', 'Both')][string]$Agent,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ExplicitParameters,
        [bool]$Golden,
        [bool]$PreviewOnly,
        [bool]$Operational,
        [bool]$Continuous,
        [bool]$Once,
        [bool]$EnableReviewerTeamsNotifications,
        [bool]$EnableReviewHandlerTeamsNotifications,
        [bool]$EnableReviewHandlerTeamsPrReferenceWrites,
        [bool]$EnableReviewHandlerCodeUpdates,
        [bool]$EnableManualReviewer,
        [bool]$EnableManualReviewHandler,
        [bool]$EnableManualReviewerWrites,
        [bool]$EnableManualReviewHandlerCodeUpdates,
        [int]$ReviewerPullRequestId,
        [int]$ReviewHandlerPullRequestId,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ReviewerOperationalCapabilities,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ReviewHandlerOperationalCapabilities,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ReviewHandlerCodeUpdateCapabilities,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string[]]$ReviewerMandatoryDenies,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string[]]$ReviewHandlerMandatoryDenies,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ReviewerPreviewAbsoluteDenies,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ReviewHandlerPreviewAbsoluteDenies
    )
    $failures = [Collections.Generic.List[string]]::new()
    $explicit = { param([string]$Name) return @($ExplicitParameters) -ccontains $Name }

    if ((& $explicit 'Operational') -and (& $explicit 'PreviewOnly')) {
        [void]$failures.Add('-PreviewOnly cannot be combined with -Operational: preview is a terminal ceiling, not a mode that can be partially relaxed. Drop one of the two switches.')
    }
    if ((& $explicit 'Continuous') -and (& $explicit 'Once')) {
        [void]$failures.Add('-Once cannot be combined with -Continuous: choose exactly one cycling mode.')
    }

    $operational = -not $PreviewOnly -and ($Operational -or $Golden)
    $continuous = if ($Once) { $false } elseif ($Continuous) { $true } else { [bool]$Golden }
    $launchReviewer = $Agent -in @('Reviewer', 'Both')
    $launchReviewHandler = $Agent -in @('ReviewHandler', 'Both')
    if ($Golden -and (& $explicit 'Agent') -and $Agent -ne 'Both') {
        [void]$failures.Add("-Golden always launches both agents and cannot be combined with -Agent $Agent.")
    }

    if ($continuous -and ($ReviewerPullRequestId -gt 0 -or $ReviewHandlerPullRequestId -gt 0)) {
        [void]$failures.Add('A pull request ID cannot be combined with -Continuous because that would repeatedly process one pull request. Add -Once to process it exactly once.')
    }
    if ((& $explicit 'ReviewerPullRequestId') -and $ReviewerPullRequestId -le 0) {
        [void]$failures.Add('ReviewerPullRequestId must be greater than zero when explicitly provided.')
    }
    if ((& $explicit 'ReviewHandlerPullRequestId') -and $ReviewHandlerPullRequestId -le 0) {
        [void]$failures.Add('ReviewHandlerPullRequestId must be greater than zero when explicitly provided.')
    }
    if ((& $explicit 'ReviewerPullRequestId') -and -not $launchReviewer) {
        [void]$failures.Add('-ReviewerPullRequestId requires -Agent Reviewer or -Agent Both.')
    }
    if ((& $explicit 'ReviewHandlerPullRequestId') -and -not $launchReviewHandler) {
        [void]$failures.Add('-ReviewHandlerPullRequestId requires -Agent ReviewHandler or -Agent Both.')
    }
    if ($EnableReviewerTeamsNotifications -and -not $launchReviewer) {
        [void]$failures.Add('-EnableReviewerTeamsNotifications requires -Agent Reviewer or -Agent Both.')
    }
    if ($EnableReviewHandlerTeamsNotifications -and -not $launchReviewHandler) {
        [void]$failures.Add('-EnableReviewHandlerTeamsNotifications requires -Agent ReviewHandler or -Agent Both.')
    }
    if ($EnableReviewHandlerTeamsPrReferenceWrites -and (-not $launchReviewHandler -or -not $EnableReviewHandlerTeamsNotifications)) {
        [void]$failures.Add('-EnableReviewHandlerTeamsPrReferenceWrites requires the review-handler and -EnableReviewHandlerTeamsNotifications.')
    }
    if ((& $explicit 'EnableReviewHandlerCodeUpdates') -and -not $launchReviewHandler) {
        [void]$failures.Add('-EnableReviewHandlerCodeUpdates requires -Agent ReviewHandler or -Agent Both.')
    }
    # Only EXPLICIT side-effect switches are a conflict. Golden's own implied writes are not: they
    # are defaults, and -PreviewOnly is documented to override them.
    $explicitSideEffects = @('EnableReviewerTeamsNotifications', 'EnableReviewHandlerTeamsNotifications',
        'EnableReviewHandlerTeamsPrReferenceWrites', 'EnableReviewHandlerCodeUpdates') | Where-Object { & $explicit $_ }
    if (-not $operational -and @($explicitSideEffects).Count -gt 0) {
        [void]$failures.Add('Notifications and review-handler code updates require -Operational. Preview runs never enable side effects.')
    }
    $explicitManualWrites = @('EnableManualReviewerWrites', 'EnableManualReviewHandlerCodeUpdates') |
        Where-Object { & $explicit $_ }
    if ($PreviewOnly -and @($explicitManualWrites).Count -gt 0) {
        [void]$failures.Add("-PreviewOnly cannot be combined with $(@($explicitManualWrites | ForEach-Object { "-$_" }) -join ', '): a preview launch grants no manual write capability at all.")
    }

    # Golden turns on the manual (dashboard-dispatched) role for each agent it actually launches;
    # an explicit -EnableManual* switch stays independent of -Agent, exactly as before.
    $manualReviewer = $EnableManualReviewer -or ($Golden -and $launchReviewer)
    $manualReviewHandler = $EnableManualReviewHandler -or ($Golden -and $launchReviewHandler)
    if ((& $explicit 'CanvasBridge') -and -not ($manualReviewer -or $manualReviewHandler)) {
        [void]$failures.Add('-CanvasBridge requires the trusted manual broker: add -Golden or enable a manual role.')
    }
    if ((& $explicit 'Headless') -and (& $explicit 'TerminalOnly')) {
        [void]$failures.Add('-Headless cannot be combined with -TerminalOnly: the Copilot app canvas is the only operator surface of a headless watch.')
    }
    elseif ((& $explicit 'Headless') -and -not ($manualReviewer -or $manualReviewHandler)) {
        [void]$failures.Add('-Headless requires the trusted manual broker for the Copilot app canvas: add -Golden or enable a manual role.')
    }
    if ((& $explicit 'CanvasBridge') -and (& $explicit 'TerminalOnly')) {
        [void]$failures.Add('-CanvasBridge cannot be combined with -TerminalOnly. Drop one of the two switches.')
    }
    # The canvas bridge is the default whenever a trusted manual broker exists; -TerminalOnly opts out.
    $canvasBridge = -not (& $explicit 'TerminalOnly') -and ($manualReviewer -or $manualReviewHandler)
    $canvasBridgeNotice = if (& $explicit 'TerminalOnly') { 'canvas: off (-TerminalOnly)' }
        elseif (-not $canvasBridge) { 'canvas: off (no manual broker)' }
        else { 'canvas: on' }
    $manualReviewerWrites = -not $PreviewOnly -and ($EnableManualReviewerWrites -or ($Golden -and $manualReviewer))
    $manualReviewHandlerCodeUpdates = -not $PreviewOnly -and
        ($EnableManualReviewHandlerCodeUpdates -or ($Golden -and $manualReviewHandler))
    $reviewHandlerCodeUpdates = $operational -and ($EnableReviewHandlerCodeUpdates -or ($Golden -and $launchReviewHandler))

    # Every set below starts as a real empty array and is only ever added to, so an "off" set is a
    # genuine empty array rather than a statement that produced no output.
    $reviewerAutomatic = @()
    if ($operational -and $launchReviewer) { $reviewerAutomatic = @($ReviewerOperationalCapabilities) }
    $reviewHandlerAutomatic = @()
    if ($operational -and $launchReviewHandler) {
        $reviewHandlerAutomatic = @($ReviewHandlerOperationalCapabilities)
        if ($reviewHandlerCodeUpdates) { $reviewHandlerAutomatic += @($ReviewHandlerCodeUpdateCapabilities) }
    }
    $reviewerAbsoluteDenies = @()
    $reviewHandlerAbsoluteDenies = @()
    if ($PreviewOnly) {
        $reviewerAbsoluteDenies = @($ReviewerPreviewAbsoluteDenies | Sort-Object -Unique)
        $reviewHandlerAbsoluteDenies = @($ReviewHandlerPreviewAbsoluteDenies | Sort-Object -Unique)
    }
    $reviewerManualCapabilities = @()
    if ($manualReviewerWrites) { $reviewerManualCapabilities = @($ReviewerOperationalCapabilities) }
    # Historically the manual review-handler's base (reply/requeue) tier was unconditional. It stays
    # unconditional outside a preview launch; a preview launch strips it like every other write.
    $reviewHandlerManualCapabilities = @()
    if (-not $PreviewOnly) {
        $reviewHandlerManualCapabilities = @($ReviewHandlerOperationalCapabilities)
        if ($manualReviewHandlerCodeUpdates) {
            $reviewHandlerManualCapabilities += @($ReviewHandlerCodeUpdateCapabilities)
        }
    }
    # A live broker is authority-bearing even when its initial capability set is empty: Settings
    # may still grant a non-terminally-denied capability. Only PreviewOnly makes that path inert.
    $hasManualAuthority = -not $PreviewOnly -and ($manualReviewer -or $manualReviewHandler)

    return [ordered]@{
        Agent = $Agent
        LaunchReviewer = $launchReviewer
        LaunchReviewHandler = $launchReviewHandler
        Golden = [bool]$Golden
        PreviewOnly = [bool]$PreviewOnly
        Operational = $operational
        Continuous = $continuous
        LaunchMode = $(if ($operational -or $hasManualAuthority) { 'operational' } else { 'preview' })
        CanvasBridge = $canvasBridge
        CanvasBridgeNotice = $canvasBridgeNotice
        ReviewHandlerCodeUpdates = $reviewHandlerCodeUpdates
        ReviewerTeamsNotifications = $operational -and $EnableReviewerTeamsNotifications
        ReviewHandlerTeamsNotifications = $operational -and $EnableReviewHandlerTeamsNotifications
        ReviewHandlerTeamsPrReferenceWrites = $operational -and $EnableReviewHandlerTeamsNotifications -and $EnableReviewHandlerTeamsPrReferenceWrites
        Reviewer = [ordered]@{
            Role = 'reviewer'
            AutomaticCapabilities = @($reviewerAutomatic)
            ManualEnabled = $manualReviewer
            ManualWrites = $manualReviewerWrites
            ManualCapabilities = @($reviewerManualCapabilities)
            MandatoryDenies = @(@($ReviewerMandatoryDenies) + $reviewerAbsoluteDenies | Sort-Object -Unique)
            AbsoluteDenies = @($reviewerAbsoluteDenies)
        }
        ReviewHandler = [ordered]@{
            Role = 'review-handler'
            AutomaticCapabilities = @($reviewHandlerAutomatic)
            ManualEnabled = $manualReviewHandler
            ManualWrites = $manualReviewHandlerCodeUpdates
            ManualCapabilities = @($reviewHandlerManualCapabilities)
            MandatoryDenies = @(@($ReviewHandlerMandatoryDenies) + $reviewHandlerAbsoluteDenies | Sort-Object -Unique)
            AbsoluteDenies = @($reviewHandlerAbsoluteDenies)
        }
        Failures = @($failures.ToArray())
    }
}

function Get-WatchTrustRemediation {
    <#
        Copy/paste remediation for exactly ONE unsafe path. This launcher never repairs an ACL or
        a mode itself: silently widening or narrowing an operator's own file permissions is a
        change they never asked for, and the failure it hides (a toolkit or config file another
        principal can write) is precisely the one this preflight exists to surface.
    #>
    param([Parameter(Mandatory)][string]$Path)
    if ($IsWindows) {
        $account = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        return @(
            "icacls `"$Path`" /inheritance:r",
            "icacls `"$Path`" /grant:r `"${account}:(F)`" `"SYSTEM:(F)`" `"BUILTIN\Administrators:(F)`""
        )
    }
    return @("chown `"`$(id -un)`" '$Path'", "chmod go-w '$Path'")
}

function Get-PriorWatchStateDir {
    <#
        issue #114: the most recent prior launch state roots, so the dashboard can show history
        beside the current run. Every candidate is independently re-verified before it is offered:
        it must be a direct child of the canonical watch root with this launcher's own launch-id
        shape, must not be (or traverse) a link/reparse point, and must still carry the private
        watch-state ownership/ACL -- all asserted by Resolve-AgentTrustedRoot, never assumed from
        the fact that this launcher created it earlier. Durable-state and lease roots are excluded
        structurally: they are passed in as ExcludedRoots and can never appear in the result.

        An unsafe or unreadable prior root is a warning and an exclusion, never fatal: history is a
        convenience, and one poisoned leftover directory must not block a launch.
    #>
    param(
        [Parameter(Mandatory)][string]$WatchRoot,
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][AllowEmptyString()][string]$CurrentStateDir,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$ExcludedRoots,
        [Parameter(Mandatory)][AllowEmptyString()][string]$RepositoryKey,
        [ValidateRange(1, 100)][int]$MaximumCount = 20,
        [ValidateRange(0, 100)][int]$MaximumPreviewCount = 5
    )
    $root = [IO.Path]::GetFullPath($WatchRoot)
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return , @() }
    # History is repository-scoped: a launch with no repository identity has no history, and a prior
    # launch with no (or an unreadable) repository record is unknown and is never reloaded.
    if (-not $RepositoryKey) { return , @() }
    $selected = [Collections.Generic.List[string]]::new()
    $previewCount = 0
    $candidates = @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction Stop |
        Where-Object { $_.Name -cmatch '^\d{8}T\d{6}Z-[0-9a-f]{8}$' } |
        Sort-Object -Property Name -Descending)
    foreach ($candidate in $candidates) {
        if ($selected.Count -ge $MaximumCount) { break }
        $path = [IO.Path]::GetFullPath($candidate.FullName)
        if (-not (Test-AgentPathWithin -Path $path -Root $root)) { continue }
        if ($CurrentStateDir -and (Test-AgentPathWithin -Path $path -Root $CurrentStateDir)) { continue }
        $overlapsReservedRoot = $false
        foreach ($other in @($ExcludedRoots)) {
            if (-not $other) { continue }
            if ((Test-AgentPathWithin -Path $path -Root $other) -or (Test-AgentPathWithin -Path $other -Root $path)) {
                $overlapsReservedRoot = $true
                break
            }
        }
        if ($overlapsReservedRoot) { continue }
        try {
            $trusted = Resolve-AgentTrustedRoot -Path $path -Kind watch-state -RepositoryRoot $RepositoryRoot `
                -DisallowedRoots @($ExcludedRoots)
        }
        catch {
            Write-Warning "Excluding prior launch history '$path' from the dashboard: $($_.Exception.Message)"
            continue
        }
        $record = Read-WatchRepositoryRecord -StateDir $trusted
        if (-not $record -or -not (Test-WatchRepositoryKeyMatch -Left ([string]$record.repositoryKey) -Right $RepositoryKey)) {
            continue
        }
        # Preview launches are capped separately so a burst of previews can never evict real history.
        if ([string]$record.launchMode -ceq 'preview') {
            if ($previewCount -ge $MaximumPreviewCount) { continue }
            $previewCount++
        }
        [void]$selected.Add($trusted)
    }
    return , @($selected.ToArray())
}

$script:WatchRepositoryRecordName = 'repository.v1.json'

function Get-WatchRepositoryKey {
    <#
        Stable identity of the consumer repository a launch serves: its git top-level path, or (for a
        config outside any git repository) the role config directory. Case-insensitive on Windows.
    #>
    param([AllowEmptyString()][string]$ConsumerRepositoryRoot, [AllowEmptyString()][string]$ConfigFile)
    $basis = if ($ConsumerRepositoryRoot) { "repo:$ConsumerRepositoryRoot" }
        elseif ($ConfigFile) { "config:$(Split-Path ([IO.Path]::GetFullPath($ConfigFile)) -Parent)" }
        else { return '' }
    $basis = ($basis -replace '[\\/]+', '/').TrimEnd('/')
    if ($IsWindows) { $basis = $basis.ToLowerInvariant() }
    return $basis
}

function Test-WatchRepositoryKeyMatch {
    param([AllowEmptyString()][string]$Left, [AllowEmptyString()][string]$Right)
    if (-not $Left -or -not $Right) { return $false }
    return [string]::Equals($Left, $Right, $(if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }))
}

function Read-WatchRepositoryRecord {
    <# The private repository record of one trusted watch-state root, or $null when absent/untrusted/invalid. #>
    param([Parameter(Mandatory)][string]$StateDir)
    $path = Join-Path $StateDir $script:WatchRepositoryRecordName
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        $trustedPath = Assert-AgentTrustedFile -Path $path -AllowedRoot $StateDir -Private
        $record = Get-Content -LiteralPath $trustedPath -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($record -isnot [Collections.IDictionary] -or [int]$record.schemaVersion -ne 1 -or -not $record.repositoryKey) { return $null }
        return $record
    }
    catch {
        Write-Warning "Ignoring unreadable launch repository record '$path': $($_.Exception.Message)"
        return $null
    }
}

function Write-WatchRepositoryRecord {
    param(
        [Parameter(Mandatory)][string]$StateDir,
        [Parameter(Mandatory)][string]$RepositoryKey,
        [AllowEmptyString()][string]$RepositoryRoot,
        [Parameter(Mandatory)][string]$LaunchMode
    )
    $path = Join-Path $StateDir $script:WatchRepositoryRecordName
    $record = [ordered]@{
        schemaVersion = 1; repositoryKey = $RepositoryKey; repositoryRoot = $RepositoryRoot
        launchMode = $LaunchMode; ownerProcessId = $PID; createdUtc = [DateTime]::UtcNow.ToString('o')
    }
    [IO.File]::WriteAllText($path, (ConvertTo-AgentCanonicalJson $record), [Text.UTF8Encoding]::new($false))
    if (-not $IsWindows) {
        [IO.File]::SetUnixFileMode($path, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite)
    }
    return (Assert-AgentTrustedFile -Path $path -AllowedRoot $StateDir -Private)
}

function Test-WatchStateRootRunning {
    <#
        Conservative liveness of a prior launch. Any of these counts as running (and PID reuse errs on
        the side of keeping the root): an owner PID in its repository record or broker descriptor, or
        the dashboard PID in its canvas bridge file, that names a live process; an unreadable record;
        or any file written within RecentWriteMinutes (covers older launches that recorded no PID).
    #>
    param(
        [Parameter(Mandatory)][string]$StateDir,
        [ValidateRange(1, 10080)][int]$RecentWriteMinutes = 60
    )
    foreach ($pair in @(@($script:WatchRepositoryRecordName, 'ownerProcessId'), @('broker.descriptor.v1.json', 'ownerProcessId'),
            @('canvas-bridge.v1.json', 'dashboardPid'))) {
        $path = Join-Path $StateDir $pair[0]
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        try { $ownerPid = [int]((Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable)[$pair[1]]) }
        catch { return $true }
        if ($ownerPid -gt 0 -and (Get-Process -Id $ownerPid -ErrorAction SilentlyContinue)) { return $true }
    }
    $recentCutoffUtc = [DateTime]::UtcNow.AddMinutes(-$RecentWriteMinutes)
    $recent = Get-ChildItem -LiteralPath $StateDir -Recurse -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTimeUtc -gt $recentCutoffUtc } | Select-Object -First 1
    return [bool]$recent
}

function Get-WatchHistoryPrunePlan {
    <#
        Which prior launch roots a human-run -PruneHistory would remove: everything beyond the Keep
        newest roots of each repository, plus unknown-repository roots only when PruneUnknown is set.
        Untrusted roots and roots whose watch is still running are never selected.
    #>
    param(
        [Parameter(Mandatory)][string]$WatchRoot,
        [Parameter(Mandatory)][string]$RepositoryRoot,
        [Parameter(Mandatory)][int]$Keep,
        [switch]$PruneUnknown
    )
    $root = [IO.Path]::GetFullPath($WatchRoot)
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return , @() }
    $kept = @{}
    $plan = [Collections.Generic.List[object]]::new()
    foreach ($candidate in @(Get-ChildItem -LiteralPath $root -Directory -Force -ErrorAction Stop |
            Where-Object { $_.Name -cmatch '^\d{8}T\d{6}Z-[0-9a-f]{8}$' } | Sort-Object -Property Name -Descending)) {
        try { $trusted = Resolve-AgentTrustedRoot -Path $candidate.FullName -Kind watch-state -RepositoryRoot $RepositoryRoot }
        catch {
            Write-Warning "Skipping untrusted launch root '$($candidate.FullName)': $($_.Exception.Message)"
            continue
        }
        if (Test-WatchStateRootRunning -StateDir $trusted) { continue }
        $record = Read-WatchRepositoryRecord -StateDir $trusted
        if (-not $record) {
            if ($PruneUnknown) { [void]$plan.Add([pscustomobject]@{ Path = $trusted; RepositoryKey = '' }) }
            continue
        }
        $key = [string]$record.repositoryKey
        if ($IsWindows) { $key = $key.ToLowerInvariant() }
        $kept[$key] = 1 + [int]$kept[$key]
        if ($kept[$key] -gt $Keep) { [void]$plan.Add([pscustomobject]@{ Path = $trusted; RepositoryKey = $key }) }
    }
    return , @($plan.ToArray())
}

function Assert-WatchManualRolePolicy {
    <#
        In-memory validation of one manual role entry BEFORE any state root, descriptor file, or
        child process exists. Mirrors the broker's own Assert-RoleCapabilityPolicy exactly, so a
        descriptor this launcher would be unable to serve is never written to disk in the first
        place.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('reviewer', 'review-handler')][string]$Role,
        [Parameter(Mandatory)][Collections.IDictionary]$RoleEntry
    )
    $harnessRole = Get-AgentHarnessCapabilityDescriptor -Role $Role
    $lockable = @(@($harnessRole.allowedManualCapabilities) + @($harnessRole.delegableDefaultOff))
    $capabilities = @($RoleEntry.capabilities)
    $mandatoryDenies = @($RoleEntry.mandatoryDenies)
    $absoluteDenies = @($RoleEntry.absoluteDenies)
    if ($mandatoryDenies -cnotcontains $harnessRole.delegableDefaultOff -or
        @($capabilities | Where-Object { $harnessRole.allowedManualCapabilities -cnotcontains $_ }).Count -gt 0 -or
        @($capabilities | Where-Object { $mandatoryDenies -ccontains $_ }).Count -gt 0 -or
        @($absoluteDenies | Where-Object { $lockable -cnotcontains $_ }).Count -gt 0 -or
        @($absoluteDenies | Where-Object { $capabilities -ccontains $_ }).Count -gt 0 -or
        @($absoluteDenies | Where-Object { $mandatoryDenies -cnotcontains $_ }).Count -gt 0) {
        throw "The manual '$Role' capability policy this launcher built is inconsistent; refusing to write a broker descriptor."
    }
}

if ($AttachOnly) {
    $StateDir = [IO.Path]::GetFullPath($StateDir)
    $StateDir = Resolve-AgentTrustedRoot -Path $StateDir -Kind watch-state `
        -RepositoryRoot ([IO.Path]::GetFullPath($toolkitRoot)) -Create
    $global:LASTEXITCODE = 0
    & $dashboardLauncher -StateDir $StateDir -ValidateOnly
    if ($LASTEXITCODE -ne 0) { throw "Dashboard preflight failed with code $LASTEXITCODE." }
    & $dashboardLauncher -StateDir $StateDir
    if ($LASTEXITCODE -ne 0) { throw "Dashboard exited with code $LASTEXITCODE." }
    return
}

if ($PruneHistory) {
    # Human-run, opt-in cleanup. Never launches anything and never touches a running watch's root.
    $pruneWatchRoot = [IO.Path]::GetFullPath((Get-AgentDefaultWatchStateRoot))
    $prunePlan = Get-WatchHistoryPrunePlan -WatchRoot $pruneWatchRoot -RepositoryRoot ([IO.Path]::GetFullPath($toolkitRoot)) `
        -Keep $PruneKeep -PruneUnknown:$PruneUnknown
    if ($prunePlan.Count -eq 0) {
        Write-Host "No launch history to prune under $pruneWatchRoot (keeping $PruneKeep per repository)."
        return
    }
    $removed = 0
    foreach ($entry in $prunePlan) {
        $label = if ($entry.RepositoryKey) { $entry.RepositoryKey } else { 'unknown repository' }
        if ($PSCmdlet.ShouldProcess($entry.Path, "Remove DevPilot launch history ($label)")) {
            Remove-Item -LiteralPath $entry.Path -Recurse -Force -ErrorAction Stop
            $removed++
        }
    }
    Write-Host "Pruned $removed of $($prunePlan.Count) launch root(s) under $pruneWatchRoot."
    return
}

# ---------------------------------------------------------------------------
# Static preflight (issue #114). Nothing below this block creates a state root, a durable/lease
# root, a broker descriptor, or a child process: every switch conflict, trust failure, and missing
# input is resolved and AGGREGATED first, so one run reports every actionable problem instead of
# one per invocation, and a rejected launch leaves no residue at all.
# ---------------------------------------------------------------------------
$launch = Resolve-WatchLaunchPolicy -Agent $Agent -ExplicitParameters @($PSBoundParameters.Keys) `
    -Golden:$Golden -PreviewOnly:$PreviewOnly -Operational:$Operational -Continuous:$Continuous -Once:$Once `
    -EnableReviewerTeamsNotifications:$EnableReviewerTeamsNotifications `
    -EnableReviewHandlerTeamsNotifications:$EnableReviewHandlerTeamsNotifications `
    -EnableReviewHandlerTeamsPrReferenceWrites:$EnableReviewHandlerTeamsPrReferenceWrites `
    -EnableReviewHandlerCodeUpdates:$EnableReviewHandlerCodeUpdates `
    -EnableManualReviewer:$EnableManualReviewer -EnableManualReviewHandler:$EnableManualReviewHandler `
    -EnableManualReviewerWrites:$EnableManualReviewerWrites `
    -EnableManualReviewHandlerCodeUpdates:$EnableManualReviewHandlerCodeUpdates `
    -ReviewerPullRequestId $ReviewerPullRequestId -ReviewHandlerPullRequestId $ReviewHandlerPullRequestId `
    -ReviewerOperationalCapabilities $reviewerOperationalCapabilities `
    -ReviewHandlerOperationalCapabilities $reviewHandlerOperationalCapabilities `
    -ReviewHandlerCodeUpdateCapabilities $reviewHandlerCodeUpdateCapabilities `
    -ReviewerMandatoryDenies $reviewerMandatoryDenies -ReviewHandlerMandatoryDenies $reviewHandlerMandatoryDenies `
    -ReviewerPreviewAbsoluteDenies $reviewerPreviewAbsoluteDenies `
    -ReviewHandlerPreviewAbsoluteDenies $reviewHandlerPreviewAbsoluteDenies
$launchReviewer = $launch.LaunchReviewer
$launchReviewHandler = $launch.LaunchReviewHandler
$preflightFailures = [Collections.Generic.List[string]]::new()
$preflightRemediation = [Collections.Generic.List[string]]::new()
foreach ($failure in @($launch.Failures)) { [void]$preflightFailures.Add($failure) }

function Add-WatchTrustedFileFailure {
    <#
        Records ONE trusted-file failure plus its scoped, copy/paste remediation instead of throwing
        immediately, so the operator sees every unsafe path in a single run. Never repairs anything.
    #>
    param(
        [Parameter(Mandatory)][string]$Description,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][Management.Automation.ErrorRecord]$ErrorRecord
    )
    [void]$preflightFailures.Add("$Description is not trusted: $($ErrorRecord.Exception.Message)")
    [void]$preflightRemediation.Add("$Description ($Path):")
    foreach ($command in Get-WatchTrustRemediation -Path $Path) { [void]$preflightRemediation.Add("    $command") }
}

$repositoryRoot = [IO.Path]::GetFullPath($toolkitRoot)
$defaultConfigRoot = [IO.Path]::GetFullPath((Join-Path (Get-Location) '.github\copilot\agents'))
$reviewerScriptPath = [IO.Path]::GetFullPath($reviewerScript)
$reviewHandlerScriptPath = [IO.Path]::GetFullPath($reviewHandlerScript)
try {
    $reviewerScript = Assert-AgentTrustedFile -Path $reviewerScriptPath `
        -AllowedRoot $repositoryRoot -ExpectedPath (Join-Path $repositoryRoot 'src\Agents\reviewer\Start-ReviewerAgent.ps1')
}
catch { Add-WatchTrustedFileFailure -Description 'Reviewer agent script' -Path $reviewerScriptPath -ErrorRecord $_ }
try {
    $reviewHandlerScript = Assert-AgentTrustedFile -Path $reviewHandlerScriptPath `
        -AllowedRoot $repositoryRoot -ExpectedPath (Join-Path $repositoryRoot 'src\Agents\review-handler\Start-ReviewHandlerAgent.ps1')
}
catch { Add-WatchTrustedFileFailure -Description 'Review-handler agent script' -Path $reviewHandlerScriptPath -ErrorRecord $_ }

function Resolve-WatchRoleConfigFile {
    <#
        Resolves and validates one role's config file exactly as before -- a config passed
        explicitly may live anywhere the operator trusts, a defaulted one must live under the
        consumer repository's own agent config root -- but records failures for aggregation instead
        of throwing on the first one.
    #>
    param(
        [Parameter(Mandatory)][string]$Description,
        [AllowEmptyString()][string]$ConfiguredPath,
        [Parameter(Mandatory)][string]$DefaultFileName,
        [Parameter(Mandatory)][bool]$Explicit
    )
    $path = [IO.Path]::GetFullPath($(if ($ConfiguredPath) { $ConfiguredPath } else { Join-Path $defaultConfigRoot $DefaultFileName }))
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        [void]$preflightFailures.Add("$Description config was not found: $path")
        return $path
    }
    try {
        return Assert-AgentTrustedFile -Path $path -AllowedRoot $(if ($Explicit) { '' } else { $defaultConfigRoot })
    }
    catch {
        Add-WatchTrustedFileFailure -Description "$Description config" -Path $path -ErrorRecord $_
        return $path
    }
}

# A role's config is required only when that role runs automatically or its manual role was
# enabled -- unchanged from before, now including the roles Golden enables implicitly.
$reviewerConfigExplicit = $PSBoundParameters.ContainsKey('ReviewerConfigFile')
$reviewHandlerConfigExplicit = $PSBoundParameters.ContainsKey('ReviewHandlerConfigFile')
if ($launchReviewer -or $launch.Reviewer.ManualEnabled) {
    $ReviewerConfigFile = Resolve-WatchRoleConfigFile -Description 'Reviewer' -ConfiguredPath $ReviewerConfigFile `
        -DefaultFileName 'reviewer.config.json' -Explicit $reviewerConfigExplicit
}
if ($launchReviewHandler -or $launch.ReviewHandler.ManualEnabled) {
    $ReviewHandlerConfigFile = Resolve-WatchRoleConfigFile -Description 'Review-handler' -ConfiguredPath $ReviewHandlerConfigFile `
        -DefaultFileName 'review-handler.config.json' -Explicit $reviewHandlerConfigExplicit
}

$consumerRepositoryRoot = ''
$git = Get-Command git -ErrorAction SilentlyContinue
$configForRepository = if ($ReviewerConfigFile) { $ReviewerConfigFile } else { $ReviewHandlerConfigFile }
if ($git -and $configForRepository -and (Test-Path -LiteralPath $configForRepository -PathType Leaf)) {
    $toplevel = & $git.Source -C (Split-Path $configForRepository -Parent) rev-parse --show-toplevel 2>$null
    if ($LASTEXITCODE -eq 0 -and $toplevel) { $consumerRepositoryRoot = ([string]$toplevel).Trim() }
}
if (-not $OperatorAlias) {
    $email = if ($git -and $consumerRepositoryRoot) {
        & $git.Source -C $consumerRepositoryRoot config user.email 2>$null
    }
    $candidate = if ($email) { ([string]$email).Trim().Split('@')[0] } else { ([string]$env:USERNAME).Trim() }
    if ($candidate -notmatch '^[A-Za-z0-9._-]+$') {
        [void]$preflightFailures.Add('Could not detect a safe operator alias. Configure git user.email or pass -OperatorAlias.')
    }
    else {
        $OperatorAlias = $candidate
    }
}

# Path shape of every trusted root is checked here, before any of them is created; the roots
# themselves are created only once the whole preflight has passed.
if (-not $StateDir) {
    $watchId = '{0}-{1}' -f ([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')), ([Guid]::NewGuid().ToString('N').Substring(0, 8))
    $StateDir = Join-Path (Get-AgentDefaultWatchStateRoot) $watchId
}
if (-not $DurableStateRoot) { $DurableStateRoot = Get-AgentDefaultDurableStateRoot }
if (-not $LeaseRoot) { $LeaseRoot = Get-AgentDefaultLeaseRoot }
$StateDir = [IO.Path]::GetFullPath($StateDir)
$DurableStateRoot = [IO.Path]::GetFullPath($DurableStateRoot)
$LeaseRoot = [IO.Path]::GetFullPath($LeaseRoot)
foreach ($rootCheck in @(
        @{ Kind = 'watch-state'; Path = $StateDir },
        @{ Kind = 'durable-state'; Path = $DurableStateRoot },
        @{ Kind = 'lease'; Path = $LeaseRoot })) {
    if (Test-AgentPathWithin -Path $rootCheck.Path -Root $repositoryRoot) {
        [void]$preflightFailures.Add("$($rootCheck.Kind) root '$($rootCheck.Path)' must be outside the repository.")
    }
}
foreach ($rootPair in @(
        @($StateDir, $DurableStateRoot), @($StateDir, $LeaseRoot), @($DurableStateRoot, $LeaseRoot))) {
    if ((Test-AgentPathWithin -Path $rootPair[0] -Root $rootPair[1]) -or
        (Test-AgentPathWithin -Path $rootPair[1] -Root $rootPair[0])) {
        [void]$preflightFailures.Add("Trusted roots '$($rootPair[0])' and '$($rootPair[1])' must not contain one another.")
    }
}

# Validate the dashboard runtime and build before creating any trusted roots. Descriptor trust is
# validated again after transactional preparation, but missing Node/npm, dependencies, native
# renderer support, or built assets must fail here with no state residue.
if ($preflightFailures.Count -eq 0) {
    try {
        $global:LASTEXITCODE = 0
        & $dashboardLauncher -StateDir $StateDir -LaunchMode $launch.LaunchMode -ValidateOnly
        if ($LASTEXITCODE -ne 0) {
            [void]$preflightFailures.Add("Dashboard runtime preflight failed with code $LASTEXITCODE.")
        }
    }
    catch {
        [void]$preflightFailures.Add("Dashboard runtime preflight failed: $($_.Exception.Message)")
    }
}

if ($preflightFailures.Count -gt 0) {
    if ($preflightRemediation.Count -gt 0) {
        Write-Host 'Fix the unsafe path(s) with exactly these commands, then run the launcher again:' -ForegroundColor Yellow
        foreach ($line in $preflightRemediation) { Write-Host "  $line" -ForegroundColor Yellow }
    }
    throw ("Launch preflight failed with $($preflightFailures.Count) problem(s):`n" +
        ((@($preflightFailures) | ForEach-Object { "  - $_" }) -join "`n"))
}

# In-memory broker descriptor: built and validated before a single directory exists.
$manualRoles = [ordered]@{}
if ($launch.Reviewer.ManualEnabled) {
    $reviewerCapabilities = @($launch.Reviewer.ManualCapabilities)
    $manualRoles.reviewer = [ordered]@{
        enabled = $true; configFile = $ReviewerConfigFile
        configRoot = (Split-Path $ReviewerConfigFile -Parent); scriptPath = $reviewerScript
        capabilities = $reviewerCapabilities
        mandatoryDenies = @($launch.Reviewer.MandatoryDenies)
        absoluteDenies = @($launch.Reviewer.AbsoluteDenies)
    }
    Assert-WatchManualRolePolicy -Role reviewer -RoleEntry $manualRoles.reviewer
}
if ($launch.ReviewHandler.ManualEnabled) {
    $handlerCapabilities = @($launch.ReviewHandler.ManualCapabilities)
    $manualRoles.'review-handler' = [ordered]@{
        enabled = $true; configFile = $ReviewHandlerConfigFile
        configRoot = (Split-Path $ReviewHandlerConfigFile -Parent); scriptPath = $reviewHandlerScript
        capabilities = $handlerCapabilities
        mandatoryDenies = @($launch.ReviewHandler.MandatoryDenies)
        absoluteDenies = @($launch.ReviewHandler.AbsoluteDenies)
    }
    Assert-WatchManualRolePolicy -Role review-handler -RoleEntry $manualRoles.'review-handler'
}

# ---------------------------------------------------------------------------
# Pre-spawn disclosure: exactly what this launch is about to be allowed to do, printed before any
# root, descriptor, or child exists -- and printed unchanged under -WhatIf, which then stops here.
# ---------------------------------------------------------------------------
$automaticRoleNames = @(@(
        $(if ($launchReviewer) { 'reviewer' }), $(if ($launchReviewHandler) { 'review-handler' })) |
    Where-Object { $_ })
$manualRoleNames = @($manualRoles.Keys)
$enabledWrites = [Collections.Generic.List[string]]::new()
foreach ($role in @($launch.Reviewer, $launch.ReviewHandler)) {
    foreach ($capability in @($role.AutomaticCapabilities)) { [void]$enabledWrites.Add("$($role.Role) automatic: $capability") }
    foreach ($capability in @($role.ManualCapabilities)) {
        if ($role.Role -cin $manualRoleNames) { [void]$enabledWrites.Add("$($role.Role) manual: $capability") }
    }
}
if ($launch.ReviewerTeamsNotifications) { [void]$enabledWrites.Add('reviewer automatic: Teams notifications') }
if ($launch.ReviewHandlerTeamsNotifications) { [void]$enabledWrites.Add('review-handler automatic: Teams notifications') }
if ($launch.ReviewHandlerTeamsPrReferenceWrites) {
    [void]$enabledWrites.Add('review-handler wrapper: Teams PR coordination comments (also inherited by owned manual turns)')
}
$defaultDenials = [Collections.Generic.List[string]]::new()
foreach ($role in @($launch.Reviewer, $launch.ReviewHandler)) {
    foreach ($capability in @($role.MandatoryDenies)) {
        $suffix = if (@($role.AbsoluteDenies) -ccontains $capability) { ' (absolute, non-delegable)' } else { ' (default off)' }
        [void]$defaultDenials.Add("$($role.Role): $capability$suffix")
    }
}
Write-Host 'DevPilot launch plan' -ForegroundColor Cyan
Write-Host "  Consumer repository : $(if ($consumerRepositoryRoot) { $consumerRepositoryRoot } else { '(not a git repository)' })"
Write-Host "  Operator            : $OperatorAlias"
Write-Host "  Mode                : $(if ($launch.LaunchMode -eq 'operational') { 'OPERATIONAL' } else { 'PREVIEW ONLY' })"
Write-Host "  Automatic roles     : $(if ($automaticRoleNames.Count -gt 0) { $automaticRoleNames -join ', ' } else { 'none' })"
Write-Host "  Manual (broker) roles: $(if ($manualRoleNames.Count -gt 0) { $manualRoleNames -join ', ' } else { 'none' })"
Write-Host "  Cycling             : $(if ($launch.Continuous) { "continuous, every $IntervalSeconds second(s)" } else { 'one cycle' })"
Write-Host "  Watch state root    : $StateDir"
$preflightTargets = @(@(
        $(if ($launchReviewer) { [pscustomobject]@{ Role = 'reviewer'; Model = $ReviewerModel; ReasoningEffort = $ReviewerReasoningEffort } })
        $(if ($launchReviewHandler) { [pscustomobject]@{ Role = 'review-handler'; Model = $ReviewHandlerModel; ReasoningEffort = $ReviewHandlerReasoningEffort } })
    ) | Where-Object { $_ -and $_.Model })
$preflightModels = @($preflightTargets | ForEach-Object Model | Select-Object -Unique)
$modelPlanParts = @($preflightTargets | ForEach-Object { "$($_.Role) $(Get-AgentModelPlanLabel -Model $_.Model -ReasoningEffort $_.ReasoningEffort)" })
Write-Host "  Models              : $(if ($modelPlanParts.Count -gt 0) { $modelPlanParts -join '; ' } else { 'none (no automatic roles)' })"
Write-Host (Get-AgentModelPreflightPlanLine -Models $preflightModels -Skip:$SkipModelPreflight)
Write-Host "  Copilot canvas      : $($launch.CanvasBridgeNotice -replace '^canvas: ', '')"
Write-Host "  Enabled writes      : $(if ($enabledWrites.Count -gt 0) { $enabledWrites -join '; ' } else { 'none' })"
Write-Host "  Default denials     : $(if ($defaultDenials.Count -gt 0) { $defaultDenials -join '; ' } else { 'none' })"
if ($launch.LaunchMode -eq 'operational') {
    Write-Host '  Preview alternative : re-run this exact command with -PreviewOnly to observe the same agents with every write, notification, and grant permanently disabled.' -ForegroundColor Yellow
}
else {
    Write-Host '  Preview alternative : already preview-only; no write can be enabled or granted for the lifetime of this launch.'
}

if (-not $PSCmdlet.ShouldProcess($StateDir, "Create watch state and launch DevPilot agents ($($launch.LaunchMode))")) {
    return
}

# Fail fast when a configured model cannot answer through the same `agency copilot --` path the
# agents use; otherwise every cycle defers with the same headless CLI error and nothing surfaces.
if (-not $SkipModelPreflight -and $preflightModels.Count -gt 0) {
    # Validate before launching anything: a value such as '--yolo' must never reach the CLI as a flag.
    foreach ($model in $preflightModels) { [void](Assert-AgentSupportedModel -ModelId $model -Where 'model preflight') }
    $preflightAgency = (Get-Command agency -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    Write-Host "Model preflight: verifying $(@($preflightTargets | ForEach-Object { Get-AgentModelPlanLabel -Model $_.Model -ReasoningEffort $_.ReasoningEffort } | Select-Object -Unique) -join ', ')..." -ForegroundColor DarkGray
    Assert-AgentModelPreflight -Models @($preflightTargets | ForEach-Object Model) `
        -ReasoningEfforts @($preflightTargets | ForEach-Object { [string]$_.ReasoningEffort }) `
        -AgencyPath $preflightAgency -TimeoutSeconds 180
}

# ---------------------------------------------------------------------------
# Transactional preparation. Everything created from here on is tracked so a dashboard preflight
# failure can undo exactly what THIS invocation created and nothing else.
# ---------------------------------------------------------------------------
$watchStateRoot = [IO.Path]::GetFullPath((Get-AgentDefaultWatchStateRoot))
$watchRepositoryKey = Get-WatchRepositoryKey -ConsumerRepositoryRoot $consumerRepositoryRoot -ConfigFile $configForRepository
# Enumerated BEFORE the current state root exists, so the current launch can never appear in its
# own history and the newest prior launch is never displaced by it.
$priorStateDirs = Get-PriorWatchStateDir -WatchRoot $watchStateRoot -RepositoryRoot $repositoryRoot `
    -CurrentStateDir $StateDir -ExcludedRoots @($DurableStateRoot, $LeaseRoot) -RepositoryKey $watchRepositoryKey
$stateDirCreatedHere = $false
$durableStateRootCreatedHere = $false
$leaseRootCreatedHere = $false

function Remove-LaunchPreparationResidue {
    <#
        Removes ONLY roots this invocation created. Shared durable-state and lease roots are
        removed only while still empty; a concurrently populated root is left intact.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$DescriptorPath)
    if ($DescriptorPath -and (Test-Path -LiteralPath $DescriptorPath -PathType Leaf)) {
        Remove-Item -LiteralPath $DescriptorPath -Force -ErrorAction Stop
    }
    foreach ($root in @(
            @{ Path = $LeaseRoot; Kind = 'lease'; CreatedHere = $leaseRootCreatedHere },
            @{ Path = $DurableStateRoot; Kind = 'durable-state'; CreatedHere = $durableStateRootCreatedHere })) {
        if (-not $root.CreatedHere -or -not (Test-Path -LiteralPath $root.Path -PathType Container)) { continue }
        [void](Resolve-AgentTrustedRoot -Path $root.Path -Kind $root.Kind -RepositoryRoot $repositoryRoot)
        if (@(Get-ChildItem -LiteralPath $root.Path -Force).Count -eq 0) {
            Remove-Item -LiteralPath $root.Path -Force -ErrorAction Stop
        }
    }
    if ($stateDirCreatedHere -and (Test-Path -LiteralPath $StateDir -PathType Container)) {
        [void](Resolve-AgentTrustedRoot -Path $StateDir -Kind watch-state -RepositoryRoot $repositoryRoot)
        $repositoryRecordPath = Join-Path $StateDir $script:WatchRepositoryRecordName
        if (Test-Path -LiteralPath $repositoryRecordPath -PathType Leaf) {
            Remove-Item -LiteralPath $repositoryRecordPath -Force -ErrorAction Stop
        }
        if (@(Get-ChildItem -LiteralPath $StateDir -Force).Count -eq 0) {
            Remove-Item -LiteralPath $StateDir -Force -ErrorAction Stop
        }
    }
}

$brokerDescriptorPath = ''
try {
    $StateDir = Resolve-AgentTrustedRoot -Path $StateDir -Kind watch-state `
        -RepositoryRoot $repositoryRoot -Create -CreatedByCaller ([ref]$stateDirCreatedHere)
    $DurableStateRoot = Resolve-AgentTrustedRoot -Path $DurableStateRoot `
        -Kind durable-state -RepositoryRoot $repositoryRoot -DisallowedRoots @($StateDir) -Create `
        -CreatedByCaller ([ref]$durableStateRootCreatedHere)
    $LeaseRoot = Resolve-AgentTrustedRoot -Path $LeaseRoot `
        -Kind lease -RepositoryRoot $repositoryRoot -DisallowedRoots @($StateDir, $DurableStateRoot) -Create `
        -CreatedByCaller ([ref]$leaseRootCreatedHere)
}
catch {
    $preparationError = $_
    try {
        Remove-LaunchPreparationResidue -DescriptorPath ''
    }
    catch {
        Write-Warning "Could not fully remove launch preparation residue: $($_.Exception.Message)"
    }
    throw $preparationError
}

try {
    if ($watchRepositoryKey) {
        [void](Write-WatchRepositoryRecord -StateDir $StateDir -RepositoryKey $watchRepositoryKey `
                -RepositoryRoot $consumerRepositoryRoot -LaunchMode $launch.LaunchMode)
    }
    if ($manualRoles.Count -gt 0) {
        $brokerDescriptorPath = Join-Path $StateDir 'broker.descriptor.v1.json'
        $brokerDescriptor = [ordered]@{
            schemaVersion = 1; ownerProcessId = $PID; stateRoot = $StateDir
            durableStateRoot = $DurableStateRoot; leaseRoot = $LeaseRoot
            operatorAlias = $OperatorAlias; roles = $manualRoles
        }
        if (Test-Path -LiteralPath $brokerDescriptorPath) {
            [void](Assert-AgentTrustedFile -Path $brokerDescriptorPath -AllowedRoot $StateDir -Private)
        }
        [IO.File]::WriteAllText($brokerDescriptorPath,
            (ConvertTo-AgentCanonicalJson $brokerDescriptor), [Text.UTF8Encoding]::new($false))
        if (-not $IsWindows) {
            [IO.File]::SetUnixFileMode($brokerDescriptorPath,
                [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite)
        }
        $brokerDescriptorPath = Assert-AgentTrustedFile -Path $brokerDescriptorPath -AllowedRoot $StateDir -Private
    }
    $global:LASTEXITCODE = 0
    # Current run first, then the most recent trusted prior launches as history-only roots: the
    # dashboard moves their no-longer-heartbeating agents to History as interrupted. Durable-state
    # and lease roots are structurally excluded by Get-PriorWatchStateDir.
    $dashboardParameters = @{ StateDir = @($StateDir); LaunchMode = $launch.LaunchMode }
    if (@($priorStateDirs).Count -gt 0) { $dashboardParameters.HistoryStateDir = @($priorStateDirs) }
    if ($brokerDescriptorPath) {
        $dashboardParameters.BrokerDescriptorPath = $brokerDescriptorPath
    }
    if ($Headless) { $dashboardParameters.Headless = $true }
    & $dashboardLauncher @dashboardParameters -ValidateOnly
    if ($LASTEXITCODE -ne 0) {
        throw "Dashboard preflight failed with code $LASTEXITCODE; no agent was started."
    }
}
catch {
    $preparationError = $_
    try {
        Remove-LaunchPreparationResidue -DescriptorPath $brokerDescriptorPath
    }
    catch {
        Write-Warning "Could not fully remove launch preparation residue: $($_.Exception.Message)"
    }
    throw $preparationError
}

$sessionSuffix = [Guid]::NewGuid().ToString('N').Substring(0, 8)
if (-not $ReviewerAgentName) { $ReviewerAgentName = "reviewer-watch-$sessionSuffix" }
if (-not $ReviewHandlerAgentName) { $ReviewHandlerAgentName = "review-handler-watch-$sessionSuffix" }

$specs = New-Object System.Collections.Generic.List[object]
if ($launchReviewer) {
    [void]$specs.Add([pscustomobject]@{
        Role = 'reviewer'
        Script = $reviewerScript
        ConfigFile = $ReviewerConfigFile
        StateDir = (Join-Path $StateDir 'reviewer')
        AgentName = $ReviewerAgentName
        PullRequestId = $ReviewerPullRequestId
        Model = $ReviewerModel
        ReasoningEffort = $ReviewerReasoningEffort
        IncludeOwn = [bool]$IncludeOwnPullRequests
        Capabilities = @($launch.Reviewer.AutomaticCapabilities)
        TeamsNotifications = $launch.ReviewerTeamsNotifications
        TeamsPrReferenceWrites = $false
    })
}
if ($launchReviewHandler) {
    [void]$specs.Add([pscustomobject]@{
        Role = 'review-handler'
        Script = $reviewHandlerScript
        ConfigFile = $ReviewHandlerConfigFile
        StateDir = (Join-Path $StateDir 'review-handler')
        AgentName = $ReviewHandlerAgentName
        PullRequestId = $ReviewHandlerPullRequestId
        Model = $ReviewHandlerModel
        ReasoningEffort = $ReviewHandlerReasoningEffort
        IncludeOwn = $false
        Capabilities = @($launch.ReviewHandler.AutomaticCapabilities)
        TeamsNotifications = $launch.ReviewHandlerTeamsNotifications
        TeamsPrReferenceWrites = $launch.ReviewHandlerTeamsPrReferenceWrites
    })
}

$pwsh = Resolve-AgentPwshPath
$children = New-Object System.Collections.Generic.List[object]
$automaticSpecs = [Collections.Generic.List[object]]::new()
try {
    foreach ($spec in $specs) {
        New-Item -ItemType Directory -Force -Path $spec.StateDir | Out-Null
        $childArguments = @(
            '-NoLogo', '-NoProfile', '-NonInteractive', '-File', $spec.Script,
            '-ConfigFile', $spec.ConfigFile, '-StateDir', $spec.StateDir,
            '-DurableStateRoot', $DurableStateRoot, '-LeaseRoot', $LeaseRoot,
            '-AgentName', $spec.AgentName, '-OperatorAlias', $OperatorAlias,
            '-OutputMode', 'Json'
        )
        # Typed equivalent of the prior child parameter: OutputMode = 'Json'
        if ($launch.Continuous) {
            $childArguments += @('-IntervalSeconds', [string]$IntervalSeconds)
        }
        else {
            $childArguments += '-Once'
            # Typed equivalent of the prior child parameter: Once = $true
        }
        if ($spec.PullRequestId -gt 0) { $childArguments += @('-PullRequestId', [string]$spec.PullRequestId) }
        if ($spec.Model) { $childArguments += @('-Model', $spec.Model) }
        if ($spec.ReasoningEffort) {
            $childArguments += @('-ReasoningEffort', (Assert-AgentReasoningEffort -ReasoningEffort $spec.ReasoningEffort -Where "$($spec.Role) reasoning effort"))
        }
        if ($spec.IncludeOwn) { $childArguments += '-IncludeOwnPullRequests' }
        # Both the automatic capability set and the Teams opt-in come from the one resolved launch
        # policy (Resolve-WatchLaunchPolicy), which has already applied Golden's defaults and the
        # terminal preview-only ceiling -- so an automatic child can never be granted something the
        # same launch's manual broker role is denied, or the reverse.
        foreach ($capability in @($spec.Capabilities)) {
            $childArguments += "-$capability"
        }
        if ($spec.TeamsNotifications) {
            $childArguments += '-EnableTeamsNotifications'
        }
        if ($spec.TeamsPrReferenceWrites) { $childArguments += '-EnableTeamsPrReferenceWrites' }
        if ($launch.PreviewOnly) { $childArguments += '-PreviewOnly' }

        if ($launch.Golden) {
            # The trusted dashboard broker is the sole process/containment owner for Golden.
            # These are immutable automatic settings, never supplied by a dashboard request.
            [void]$automaticSpecs.Add([ordered]@{
                role = $spec.Role; arguments = @($childArguments)
                continuous = [bool]$launch.Continuous
            })
            continue
        }
        $stdoutPath = Join-Path $StateDir "$($spec.Role).stdout.jsonl"
        $stderrPath = Join-Path $StateDir "$($spec.Role).stderr.log"
        $owned = if (-not $launch.Continuous -and -not $launch.Operational) {
            New-AgentPersistentRedirectedProcess -FilePath $pwsh -ArgumentList $childArguments `
                -StandardOutputPath $stdoutPath -StandardErrorPath $stderrPath -WorkingDirectory $toolkitRoot
        }
        else {
            New-AgentRedirectedProcess -FilePath $pwsh -ArgumentList $childArguments `
                -StandardOutputPath $stdoutPath -StandardErrorPath $stderrPath -WorkingDirectory $toolkitRoot -LiveStandardOutput
        }
        $process = $owned.Process
        [void]$children.Add([pscustomobject]@{
            Role = $spec.Role
            Process = $process
            Owned = $owned
            StdOutPath = $stdoutPath
            StdErrPath = $stderrPath
        })
        Write-Host "Watching $($spec.Role) PID $($process.Id)." -ForegroundColor Cyan
    }
    if ($launch.Golden) {
        $brokerDescriptor.launcherControl = [ordered]@{
            schemaVersion = 1; sessionId = [Guid]::NewGuid().ToString('D')
            ownerStartIdentity = Get-AgentProcessStartIdentity -Process (Get-Process -Id $PID)
            automaticWorkers = @($automaticSpecs.ToArray())
        }
        [void](Assert-AgentTrustedFile -Path $brokerDescriptorPath -AllowedRoot $StateDir -Private)
        [IO.File]::WriteAllText($brokerDescriptorPath,
            (ConvertTo-AgentCanonicalJson $brokerDescriptor), [Text.UTF8Encoding]::new($false))
    }
    elseif ($brokerDescriptorPath) {
        # Only this launch's owned stdout captures have known local origin. Prior/copy/attach
        # roots are not provenance, even when their paths and PIDs happen to exist locally.
        try {
            $brokerDescriptor.localObservation = [ordered]@{
                schemaVersion = 1
                ownerStartIdentity = Get-AgentProcessStartIdentity -Process (Get-Process -Id $PID)
                streams = @($children | ForEach-Object {
                    [ordered]@{ role = $_.Role; processId = $_.Process.Id; eventLogPath = $_.StdOutPath }
                })
            }
            [void](Assert-AgentTrustedFile -Path $brokerDescriptorPath -AllowedRoot $StateDir -Private)
            [IO.File]::WriteAllText($brokerDescriptorPath,
                (ConvertTo-AgentCanonicalJson $brokerDescriptor), [Text.UTF8Encoding]::new($false))
        }
        catch {
            Write-Warning 'Local process origin is unavailable; overdue instances will remain visible as stale warnings.'
        }
    }
}
catch {
    foreach ($child in $children) {
        Close-OwnedAgentProcess -Process $child.Process -Role $child.Role
        [void](Complete-AgentRedirectedProcess -Child $child.Owned)
    }
    throw
}

Write-Host "Shared state root: $StateDir" -ForegroundColor Cyan
if ($launch.LaunchMode -eq 'operational') {
    Write-Information 'OPERATIONAL: this launch authorizes pull-request mutations. See the launch plan above for the exact automatic and manual capabilities.' -InformationAction Continue
    Write-Information "Review-handler code updates: $([bool]$launch.ReviewHandlerCodeUpdates) (code changes, local validation, session resume, and push)." -InformationAction Continue
    Write-Information "Teams notifications: reviewer=$([bool]$launch.ReviewerTeamsNotifications) review-handler=$([bool]$launch.ReviewHandlerTeamsNotifications)." -InformationAction Continue
    Write-Information "Wrapper-owned Teams PR reference writes: review-handler=$([bool]$launch.ReviewHandlerTeamsPrReferenceWrites)." -InformationAction Continue
    Write-Warning 'Closing the dashboard immediately stops owned agent process trees. Quit while agents are waiting when possible to avoid interrupting an in-flight operation.'
}
else {
    Write-Information 'PREVIEW ONLY: no code changes, pushes, replies, comments, summaries, votes, requeues, auto-complete, or notifications are enabled.' -InformationAction Continue
}
if ($launch.Continuous) {
    Write-Host "Agents will scan every $IntervalSeconds second(s) until the dashboard exits." -ForegroundColor Green
}

$startupFailure = $null
foreach ($child in $children) {
    $null = $child.Process.WaitForExit(3000)
    $child.Process.Refresh()
    if ($child.Process.HasExited -and $child.Process.ExitCode -ne 0) {
        $startupFailure = $child
        break
    }
}
if ($startupFailure) {
    foreach ($child in $children) {
        Close-OwnedAgentProcess -Process $child.Process -Role $child.Role
        [void](Complete-AgentRedirectedProcess -Child $child.Owned)
    }
    Write-Error "$($startupFailure.Role) exited during startup with code $($startupFailure.Process.ExitCode). Diagnostics: $($startupFailure.StdErrPath)"
    exit $startupFailure.Process.ExitCode
}

$dashboardCompletedNormally = $false
$agentsStoppedByDashboard = $false
$canvasBridgeEnvironment = @{}
if ($launch.CanvasBridge -and $brokerDescriptorPath) {
    # Passed through the environment rather than argv so the dashboard command line that the broker
    # pins for launch provenance stays byte-for-byte unchanged. The dashboard clears both on read.
    $canvasBridgeEnvironment = @{
        DEVPILOT_CANVAS_BRIDGE_FILE = (Join-Path $StateDir 'canvas-bridge.v1.json')
        DEVPILOT_CONSUMER_REPOSITORY_ROOT = $consumerRepositoryRoot
    }
    Write-Host "Copilot canvas bridge: enabled (open the 'DevPilot Operations' canvas in a Copilot app session for $(if ($consumerRepositoryRoot) { $consumerRepositoryRoot } else { 'this launch' }); pass -TerminalOnly to opt out)." -ForegroundColor Cyan
}
elseif (-not $Headless) {
    Write-Host "Copilot canvas bridge: $($launch.CanvasBridgeNotice -replace '^canvas: ', '')." -ForegroundColor DarkGray
}
try {
    foreach ($name in $canvasBridgeEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $canvasBridgeEnvironment[$name]) }
    $global:LASTEXITCODE = 0
    & $dashboardLauncher @dashboardParameters
    if ($LASTEXITCODE -ne 0) { throw "Dashboard exited with code $LASTEXITCODE." }
    $dashboardCompletedNormally = $true
}
finally {
    foreach ($name in $canvasBridgeEnvironment.Keys) { [Environment]::SetEnvironmentVariable($name, $null) }
    if (-not $dashboardCompletedNormally -or $launch.Continuous -or $launch.Operational) {
        foreach ($child in $children) {
            Close-OwnedAgentProcess -Process $child.Process -Role $child.Role
            [void](Complete-AgentRedirectedProcess -Child $child.Owned)
        }
        $agentsStoppedByDashboard = $true
    }
    else {
        $running = @($children | Where-Object {
            $_.Process.Refresh()
            -not $_.Process.HasExited
        })
        if ($running.Count -gt 0) {
            Write-Host "$($running.Count) preview agent(s) are still running." -ForegroundColor Yellow
            Write-Host "Reattach with: .\tools\Watch-DevPilotAgents.ps1 -AttachOnly -StateDir '$StateDir'" -ForegroundColor Yellow
        }
    }
}

if ($agentsStoppedByDashboard -and $dashboardCompletedNormally) {
    if (@($children | Where-Object { $_.Owned.ContainsKey('LiveStandardOutput') -and $_.Owned.StdOutTask.IsFaulted }).Count -gt 0) {
        throw '[live-stdout-capture-failed] A live stdout capture failed. All owned children have completed cleanup.'
    }
    exit 0
}
foreach ($child in $children) {
    $child.Process.Refresh()
    if ($child.Process.HasExited) {
        [void](Complete-AgentRedirectedProcess -Child $child.Owned)
    }
}
$failedChild = @($children | Where-Object {
    $_.Process.Refresh()
    $_.Process.HasExited -and $_.Process.ExitCode -ne 0
} | Select-Object -First 1)
if ($failedChild.Count -gt 0) { exit $failedChild[0].Process.ExitCode }
