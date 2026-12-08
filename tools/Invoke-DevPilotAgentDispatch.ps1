#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$DescriptorPath,
    [ValidateRange(1024, 65536)][int]$MaximumLineBytes = 65536,
    [ValidateRange(1, 3600)][int]$DraftLifetimeSeconds = 600,
    [ValidateRange(5, 300)][int]$NarrowingPreviewTtlSeconds = 120
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$toolkitRoot = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $toolkitRoot 'src\DevPilot.AgentHarness\DevPilot.AgentHarness.psd1') -Force
# The broker owns every automatic and manual worker it launches. Bind the broker
# before descriptor processing can start any child so abrupt dashboard/broker
# shutdown still reaps the full worker and model process hierarchy.
Initialize-AgentParentProcessContainment

$descriptorFullPath = [IO.Path]::GetFullPath($DescriptorPath)
$descriptorParent = Split-Path $descriptorFullPath -Parent
$trustedDescriptorRoot = Resolve-AgentTrustedRoot -Path $descriptorParent -Kind watch-state `
    -RepositoryRoot ([IO.Path]::GetFullPath($toolkitRoot))
$descriptorFullPath = Assert-AgentTrustedFile -Path $descriptorFullPath -AllowedRoot $trustedDescriptorRoot `
    -ExpectedPath (Join-Path $trustedDescriptorRoot 'broker.descriptor.v1.json') -Private
$descriptor = Get-Content -LiteralPath $descriptorFullPath -Raw -Encoding UTF8 |
    ConvertFrom-Json -AsHashtable -Depth 30 -ErrorAction Stop
if ([int]$descriptor.schemaVersion -ne 1 -or [int]$descriptor.ownerProcessId -le 0) {
    throw 'Broker descriptor is malformed.'
}
# issue #105 PR5 (broker-issuer anchor): captured from the freshly-parsed, unmutated descriptor
# hashtable, BEFORE the per-role loop below rewrites roleDescriptor.scriptPath/configFile in
# place -- Assert-AgentBrokerProcessAnchor (child side) parses the same on-disk file the same way
# and must land on the identical digest. Also pins this broker's own live process identity and
# the content hash of the exact script currently running, both independent of anything a request
# supplies, so every per-dispatch manifest can carry a value the child can verify without ever
# trusting the manifest itself.
$descriptorDigest = Get-AgentCanonicalDigest -InputObject $descriptor
$brokerProcessStartIdentity = Get-AgentProcessStartIdentity -Process (Get-Process -Id $PID)
$brokerScriptSha256 = [Convert]::ToHexString(
    [Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($PSCommandPath))).ToLowerInvariant()
# issue #105 final headless-broker bypass fix: an ordinary headless caller can run this exact
# script directly and drive both interactive-widening challenge stages entirely themselves --
# those confirmations are anti-mistake safeguards, never human authentication, but must be
# structurally unreachable unless this broker's own immediate OS parent really is the trusted
# interactive Dashboard (Start-DevPilotDashboard.ps1's locked Bun runtime spawning this exact
# script -- see Test-AgentDashboardLaunchProvenance for the full anchor). Computed exactly once,
# here, before the request loop starts; never re-evaluated per-request. Baseline describe/
# profile/manual (unwidened) dispatch are completely unaffected by this value.
$dashboardLaunchProfile = Get-AgentDashboardLaunchProfile -ToolkitRoot $toolkitRoot `
    -BrokerScriptPath $PSCommandPath -DescriptorPath $descriptorFullPath
$interactiveWideningAvailable = $dashboardLaunchProfile -ceq 'interactive'
# A canvas-started headless owner (Watch -Headless) is the same pinned Bun/broker chain without a
# renderer. It may own Golden automatic workers and local observation (both still re-check the
# grandparent ownerProcessId and start identity), but it never unlocks interactive widening.
$trustedDashboardLauncher = $dashboardLaunchProfile -cin @('interactive', 'headless')
$stateRoot = [IO.Path]::GetFullPath([string]$descriptor.stateRoot)
$durableRoot = [IO.Path]::GetFullPath([string]$descriptor.durableStateRoot)
$leaseRoot = [IO.Path]::GetFullPath([string]$descriptor.leaseRoot)
foreach ($root in @($stateRoot, $durableRoot, $leaseRoot)) {
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { throw "Trusted broker root does not exist: $root" }
}
if ($stateRoot -cne $trustedDescriptorRoot) { throw 'Broker descriptor state root does not match its trusted location.' }
$stateRoot = Resolve-AgentTrustedRoot -Path $stateRoot -Kind watch-state `
    -RepositoryRoot ([IO.Path]::GetFullPath($toolkitRoot))
$durableRoot = Resolve-AgentTrustedRoot -Path $durableRoot -Kind durable-state `
    -RepositoryRoot ([IO.Path]::GetFullPath($toolkitRoot)) -DisallowedRoots @($stateRoot)
$leaseRoot = Resolve-AgentTrustedRoot -Path $leaseRoot -Kind lease `
    -RepositoryRoot ([IO.Path]::GetFullPath($toolkitRoot)) -DisallowedRoots @($stateRoot, $durableRoot)
$expectedRoleScripts = @{
    reviewer = Join-Path $toolkitRoot 'src\Agents\reviewer\Start-ReviewerAgent.ps1'
    'review-handler' = Join-Path $toolkitRoot 'src\Agents\review-handler\Start-ReviewHandlerAgent.ps1'
}
function Assert-RoleCapabilityPolicy {
    <#
        issue #114: the ONE place that decides whether a launcher-written role policy
        {capabilities, mandatoryDenies, absoluteDenies} is internally consistent, shared by the
        startup descriptor sweep below and by Get-RoleDescriptor's per-request revalidation.
        absoluteDenies is the trusted launcher's terminal, non-delegable ceiling for the WHOLE
        launch (a preview-only launch names every mutation-capable capability there). It is read
        from the descriptor the launcher actually wrote -- never from a harness default -- so an
        operational launch can never be reinterpreted as a preview launch, or the reverse, by a
        later harness change. Returns the normalized, sorted absolute-deny set.
    #>
    param(
        [Parameter(Mandatory)][ValidateSet('reviewer', 'review-handler')][string]$Role,
        [Parameter(Mandatory)][hashtable]$RoleDescriptor
    )
    $harnessRole = Get-AgentHarnessCapabilityDescriptor -Role $Role
    $lockable = @(@($harnessRole.allowedManualCapabilities) + @($harnessRole.delegableDefaultOff))
    $capabilities = @($RoleDescriptor.capabilities)
    $mandatoryDenies = @($RoleDescriptor.mandatoryDenies)
    # A descriptor written before issue #114 simply has no absoluteDenies member; that is a valid,
    # unlocked (operational) launch, not a malformed one.
    $declared = @()
    if ($RoleDescriptor.Contains('absoluteDenies') -and $null -ne $RoleDescriptor['absoluteDenies']) {
        $declared = @($RoleDescriptor['absoluteDenies'])
    }
    foreach ($name in $declared) {
        if ($name -isnot [string] -or [string]$name -cnotmatch '^[A-Za-z][A-Za-z0-9]*$') {
            throw '[role-not-allowed] The configured absolute-deny policy is malformed.'
        }
    }
    $absoluteDenies = @($declared | Sort-Object -Unique)
    if ($absoluteDenies.Count -ne $declared.Count -or
        @($absoluteDenies | Where-Object { $lockable -cnotcontains $_ }).Count -gt 0 -or
        @($absoluteDenies | Where-Object { $capabilities -ccontains $_ }).Count -gt 0 -or
        @($absoluteDenies | Where-Object { $mandatoryDenies -cnotcontains $_ }).Count -gt 0) {
        throw '[role-not-allowed] The configured absolute-deny policy is inconsistent.'
    }
    if ($mandatoryDenies -cnotcontains $harnessRole.delegableDefaultOff -or
        @($capabilities | Where-Object { $mandatoryDenies -ccontains $_ }).Count -gt 0 -or
        @($capabilities | Where-Object { $harnessRole.allowedManualCapabilities -cnotcontains $_ }).Count -gt 0) {
        throw '[role-not-allowed] The configured manual capability policy is inconsistent.'
    }
    return $absoluteDenies
}
foreach ($role in @($descriptor.roles.Keys)) {
    if ($role -notin @('reviewer', 'review-handler')) { throw "Broker descriptor contains unsupported role '$role'." }
    $roleDescriptor = $descriptor.roles[$role]
    $roleDescriptor.scriptPath = Assert-AgentTrustedFile -Path ([IO.Path]::GetFullPath([string]$roleDescriptor.scriptPath)) `
        -AllowedRoot $toolkitRoot -ExpectedPath $expectedRoleScripts[$role]
    $configRoot = [IO.Path]::GetFullPath([string]$roleDescriptor.configRoot)
    if (-not (Test-Path -LiteralPath $configRoot -PathType Container)) {
        throw "Broker configuration root does not exist: $configRoot"
    }
    $expectedConfigPath = [IO.Path]::GetFullPath([string]$roleDescriptor.configFile)
    $roleDescriptor.configRoot = $configRoot
    $roleDescriptor.configFile = Assert-AgentTrustedFile -Path $expectedConfigPath `
        -AllowedRoot $configRoot -ExpectedPath $expectedConfigPath
    # Validated once here, at startup, before any request is served, and normalized in place so
    # every later reader (Get-RoleDescriptor, Get-BrokerCapabilityProfile, the widening path)
    # sees the same sorted, verified set rather than raw wire content.
    $roleDescriptor['absoluteDenies'] = @(Assert-RoleCapabilityPolicy -Role $role -RoleDescriptor $roleDescriptor)
}
$writerGate = [object]::new()
$drafts = @{}
$children = @{}
$automaticWorkers = @{}
$runPreparations = @{}
$manualTurns = @{}
$launcherControl = $null
$launcherClaim = $null
$shutdownRequestId = $null
$requestIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$requestIdOrder = [Collections.Generic.Queue[string]]::new()
$pollRequestIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$pollRequestIdOrder = [Collections.Generic.Queue[string]]::new()
# issue #105 PR4 (requirement 4): global requestId anti-replay tracking is bounded, not unbounded --
# a long-lived broker process must not grow $requestIds forever. Oldest ids are evicted once the
# tracked count exceeds this cap; replay protection only needs to hold for a request's realistic
# in-flight lifetime, not for the lifetime of the broker process.
[int]$MaxTrackedRequestIds = 8192
# issue #105 PR4: short TTL for each interactive widening confirmation step (describe-widening's
# challenge1, confirm-widening-preview's challenge2); a minted grant's own expiry is instead bound
# to the draft's own DraftLifetimeSeconds (a grant never outlives the draft it was minted for).
[int]$WideningChallengeTtlSeconds = 60
# PR3: in-memory-only preview bindings for the narrow-only settings editor (preview-narrowing /
# apply-narrowing). Never persisted, never a reusable proof -- a token is consumed (removed) the
# instant apply-narrowing succeeds, and any expired or otherwise-consumed token fails closed,
# requiring a fresh preview. Broker-local, exactly like $drafts.
$narrowingPreviews = @{}
$accepting = $true
[int]$AutomaticStartupInitialDeadlineSeconds = 120
[int]$AutomaticStartupRetryAttemptBudgetSeconds = 120

function Register-BrokerRequestId {
    <#
        Bounded anti-replay set (issue #105 PR4 requirement 4): returns $false (caller must reject)
        if Id was already registered; otherwise registers it and evicts the oldest tracked id once
        the bound is exceeded, keeping memory bounded across a long-lived broker process.
    #>
    param([Parameter(Mandatory)][string]$Id, [switch]$AutomationPoll)
    if ($requestIds.Contains($Id) -or $pollRequestIds.Contains($Id)) { return $false }
    # Background reads rotate their own bounded ring, never the replay history for
    # manual dispatch, widening, settings, cancellation, or scan-now.
    if ($AutomationPoll) {
        [void]$pollRequestIds.Add($Id)
        $pollRequestIdOrder.Enqueue($Id)
        while ($pollRequestIdOrder.Count -gt $MaxTrackedRequestIds) {
            [void]$pollRequestIds.Remove($pollRequestIdOrder.Dequeue())
        }
        return $true
    }
    if (-not $requestIds.Add($Id)) { return $false }
    $requestIdOrder.Enqueue($Id)
    while ($requestIdOrder.Count -gt $MaxTrackedRequestIds) { [void]$requestIds.Remove($requestIdOrder.Dequeue()) }
    return $true
}

function Get-OptionalMember {
    param([AllowNull()]$InputObject, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Write-DispatchProtocolMessage {
    param([Parameter(Mandatory)][hashtable]$Message)
    $line = ConvertTo-AgentCanonicalJson -InputObject $Message
    $bytes = $utf8.GetByteCount($line) + 1
    if ($bytes -gt $MaximumLineBytes) { throw 'Protocol output exceeds the line limit.' }
    [Threading.Monitor]::Enter($writerGate)
    try {
        [Console]::Out.WriteLine($line)
        [Console]::Out.Flush()
    }
    finally { [Threading.Monitor]::Exit($writerGate) }
}

function Write-Rejection {
    param([string]$RequestId, [string]$Code, [string]$Detail = '')
    $safeDetail = ($Detail -replace '[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]', '?')
    if ($safeDetail.Length -gt 1024) { $safeDetail = $safeDetail.Substring(0, 1024) }
    Write-DispatchProtocolMessage @{
        schemaVersion = 1; requestId = $RequestId; operation = 'rejected'
        code = $Code; detail = $safeDetail
    }
}

function Get-RoleDescriptor {
    # Exact-case role validation (issue #105 PR3 completion): this is the ONE shared lookup behind
    # describe/profile/preview-narrowing (via Get-BrokerCapabilityProfile) and, redundantly but
    # harmlessly, apply-narrowing/set-kill-switch's own independent -cnotin pre-checks -- so fixing
    # it here makes all five request-facing operations reject 'Reviewer'/'REVIEWER' consistently.
    # Plain PowerShell '-notin' and Hashtable key lookup (ContainsKey/the indexer) are BOTH
    # case-insensitive by default, so 'Reviewer' would otherwise silently resolve to the same role
    # as 'reviewer'. '-cnotin' rejects any non-exact-case role before $descriptor.roles is ever
    # consulted, and filtering .Keys with '-ceq' (rather than trusting ContainsKey/the indexer,
    # both case-insensitive on this Hashtable) is what actually retrieves the entry -- so no future
    # change to either check alone could reintroduce the casing bypass.
    param([string]$Role)
    $roleKeys = @($descriptor.roles.Keys | Where-Object { $_ -ceq $Role })
    if ($Role -cnotin @('reviewer', 'review-handler') -or $roleKeys.Count -ne 1) {
        throw '[role-not-allowed] The requested manual role is not configured.'
    }
    $roleDescriptor = $descriptor.roles[$roleKeys[0]]
    if (-not [bool]$roleDescriptor.enabled) { throw '[role-not-allowed] The requested manual role is disabled.' }
    # issue #114: revalidated per request (not merely at startup) and against the launcher's own
    # recorded absolute-deny set, so a preview-only launch's terminal ceiling is re-asserted on
    # every describe/profile/preview-narrowing/widening path rather than assumed from startup.
    $roleDescriptor['absoluteDenies'] = @(Assert-RoleCapabilityPolicy -Role $Role -RoleDescriptor $roleDescriptor)
    return $roleDescriptor
}

function Remove-DraftResidue {
    param([Parameter(Mandatory)][hashtable]$Draft)
    if ($Draft.ContainsKey('PromptGuard') -and $Draft['PromptGuard']) {
        $Draft['PromptGuard'].Dispose()
        $Draft['PromptGuard'] = $null
    }
    if ($Draft.ContainsKey('Guardian') -and $Draft['Guardian']) {
        $terminalPath = Join-Path $Draft.Snapshot.RuntimeRoot "guardian-$($Draft.GuardianToken).terminal.json"
        [IO.File]::WriteAllText($terminalPath, (ConvertTo-AgentCanonicalJson ([ordered]@{
                    schemaVersion = 1; operation = 'terminal-handoff'; token = [string]$Draft.GuardianToken
                })), [Text.UTF8Encoding]::new($false))
        if (-not $IsWindows) {
            [IO.File]::SetUnixFileMode($terminalPath,
                [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite)
        }
        [void]$Draft['Guardian'].Process.WaitForExit(5000)
        $Draft['Guardian'].Process.Refresh()
        if (-not $Draft['Guardian'].Process.HasExited) {
            Stop-ProcessTree $Draft['Guardian'].Process
            [void]$Draft['Guardian'].Process.WaitForExit(5000)
        }
        [void](Complete-AgentRedirectedProcess $Draft['Guardian'])
        $Draft['Guardian'] = $null
    }
    $draftRoot = [IO.Path]::GetFullPath([string]$Draft.Snapshot.Root)
    $manualRoot = [IO.Path]::GetFullPath((Join-Path $stateRoot 'manual-dispatch'))
    Remove-AgentContainedDirectory -Path $draftRoot -AllowedRoot $manualRoot `
        -LeafPattern '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
}

function Remove-ExpiredDrafts {
    $now = [DateTime]::UtcNow
    # issue #105 PR4 requirement 7: a CONSUMED draft that never made it into (or already left)
    # $children means Invoke-Dispatch failed/threw somewhere after marking it Consumed -- before,
    # during, or after child launch. Invoke-Dispatch's own catch block best-effort-cleans the most
    # common failure point immediately; this is the unconditional backstop (runs every loop tick,
    # ~every 100ms) that guarantees no consumed draft, and no sealed grant artifact under its
    # runtime root, is EVER left behind indefinitely regardless of which failure path produced it.
    $activeDraftIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $children.Values) { [void]$activeDraftIds.Add([string]$entry.DraftId) }
    foreach ($id in @($drafts.Keys)) {
        $draft = $drafts[$id]
        if ($draft.Consumed) {
            if (-not $activeDraftIds.Contains($id)) {
                if ($draft.Widening -and $draft.Widening.Stage -ceq 'minted') {
                    Remove-AgentWideningGrantArtifact -RuntimeRoot $draft.Snapshot.RuntimeRoot
                }
                Remove-DraftResidue $draft
                $drafts.Remove($id)
            }
            continue
        }
        if (($now - $draft.CreatedAt).TotalSeconds -le $DraftLifetimeSeconds) {
            continue
        }
        Remove-DraftResidue $draft
        $drafts.Remove($id)
    }
}

function Remove-ExpiredNarrowingPreviews {
    $now = [DateTime]::UtcNow
    foreach ($token in @($narrowingPreviews.Keys)) {
        if ($now -ge $narrowingPreviews[$token].ExpiresAtUtc) { $narrowingPreviews.Remove($token) }
    }
}

function Open-BrokerProvider {
    param(
        [hashtable]$RoleDescriptor,
        [ValidateRange(5, 120)][int]$TimeoutSeconds = 15,
        [Nullable[DateTime]]$DeadlineUtc
    )
    $configurationRoot = [IO.Path]::GetFullPath([string]$RoleDescriptor.configRoot)
    $expectedConfigPath = [IO.Path]::GetFullPath([string]$RoleDescriptor.configFile)
    $configPath = Assert-AgentTrustedFile -Path ([IO.Path]::GetFullPath([string]$RoleDescriptor.configFile)) `
        -AllowedRoot $configurationRoot -ExpectedPath $expectedConfigPath
    $repositoryRootValue = Get-OptionalMember $RoleDescriptor 'repositoryRoot'
    $repositoryRoot = if ($repositoryRootValue) {
        [IO.Path]::GetFullPath([string]$repositoryRootValue)
    }
    else {
        Resolve-AgentRepositoryRoot -ConfigPath $configPath
    }
    $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 |
        ConvertFrom-Json -AsHashtable -Depth 50 -ErrorAction Stop
    $repository = $config.repository
    $provider = [string]$config.provider
    if ($provider -eq 'GitHub') {
        $context = New-AgentProviderContext -Provider GitHub -Organization ([string]$repository.organization) `
            -RepositoryName ([string]$repository.name) -TimeoutSeconds $TimeoutSeconds
        return @{ ConfigPath = $configPath; Config = $config; Context = $context; Session = $null; RepositoryRoot = $repositoryRoot }
    }
    $agency = Get-Command agency -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $session = $null
    try {
        $session = Open-AgentMcpSession -AgencyPath $agency.Source -Server ado `
            -Organization ([string]$repository.organization) -Toolsets @('repos') `
            -TimeoutSeconds $TimeoutSeconds -DeadlineUtc $DeadlineUtc
        $invoker = {
            param($Name, $Arguments, $RawText)
            Invoke-AgentMcpTool -Session $session -Name $Name -Arguments $Arguments `
                -DeadlineUtc $DeadlineUtc -RawText:$RawText
        }.GetNewClosure()
        $context = New-AgentProviderContext -Provider AzureDevOps -Organization ([string]$repository.organization) `
            -Project ([string]$repository.project) -RepositoryName ([string]$repository.name) `
            -RepositoryId ([string]$repository.id) -McpInvoker $invoker -TimeoutSeconds $TimeoutSeconds
        return @{ ConfigPath = $configPath; Config = $config; Context = $context; Session = $session; RepositoryRoot = $repositoryRoot }
    }
    catch {
        if ($session) { Close-AgentMcpSession -Session $session -Abort }
        throw
    }
}

function Get-BrokerPullRequest {
    param([hashtable]$Provider, [int]$PullRequestId)
    if ($Provider.Context.Provider -eq 'GitHub') {
        return Get-AgentProviderPullRequestSnapshot -Context $Provider.Context -PullRequestId $PullRequestId
    }
    return & $Provider.Context.McpInvoker 'repo_pull_request' @{
        action = 'get'; orgName = $Provider.Context.Organization; project = $Provider.Context.Project
        repositoryId = $Provider.Context.RepositoryName; pullRequestId = $PullRequestId
    } $false
}

function ConvertTo-BrokerPrSnapshot {
    param($PullRequest, [int]$PullRequestId)
    $sourceCommitValue = Get-OptionalMember $PullRequest 'sourceCommitId'
    $sourceCommit = [string]$(if ($sourceCommitValue) { $sourceCommitValue } else {
            Get-OptionalMember (Get-OptionalMember $PullRequest 'lastMergeSourceCommit') 'commitId'
        })
    $sourceRefValue = Get-OptionalMember $PullRequest 'sourceRefName'
    $sourceRef = [string]$(if ($sourceRefValue) { $sourceRefValue } else {
            Get-OptionalMember (Get-OptionalMember $PullRequest 'head') 'ref'
        })
    $targetRefValue = Get-OptionalMember $PullRequest 'targetRefName'
    $targetRef = [string]$(if ($targetRefValue) { $targetRefValue } else {
            Get-OptionalMember (Get-OptionalMember $PullRequest 'base') 'ref'
        })
    $status = [string]$PullRequest.status
    return [ordered]@{
        schemaVersion = 1; pullRequestId = $PullRequestId
        sourceCommit = $sourceCommit.ToLowerInvariant()
        sourceRef = $sourceRef; targetRef = $targetRef
        active = $status -in @('active', 'open')
        draft = [bool](Get-OptionalMember $PullRequest 'isDraft')
        author = [string]$(if (Get-OptionalMember $PullRequest 'authorAlias') {
                Get-OptionalMember $PullRequest 'authorAlias'
            } elseif (Get-OptionalMember $PullRequest 'createdBy') {
                Get-OptionalMember (Get-OptionalMember $PullRequest 'createdBy') 'id'
            } else {
                Get-OptionalMember (Get-OptionalMember $PullRequest 'user') 'login'
            })
        title = [string]$PullRequest.title
    }
}

function Resolve-BrokerProviderSnapshot {
    param(
        [Parameter(Mandatory)][hashtable]$RoleDescriptor,
        [Parameter(Mandatory)][hashtable]$Request,
        [Parameter(Mandatory)][int]$PullRequestId,
        [switch]$DiscoverCurrent,
        [ValidateRange(1, 5)][int]$MaxAttempts = 2,
        [ValidateRange(5, 120)][int]$AttemptTimeoutSeconds = 15,
        [ValidateRange(5, 180)][int]$DeadlineSeconds = 32
    )
    $deadline = [DateTime]::UtcNow.AddSeconds($DeadlineSeconds)
    $lastFailure = ''
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $provider = $null
        try {
            $remainingSeconds = [Math]::Floor(($deadline - [DateTime]::UtcNow).TotalSeconds)
            if ($remainingSeconds -lt 5) {
                throw "[mcp-unavailable] ADO MCP PR resolution exhausted its ${DeadlineSeconds}s deadline."
            }
            $attemptTimeout = [Math]::Min($AttemptTimeoutSeconds, [int]$remainingSeconds)
            $attemptDeadline = [DateTime]::UtcNow.AddSeconds($attemptTimeout)
            if ($attemptDeadline -gt $deadline) { $attemptDeadline = $deadline }
            $provider = Open-BrokerProvider -RoleDescriptor $RoleDescriptor -TimeoutSeconds $attemptTimeout `
                -DeadlineUtc $attemptDeadline
            $identity = Resolve-AgentProviderRepositoryIdentity -Context $provider.Context
            if (-not $DiscoverCurrent -and [string]$Request.repositoryKey -cne [string]$identity.key) {
                throw '[repository-mismatch] Repository key does not match the provider.'
            }
            $pr = ConvertTo-BrokerPrSnapshot -PullRequest (Get-BrokerPullRequest $provider $PullRequestId) `
                -PullRequestId $PullRequestId
            return @{ Provider = $provider; Identity = $identity; PullRequest = $pr; Attempts = $attempt }
        }
        catch {
            $failureRecord = $_
            $lastFailure = $_.Exception.Message
            $cleanupFailure = ''
            if ($provider -and $provider.Session) {
                try { Close-AgentMcpSession -Session $provider.Session -Abort }
                catch { $cleanupFailure = $_.Exception.Message }
            }
            if (-not (Test-AgentRecoverableMcpTransportFailure -Message $lastFailure)) { throw $failureRecord }
            if ($cleanupFailure) {
                throw "[mcp-unavailable] ADO MCP session cleanup failed after attempt ${attempt}; no additional session was opened. Last failure: $lastFailure. Cleanup failure: $cleanupFailure"
            }
            if ($attempt -ge $MaxAttempts) {
                throw "[mcp-unavailable] ADO MCP did not resolve the PR data after $attempt attempts. Last failure: $lastFailure"
            }
            $retryDelayMilliseconds = if ($attempt -eq 1) { 250 } else { 1000 }
            if ([DateTime]::UtcNow.AddMilliseconds($retryDelayMilliseconds).AddSeconds(5) -ge $deadline) {
                throw "[mcp-unavailable] ADO MCP PR resolution exhausted its ${DeadlineSeconds}s deadline. Last failure: $lastFailure"
            }
            Start-Sleep -Milliseconds $retryDelayMilliseconds
        }
    }
}

function New-ConfigSnapshot {
    param([hashtable]$RoleDescriptor, [hashtable]$Provider, [string]$DraftId)
    $root = Join-Path (Join-Path $stateRoot 'manual-dispatch') $DraftId
    $configRoot = Join-Path (Join-Path $root 'runtime') 'config'
    New-Item -ItemType Directory -Path $configRoot -Force -ErrorAction Stop | Out-Null
    if (-not $IsWindows) {
        [IO.File]::SetUnixFileMode($root, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
        [IO.File]::SetUnixFileMode((Split-Path $configRoot -Parent), [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
        [IO.File]::SetUnixFileMode($configRoot, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
    }
    $snapshotPath = Join-Path $configRoot 'agent.config.snapshot.json'
    $snapshotBytes = [IO.File]::ReadAllBytes($Provider.ConfigPath)
    [IO.File]::WriteAllBytes($snapshotPath, $snapshotBytes)
    if ($IsWindows) {
        (Get-Item -LiteralPath $snapshotPath).IsReadOnly = $true
    }
    else {
        [IO.File]::SetUnixFileMode($snapshotPath, [IO.UnixFileMode]::UserRead)
        [IO.File]::SetUnixFileMode($configRoot, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserExecute)
    }
    return @{
        Root = $root; RuntimeRoot = (Split-Path $configRoot -Parent); SnapshotPath = $snapshotPath
        SnapshotLength = $snapshotBytes.Length
        SnapshotSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($snapshotBytes)).ToLowerInvariant()
    }
}

function Get-BrokerNarrowingEffect {
    # Shared provenance/partition builder reused by Get-BrokerCapabilityProfile (the live effective
    # profile) and Invoke-PreviewNarrowing (a hypothetical hop over the same live data) -- exactly
    # ONE place decides how a resolved override turns into {capabilities, mandatoryDenies,
    # provenance}, so a preview's "proposed" effect can never drift from what describe/profile/apply
    # would themselves compute for the identical override.
    param(
        [Parameter(Mandatory)][hashtable]$RoleDescriptor,
        [Parameter(Mandatory)][string[]]$AllowedManualCapabilities,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$AbsoluteDenies,
        [Parameter(Mandatory)][hashtable]$Override
    )
    $mandatoryDeniesBase = @($RoleDescriptor.mandatoryDenies | Sort-Object -Unique)
    $provenance = [ordered]@{}
    foreach ($name in @($AllowedManualCapabilities + $mandatoryDeniesBase + $AbsoluteDenies | Sort-Object -Unique)) {
        $provenance[$name] = 'operational-default'
    }
    $partition = Resolve-AgentCapabilityPolicyPartition -RoleDescriptor $RoleDescriptor `
        -PersistedNarrowing $Override.Settings -AbsoluteDenies $AbsoluteDenies
    if ([bool]$Override.KillSwitchActive) {
        # Emergency lever (PR3): every capability's provenance reads 'kill-switch', not
        # 'operational-default' -- the operator can see overrides exist but are being ignored,
        # distinct from a genuinely empty store.
        foreach ($name in @($provenance.Keys | Sort-Object)) { $provenance[$name] = 'kill-switch' }
    }
    else {
        foreach ($name in @($Override.Provenance.Keys)) { $provenance[$name] = $Override.Provenance[$name] }
    }
    return @{ capabilities = $partition.capabilities; mandatoryDenies = $partition.mandatoryDenies; provenance = $provenance }
}

function Get-BrokerCapabilityProfile {
    # Shared, side-effect-free profile builder for describe (capability-summary) and the read-only
    # profile operation (capability-profile): role/PR validation, provider reads, dynamic
    # constraints, and the capability ceiling. Never allocates a dispatchDraftId, config snapshot,
    # RuntimeRoot, or $drafts entry -- callers decide independently whether to allocate one
    # (Invoke-Describe only). On failure, closes the provider session itself before rethrowing;
    # on success, the caller owns closing Provider.Session once it is done with it.
    param([hashtable]$Request, [switch]$DiscoverCurrent)
    Remove-ExpiredDrafts
    $role = [string]$Request.role
    if ($Request.role -isnot [string]) { throw '[role-not-allowed] The requested manual role is invalid.' }
    # Reuse the private harness parser in module scope; never round/coerce raw JSON into an ID.
    $prNumber = & (Get-Module DevPilot.AgentHarness) {
        param($Value)
        ConvertTo-AgentSafeIntegralNumber $Value
    } $Request['pullRequestId']
    if ($null -eq $prNumber -or $prNumber -lt 1 -or $prNumber -gt [int]::MaxValue) {
        throw '[invalid-request] pullRequestId must be an integer in 1..2147483647.'
    }
    $prId = [int]$prNumber
    $roleDescriptor = Get-RoleDescriptor $role
    $provider = $null
    try {
        $resolvedProvider = Resolve-BrokerProviderSnapshot -RoleDescriptor $roleDescriptor -Request $Request `
            -PullRequestId $prId -DiscoverCurrent:$DiscoverCurrent
        $provider = $resolvedProvider.Provider
        $identity = $resolvedProvider.Identity
        $pr = $resolvedProvider.PullRequest
        $roleDescriptor['repositoryRoot'] = $provider.RepositoryRoot
        if (-not $pr.active -or $pr.draft) { throw '[pr-state-changed] Pull request is not active and ready.' }
        $constraints = @()
        if ($role -eq 'reviewer') {
            $durableContext = Get-AgentDurableStateContext -DurableStateRoot $durableRoot `
                -RepositoryIdentity $identity -Role reviewer
            $records = Get-AgentDurableRecordsSnapshot -Context $durableContext
            if (Test-AgentReviewerDeliveryPending -Records $records -PullRequestId $prId `
                    -SourceCommit $pr.sourceCommit) {
                $constraints += 'delivery-pending'
            }
        }
        $capabilities = @($roleDescriptor.capabilities | Sort-Object -Unique)
        $mandatoryDenies = @($roleDescriptor.mandatoryDenies | Sort-Object -Unique)
        $harnessRole = Get-AgentHarnessCapabilityDescriptor -Role $role
        # issue #114: the launch-wide terminal denies come from the trusted launcher's own broker
        # descriptor (validated by Assert-RoleCapabilityPolicy), never from the harness default --
        # the harness cannot know whether THIS launch was started operationally or preview-only.
        $absoluteDenies = @($roleDescriptor.absoluteDenies | Sort-Object -Unique)
        $allowedManualCapabilities = @($harnessRole.allowedManualCapabilities | Sort-Object -Unique)
        # issue #105 PR4: delegableAvailable reflects the checked-in delegation policy for THIS
        # role/repository -- never a wildcard, since the schema has no allow-any escape hatch. The
        # shipped policy ships with an empty allowlist for every role, so this is always @() until a
        # CODEOWNERS-approved policy change explicitly names a repository key (see
        # delegation.policy.v1.json). issue #105 PR4 requirement 3/9: an unavailable/unloadable
        # policy (missing file, real-checkout ACL failure, corrupt content) fails CLOSED for
        # delegation only -- delegableAvailable stays @() -- while this profile/describe RPC itself
        # keeps working normally; only the widening endpoints reject distinctly for that condition.
        $delegationPolicy = Get-AgentDelegationPolicyOrNull -ToolkitRoot $toolkitRoot
        $delegableAvailable = @()
        if ($delegationPolicy -and $absoluteDenies -cnotcontains $harnessRole.delegableDefaultOff -and
            (Test-AgentDelegationAllows -Policy $delegationPolicy -Role $role -Capability $harnessRole.delegableDefaultOff -RepositoryKey $identity.key)) {
            $delegableAvailable = @($harnessRole.delegableDefaultOff)
        }
        # PR2: narrow the operational-default ceiling by any persisted, outside-repository
        # capability override. Overrides can only ever remove an active capability, never add one
        # (Resolve-AgentCapabilityPolicyPartition). A resolution failure (corrupt/stale/expired/
        # oversized/unsafe-path override record) fails this whole describe/profile call closed
        # rather than silently falling back to the un-narrowed ceiling -- that fallback would be a
        # silent widening from the operator's own last-known-good intent.
        #
        # Holds the same capability-override lock every PR3 writer (Set-AgentCapabilityOverrideSetting,
        # Enable-/Disable-AgentCapabilityOverrideKillSwitch) takes before its atomic replace, so a
        # cooperating writer's delete/rename can never interleave with this
        # read. A file that still vanishes out from under us while the lock is held (Resolve-
        # AgentEffectiveCapabilitySettings surfaces this as the distinct [stable-read-unstable]
        # signal, never as ordinary "invalid"/corrupt content) is retried exactly once under the
        # SAME lock acquisition; if it still cannot be read, that same distinct, explicitly-
        # retryable failure is what this call fails closed with -- it is never reinterpreted as
        # "no override" (that would silently widen the effective ceiling) or as malformed content.
        $ceilingCapabilities = $capabilities
        $ceilingMandatoryDenies = $mandatoryDenies
        $capabilityLock = Enter-AgentCapabilityOverrideLock -RepositoryRoot $provider.RepositoryRoot -TimeoutMilliseconds 2000
        if (-not $capabilityLock.Acquired) { throw "[already-running] $($capabilityLock.Reason)" }
        try {
            $override = $null
            for ($resolveAttempt = 1; $resolveAttempt -le 2; $resolveAttempt++) {
                try {
                    $override = Resolve-AgentEffectiveCapabilitySettings -RepositoryIdentity $identity `
                        -RepositoryRoot $provider.RepositoryRoot -PullRequestId $prId -CurrentSourceCommit $pr.sourceCommit
                    break
                }
                catch {
                    if ($resolveAttempt -ge 2 -or $_.Exception.Message -notmatch '^\[stable-read-unstable\]') { throw }
                }
            }
        }
        finally {
            Exit-AgentLock $capabilityLock.Stream
        }
        $effect = Get-BrokerNarrowingEffect -RoleDescriptor $roleDescriptor -AllowedManualCapabilities $allowedManualCapabilities `
            -AbsoluteDenies $absoluteDenies -Override $override
        $capabilities = $effect.capabilities
        $mandatoryDenies = $effect.mandatoryDenies
        $provenance = $effect.provenance
    }
    catch {
        if ($provider -and $provider.Session) { Close-AgentMcpSession $provider.Session }
        throw
    }
    return @{
        Role = $role; RoleDescriptor = $roleDescriptor; Provider = $provider; PullRequestId = $prId
        Identity = $identity; Pr = $pr; Constraints = $constraints
        Capabilities = $capabilities; MandatoryDenies = $mandatoryDenies
        CeilingCapabilities = $ceilingCapabilities; CeilingMandatoryDenies = $ceilingMandatoryDenies
        AbsoluteDenies = $absoluteDenies; AllowedManualCapabilities = $allowedManualCapabilities
        DelegableAvailable = $delegableAvailable; Provenance = $provenance
        Override = $override
    }
}

function Invoke-Describe {
    param([hashtable]$Request, [switch]$PassThru)
    $profile = Get-BrokerCapabilityProfile $Request
    $role = $profile.Role
    $roleDescriptor = $profile.RoleDescriptor
    $provider = $profile.Provider
    try {
        $draftId = [Guid]::NewGuid().ToString('D')
        $snapshot = New-ConfigSnapshot $roleDescriptor $provider $draftId
        # Verification time is observation metadata, not a policy change on every fresh read.
        $policyIdentity = @{}
        foreach ($name in $profile.Identity.Keys) {
            if ($name -cne 'verifiedAtUtc') { $policyIdentity[$name] = $profile.Identity[$name] }
        }
        $policy = [ordered]@{
            schemaVersion = 1; repositoryIdentity = $policyIdentity; role = $role
            capabilities = $profile.Capabilities; mandatoryDenies = $profile.MandatoryDenies
            ceilingCapabilities = $profile.CeilingCapabilities; ceilingMandatoryDenies = $profile.CeilingMandatoryDenies
            configSnapshotSha256 = $snapshot.SnapshotSha256
        }
        $policyDigest = Get-AgentCanonicalDigest $policy
        $prFingerprint = Get-AgentCanonicalDigest ([ordered]@{
                schemaVersion = 1; repositoryKey = $profile.Identity.key; pullRequestId = $profile.PullRequestId
                sourceCommit = $profile.Pr.sourceCommit; sourceRef = $profile.Pr.sourceRef; targetRef = $profile.Pr.targetRef
                active = $profile.Pr.active; draft = $profile.Pr.draft; author = $profile.Pr.author
            })
        $drafts[$draftId] = @{
            CreatedAt = [DateTime]::UtcNow; Consumed = $false; Role = $role; PullRequestId = $profile.PullRequestId
            RepositoryIdentity = $profile.Identity; PrSnapshot = $profile.Pr; Policy = $policy
            PolicyDigest = $policyDigest; PrFingerprint = $prFingerprint
            Snapshot = $snapshot; RoleDescriptor = $roleDescriptor
            PromptGuard = $null; Guardian = $null; GuardianToken = $null
            # issue #105 PR4: no widening requested yet. Widening is set only by describe-widening
            # and cleared back to $null by cancel-widening/Invoke-TerminalDraftFailure-style resets;
            # WideningGeneration increments on every widening state transition so cancel-widening can
            # detect and reject a stale request bound to an already-superseded widening attempt.
            Widening = $null; WideningGeneration = 0
            SchedulingBinding = Get-AgentCanonicalDigest @{
                overrides = $profile.Override.FileFingerprints; absoluteDenies = $profile.AbsoluteDenies
                constraints = $profile.Constraints; worktree = (Get-AgentWorktreeIdentity $provider.RepositoryRoot)
            }
        }
        $summary = @{
            schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'capability-summary'
            dispatchDraftId = $draftId; role = $role; repositoryIdentity = $profile.Identity; prSnapshot = $profile.Pr
            capabilityPolicyDigest = $policyDigest; prStateFingerprint = $prFingerprint
            capabilities = $profile.Capabilities; mandatoryDenies = $profile.MandatoryDenies; dynamicConstraints = $profile.Constraints
            absoluteDenies = $profile.AbsoluteDenies; allowedManualCapabilities = $profile.AllowedManualCapabilities
            delegableAvailable = $profile.DelegableAvailable; provenance = $profile.Provenance
            killSwitchActive = [bool]$profile.Override.KillSwitchActive
            killSwitchExpiresAtUtc = $profile.Override.KillSwitchExpiresAtUtc
        }
        if ($launcherControl) { $summary.scheduling = @{ version = 1; scope = 'current-launcher' } }
        if ($PassThru) { return $summary }
        Write-DispatchProtocolMessage $summary
    }
    finally { if ($provider.Session) { Close-AgentMcpSession $provider.Session } }
}

function Invoke-Profile {
    # Read-only effective-capability-profile inspection (PR1): the Settings TUI's dedicated broker
    # RPC. Shares Get-BrokerCapabilityProfile with Invoke-Describe for the common role/repository/PR
    # reads and capability ceiling, but never allocates a dispatchDraftId, config snapshot,
    # RuntimeRoot, or $drafts entry -- repeated or overlapping calls (refresh, close/reopen) leave
    # no broker-side residue. Omits dispatchDraftId/capabilityPolicyDigest/prStateFingerprint
    # entirely: none is meaningful without a config snapshot to bind it to.
    param([hashtable]$Request, [switch]$DiscoverCurrent)
    $profile = Get-BrokerCapabilityProfile $Request -DiscoverCurrent:$DiscoverCurrent
    $provider = $profile.Provider
    try {
        $response = @{
            schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'capability-profile'
            role = $profile.Role; repositoryIdentity = $profile.Identity; prSnapshot = $profile.Pr
            capabilities = $profile.Capabilities; mandatoryDenies = $profile.MandatoryDenies; dynamicConstraints = $profile.Constraints
            absoluteDenies = $profile.AbsoluteDenies; allowedManualCapabilities = $profile.AllowedManualCapabilities
            delegableAvailable = $profile.DelegableAvailable; provenance = $profile.Provenance
            killSwitchActive = [bool]$profile.Override.KillSwitchActive
            killSwitchExpiresAtUtc = $profile.Override.KillSwitchExpiresAtUtc
        }
        if ($launcherControl) { $response.scheduling = @{ version = 1; scope = 'current-launcher' } }
        Write-DispatchProtocolMessage $response
    }
    finally { if ($provider.Session) { Close-AgentMcpSession $provider.Session } }
}

function Invoke-ProfileCurrent {
    param([hashtable]$Request)
    # Discovery grants no caller authority over repository/config/path selection. Only this
    # read-only endpoint may omit the repository key; all later operations remain key-bound.
    foreach ($field in $Request.Keys) {
        if ($field -cnotin @('schemaVersion', 'requestId', 'operation', 'pullRequestId', 'role')) {
            throw '[invalid-request] profile-current accepts only a PR ID and role.'
        }
    }
    Invoke-Profile $Request -DiscoverCurrent
}

function Invoke-PreviewNarrowing {
    # PR3: non-mutating preview/diff for a single hypothetical scope-file edit. Never writes
    # anything, never creates a dispatch draft/snapshot. Returns the CURRENT effective profile and
    # the PROPOSED effective profile if the requested {scope, capability, action} were applied,
    # resolved back-to-back under ONE capability-override lock acquisition (issue #105 PR3 review:
    # current/proposed/storeFingerprint must all come from the identical locked snapshot, never
    # from two separate lock acquisitions a concurrent writer could interleave between), and a
    # short-lived, single-use previewToken binding this exact mutation to the exact repository/
    # worktree/PR-fingerprint/role/store-fingerprint apply-narrowing must re-verify before it is
    # allowed to write.
    param([hashtable]$Request)
    $scope = [string]$Request.scope
    if ($scope -cnotin @('machine', 'user', 'repo-worktree', 'pr')) { throw '[narrowing-invalid] scope is not a recognized value.' }
    $action = [string]$Request.action
    if ($action -cnotin @('off', 'inherit')) { throw '[narrowing-invalid] action is not a recognized value.' }
    $capability = [string]$Request.capability
    if ($capability -cnotmatch '^[A-Za-z][A-Za-z0-9]*$') { throw '[narrowing-invalid] capability is not a recognized value.' }
    $profile = Get-BrokerCapabilityProfile $Request
    $provider = $profile.Provider
    try {
        if ($capability -cnotin @($profile.AllowedManualCapabilities)) {
            throw "[narrowing-invalid] capability is not a recognized manually-selectable capability for role '$($profile.Role)'."
        }
        $worktreeId = Get-AgentWorktreeIdentity -RepositoryRoot $provider.RepositoryRoot
        $hypothetical = @{ Scope = $scope; Capability = $capability; Action = $action }
        $capabilityLock = Enter-AgentCapabilityOverrideLock -RepositoryRoot $provider.RepositoryRoot -TimeoutMilliseconds 2000
        if (-not $capabilityLock.Acquired) { throw "[already-running] $($capabilityLock.Reason)" }
        try {
            for ($resolveAttempt = 1; $resolveAttempt -le 2; $resolveAttempt++) {
                try {
                    # Single locked snapshot: current and proposed are resolved back-to-back inside
                    # the SAME lock acquisition, so neither can ever observe a different underlying
                    # file state than the other -- and storeFingerprint below is derived from this
                    # identical currentOverride read, never from a separate, earlier acquisition.
                    $currentOverride = Resolve-AgentEffectiveCapabilitySettings -RepositoryIdentity $profile.Identity `
                        -RepositoryRoot $provider.RepositoryRoot -PullRequestId $profile.PullRequestId -CurrentSourceCommit $profile.Pr.sourceCommit
                    $proposedOverride = Resolve-AgentEffectiveCapabilitySettings -RepositoryIdentity $profile.Identity `
                        -RepositoryRoot $provider.RepositoryRoot -PullRequestId $profile.PullRequestId `
                        -CurrentSourceCommit $profile.Pr.sourceCommit -HypotheticalOverride $hypothetical
                    break
                }
                catch {
                    if ($resolveAttempt -ge 2 -or $_.Exception.Message -notmatch '^\[stable-read-unstable\]') { throw }
                }
            }
        }
        finally {
            Exit-AgentLock $capabilityLock.Stream
        }
        if ([bool]$currentOverride.KillSwitchActive) {
            # Fail-closed (issue #105 PR3 review): the kill switch makes every persisted override
            # inert, so a preview computed while it is active would show a "proposed" effect that
            # could never actually take hold -- and, worse, a subsequent apply would still be free
            # to WRITE a hidden override that only takes effect once the kill switch is later
            # disabled. Reject outright; the UI never even opens the editor in this state (see
            # tryOpenNarrowingEditor), so reaching here means the kill switch was toggled on
            # concurrently after the editor was already open.
            throw '[narrowing-kill-switch-active] Editing is unavailable while the kill switch is active.'
        }
        $currentEffect = Get-BrokerNarrowingEffect -RoleDescriptor $profile.RoleDescriptor `
            -AllowedManualCapabilities $profile.AllowedManualCapabilities -AbsoluteDenies $profile.AbsoluteDenies `
            -Override $currentOverride
        $proposedEffect = Get-BrokerNarrowingEffect -RoleDescriptor $profile.RoleDescriptor `
            -AllowedManualCapabilities $profile.AllowedManualCapabilities -AbsoluteDenies $profile.AbsoluteDenies `
            -Override $proposedOverride
        $storeFingerprint = Get-AgentCanonicalDigest -InputObject $currentOverride.FileFingerprints
        # Full PR-state binding (issue #105 PR3 review): a digest of every PR field apply-narrowing
        # re-derives and re-checks at the mutation boundary, not just sourceCommit -- see
        # Invoke-ApplyNarrowing's prFingerprint recheck.
        $prFingerprint = Get-AgentCanonicalDigest ([ordered]@{
                schemaVersion = 1; repositoryKey = $profile.Identity.key; pullRequestId = $profile.PullRequestId
                sourceCommit = $profile.Pr.sourceCommit; sourceRef = $profile.Pr.sourceRef; targetRef = $profile.Pr.targetRef
                active = $profile.Pr.active; draft = $profile.Pr.draft; author = $profile.Pr.author
            })
        $token = [Guid]::NewGuid().ToString('D')
        $expiresAtUtc = [DateTime]::UtcNow.AddSeconds($NarrowingPreviewTtlSeconds)
        $narrowingPreviews[$token] = @{
            ExpiresAtUtc = $expiresAtUtc; RepositoryKey = $profile.Identity.key; WorktreeId = $worktreeId
            PullRequestId = $profile.PullRequestId; PrFingerprint = $prFingerprint
            Role = $profile.Role; Scope = $scope; Capability = $capability; Action = $action
            StoreFingerprint = $storeFingerprint
        }
        $currentJson = ConvertTo-AgentCanonicalJson ([ordered]@{
                capabilities = $currentEffect.capabilities; mandatoryDenies = $currentEffect.mandatoryDenies; provenance = $currentEffect.provenance
            })
        $proposedJson = ConvertTo-AgentCanonicalJson ([ordered]@{
                capabilities = $proposedEffect.capabilities; mandatoryDenies = $proposedEffect.mandatoryDenies
                provenance = $proposedEffect.provenance
            })
        Write-DispatchProtocolMessage @{
            schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'narrowing-preview'
            state = 'previewed'; role = $profile.Role; repositoryIdentity = $profile.Identity; prSnapshot = $profile.Pr
            scope = $scope; capability = $capability; action = $action
            previewToken = $token; storeFingerprint = $storeFingerprint; expiresAtUtc = $expiresAtUtc.ToString('o')
            killSwitchActive = [bool]$currentOverride.KillSwitchActive; changed = ($currentJson -cne $proposedJson)
            current = @{ capabilities = $currentEffect.capabilities; mandatoryDenies = $currentEffect.mandatoryDenies; provenance = $currentEffect.provenance }
            proposed = @{
                capabilities = $proposedEffect.capabilities; mandatoryDenies = $proposedEffect.mandatoryDenies
                provenance = $proposedEffect.provenance
            }
        }
    }
    finally { if ($provider.Session) { Close-AgentMcpSession $provider.Session } }
}

function Invoke-ApplyNarrowing {
    # PR3: the only mutating operation the dashboard can drive. Requires an exact, still-valid
    # previewToken -- role/scope/capability/action/storeFingerprint must match the bound preview
    # exactly, the token must not have expired, and the live store fingerprint re-derived HERE,
    # under the same exclusive lock the write itself uses, must still match what was bound at
    # preview time. Any mismatch fails closed with a code that requires a fresh preview; the token
    # is consumed (removed) the instant a write succeeds, so it can never be replayed.
    param([hashtable]$Request)
    $token = [string]$Request.previewToken
    if ($token -cnotmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' -or -not $narrowingPreviews.ContainsKey($token)) {
        throw '[narrowing-stale] Preview token is unknown, already consumed, or malformed; re-preview and try again.'
    }
    $bound = $narrowingPreviews[$token]
    if ([DateTime]::UtcNow -ge $bound.ExpiresAtUtc) {
        $narrowingPreviews.Remove($token)
        throw '[narrowing-expired] Preview has expired; re-preview and try again.'
    }
    $role = [string]$Request.role
    $scope = [string]$Request.scope
    $capability = [string]$Request.capability
    $action = [string]$Request.action
    $storeFingerprint = [string]$Request.storeFingerprint
    if ($role -cnotin @('reviewer', 'review-handler') -or $scope -cnotin @('machine', 'user', 'repo-worktree', 'pr') -or
        $action -cnotin @('off', 'inherit') -or $capability -cnotmatch '^[A-Za-z][A-Za-z0-9]*$') {
        throw '[narrowing-invalid] role, scope, capability, or action is not a recognized value.'
    }
    if ($role -cne $bound.Role -or $scope -cne $bound.Scope -or $capability -cne $bound.Capability -or
        $action -cne $bound.Action -or $storeFingerprint -cne $bound.StoreFingerprint) {
        throw '[narrowing-stale] Apply request does not match the previewed mutation; re-preview and try again.'
    }
    $roleDescriptor = Get-RoleDescriptor $role
    $provider = Open-BrokerProvider $roleDescriptor
    try {
        $roleDescriptor['repositoryRoot'] = $provider.RepositoryRoot
        $identity = Resolve-AgentProviderRepositoryIdentity -Context $provider.Context
        if ([string]$Request.repositoryKey -cne [string]$identity.key -or $identity.key -cne $bound.RepositoryKey) {
            throw '[repository-mismatch] Repository identity changed since the preview.'
        }
        $worktreeId = Get-AgentWorktreeIdentity -RepositoryRoot $provider.RepositoryRoot
        if ($worktreeId -cne $bound.WorktreeId) { throw '[narrowing-stale] Worktree changed since the preview; re-preview and try again.' }
        $prId = [int]$Request.pullRequestId
        if ($prId -ne $bound.PullRequestId) { throw '[narrowing-stale] Pull request changed since the preview; re-preview and try again.' }
        $pr = ConvertTo-BrokerPrSnapshot -PullRequest (Get-BrokerPullRequest $provider $prId) -PullRequestId $prId
        # Full PR-state revalidation at the mutation boundary (issue #105 PR3 review): re-checking
        # active/non-draft here, not just at preview time, is required -- Get-BrokerCapabilityProfile's
        # own [pr-state-changed] guard only ever ran against the PREVIEW-time read. A PR that was
        # merged, closed, or converted to draft between preview and apply must still be rejected here.
        if (-not $pr.active -or $pr.draft) { throw '[pr-state-changed] Pull request is not active and ready.' }
        # Compares the FULL PR fingerprint (sourceCommit, sourceRef, targetRef, active, draft,
        # author), not just sourceCommit, against the identical digest Invoke-PreviewNarrowing bound
        # -- a retarget or author change with an unchanged sourceCommit must still be caught.
        $prFingerprint = Get-AgentCanonicalDigest ([ordered]@{
                schemaVersion = 1; repositoryKey = $identity.key; pullRequestId = $prId
                sourceCommit = $pr.sourceCommit; sourceRef = $pr.sourceRef; targetRef = $pr.targetRef
                active = $pr.active; draft = $pr.draft; author = $pr.author
            })
        if ($prFingerprint -cne $bound.PrFingerprint) { throw '[narrowing-stale] Pull request changed since the preview; re-preview and try again.' }
        $harnessRole = Get-AgentHarnessCapabilityDescriptor -Role $role
        if ($capability -cnotin @($harnessRole.allowedManualCapabilities)) {
            throw "[narrowing-invalid] capability is not a recognized manually-selectable capability for role '$role'."
        }
        $allAllowedCapabilities = [Collections.Generic.List[string]]::new()
        foreach ($knownRole in @('reviewer', 'review-handler')) {
            foreach ($name in @((Get-AgentHarnessCapabilityDescriptor -Role $knownRole).allowedManualCapabilities)) {
                if (-not $allAllowedCapabilities.Contains($name)) { [void]$allAllowedCapabilities.Add($name) }
            }
        }
        $capabilityLock = Enter-AgentCapabilityOverrideLock -RepositoryRoot $provider.RepositoryRoot -TimeoutMilliseconds 2000
        if (-not $capabilityLock.Acquired) { throw "[already-running] $($capabilityLock.Reason)" }
        try {
            $liveOverride = Resolve-AgentEffectiveCapabilitySettings -RepositoryIdentity $identity -RepositoryRoot $provider.RepositoryRoot `
                -PullRequestId $prId -CurrentSourceCommit $pr.sourceCommit
            if ([bool]$liveOverride.KillSwitchActive) {
                # Fail-closed (issue #105 PR3 review): mirrors Invoke-PreviewNarrowing's own check.
                # In practice a kill switch flipped on since the preview already changes
                # FileFingerprints (see below) and would be caught as [narrowing-stale] anyway, but
                # this gives the dashboard the precise, actionable rejection code instead of a
                # generic staleness message.
                throw '[narrowing-kill-switch-active] Editing is unavailable while the kill switch is active.'
            }
            $liveFingerprint = Get-AgentCanonicalDigest -InputObject $liveOverride.FileFingerprints
            if ($liveFingerprint -cne $storeFingerprint) {
                throw '[narrowing-stale] The capability-override store changed since the preview; re-preview and try again.'
            }
            Set-AgentCapabilityOverrideSetting -RepositoryIdentity $identity -RepositoryRoot $provider.RepositoryRoot `
                -PullRequestId $prId -CurrentSourceCommit $pr.sourceCommit -Scope $scope -Capability $capability `
                -Action $action -AllowedCapabilities @($allAllowedCapabilities.ToArray())
        }
        finally {
            Exit-AgentLock $capabilityLock.Stream
        }
        $narrowingPreviews.Remove($token)
        Write-DispatchProtocolMessage @{
            schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'narrowing-applied'
            state = 'applied'; role = $role; scope = $scope; capability = $capability; action = $action
            previewToken = $token
        }
    }
    finally { if ($provider.Session) { Close-AgentMcpSession $provider.Session } }
}

function Invoke-SetKillSwitch {
    # PR3 emergency operational lever. Requires only role + repositoryKey (no PR/draft binding --
    # the kill switch is a machine-wide baseline, not scoped to any one pull request). Toggling
    # takes effect for the NEXT profile()/describe()/dispatch() resolution only; it can never affect
    # an already-running child, which never re-reads persisted settings after its own startup.
    param([hashtable]$Request)
    $enabledValue = Get-OptionalMember $Request 'enabled'
    if ($enabledValue -isnot [bool]) { throw '[narrowing-invalid] enabled must be a boolean.' }
    $role = [string]$Request.role
    # Exact-case role validation (issue #105 PR3 review): Get-RoleDescriptor's own lookup goes
    # through a case-insensitive PowerShell -in check and hashtable key lookup, unlike every other
    # per-request field in this protocol. Invoke-ApplyNarrowing has its own independent, explicit
    # -cnotin check as a second layer; this endpoint had none, so it is validated here explicitly,
    # before ever calling Get-RoleDescriptor.
    if ($role -cnotin @('reviewer', 'review-handler')) { throw '[narrowing-invalid] role is not a recognized value.' }
    $roleDescriptor = Get-RoleDescriptor $role
    $provider = Open-BrokerProvider $roleDescriptor
    try {
        $roleDescriptor['repositoryRoot'] = $provider.RepositoryRoot
        $identity = Resolve-AgentProviderRepositoryIdentity -Context $provider.Context
        if ([string]$Request.repositoryKey -cne [string]$identity.key) { throw '[repository-mismatch] Repository key does not match the provider.' }
        $capabilityLock = Enter-AgentCapabilityOverrideLock -RepositoryRoot $provider.RepositoryRoot -TimeoutMilliseconds 2000
        if (-not $capabilityLock.Acquired) { throw "[already-running] $($capabilityLock.Reason)" }
        $state = $null
        try {
            if ($enabledValue) { [void](Enable-AgentCapabilityOverrideKillSwitch -RepositoryRoot $provider.RepositoryRoot) }
            else { Disable-AgentCapabilityOverrideKillSwitch -RepositoryRoot $provider.RepositoryRoot }
            # Read back the ACTUAL sentinel state under the SAME lock acquisition (issue #105 PR3
            # completion) -- never a second, separately-locked read, and never the request's own
            # `enabled` value -- so the response can never acknowledge a transition that did not
            # really happen, even if another process were racing for the lock immediately after
            # release. Enable-/Disable- either succeed (leaving the state consistent with the
            # requested transition) or throw (e.g. a malformed pre-existing sentinel), so this read
            # is the one place that turns "the write call didn't throw" into a verified fact.
            $state = Get-AgentCapabilityOverrideKillSwitchState -RepositoryRoot $provider.RepositoryRoot
        }
        finally {
            Exit-AgentLock $capabilityLock.Stream
        }
        if ($state.Active -ne $enabledValue) {
            throw "[kill-switch-transition-failed] Requested enabled=$enabledValue but the kill switch is actually $([bool]$state.Active)."
        }
        Write-DispatchProtocolMessage @{
            schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'kill-switch-applied'
            role = $role; enabled = [bool]$state.Active; killSwitchExpiresAtUtc = $state.ExpiresAtUtc
        }
    }
    finally { if ($provider.Session) { Close-AgentMcpSession $provider.Session } }
}

# ---------------------------------------------------------------------------
# issue #105 PR4: interactive-only, draft-bound capability widening protocol. Delegation
# eligibility is decided ENTIRELY by the checked-in delegation.policy.v1.json (shipped empty --
# safe default, no grant possible until a CODEOWNERS-approved policy change populates it) and the
# role's own single delegableDefaultOff capability; nothing here ever widens beyond that one name.
# No provider/network round trip: identity/PR are already provider-verified and bound on the draft
# from describe() time, so these four operations only ever touch the local delegation-policy file
# and the local capability-override store (both already bounded, small, synchronous reads
# elsewhere in this broker) -- keeping the interactive confirmation loop responsive.
# ---------------------------------------------------------------------------

function Get-DraftWideningCandidate {
    <#
        Resolves the draft's CURRENT (no grant) and WIDENED (Capability granted) capability
        partitions from a single fresh, lock-held read of the capability-override store -- current
        and widened can never observe different underlying file state than each other, exactly like
        Invoke-PreviewNarrowing's own current/proposed pairing.
    #>
    param([Parameter(Mandatory)][hashtable]$Draft, [Parameter(Mandatory)][string]$Capability)
    $capabilityLock = Enter-AgentCapabilityOverrideLock -RepositoryRoot $Draft.RoleDescriptor.repositoryRoot -TimeoutMilliseconds 2000
    if (-not $capabilityLock.Acquired) { throw "[already-running] $($capabilityLock.Reason)" }
    try {
        $override = $null
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            try {
                $override = Resolve-AgentEffectiveCapabilitySettings -RepositoryIdentity $Draft.RepositoryIdentity `
                    -RepositoryRoot $Draft.RoleDescriptor.repositoryRoot -PullRequestId $Draft.PullRequestId `
                    -CurrentSourceCommit $Draft.PrSnapshot.sourceCommit
                break
            }
            catch {
                if ($attempt -ge 2 -or $_.Exception.Message -notmatch '^\[stable-read-unstable\]') { throw }
            }
        }
    }
    finally { Exit-AgentLock $capabilityLock.Stream }
    if ([bool]$override.KillSwitchActive) {
        throw '[narrowing-kill-switch-active] Widening is unavailable while the kill switch is active.'
    }
    # issue #114: the launch's terminal absolute denies are applied to BOTH partitions. A grant that
    # names an absolutely denied capability fails closed inside the primitive itself, so a preview
    # launch can never mint, preview, or dispatch a widened ceiling.
    $absoluteDenies = @($Draft.RoleDescriptor.absoluteDenies)
    $current = Resolve-AgentCapabilityPolicyPartition -RoleDescriptor $Draft.RoleDescriptor `
        -PersistedNarrowing $override.Settings -AbsoluteDenies $absoluteDenies
    $widened = Resolve-AgentCapabilityPolicyPartition -RoleDescriptor $Draft.RoleDescriptor `
        -PersistedNarrowing $override.Settings -AbsoluteDenies $absoluteDenies -GrantCapability $Capability
    return @{ Override = $override; Current = $current; Widened = $widened }
}

function Assert-AgentWideningRequestBinding {
    param([Parameter(Mandatory)][hashtable]$Request, [Parameter(Mandatory)][hashtable]$Draft)
    if ($Draft.Consumed) { throw '[invalid-request] dispatchDraftId has already been consumed.' }
    if (([DateTime]::UtcNow - $Draft.CreatedAt).TotalSeconds -gt $DraftLifetimeSeconds) { throw '[invalid-request] dispatchDraftId has expired.' }
    if ([string]$Request.role -cne $Draft.Role -or [int]$Request.pullRequestId -ne $Draft.PullRequestId -or
        [string]$Request.repositoryKey -cne $Draft.RepositoryIdentity.key) {
        throw '[invalid-request] Widening request binding does not match its draft.'
    }
}

function Resolve-DraftWideningDraft {
    param([hashtable]$Request)
    $draftId = [string](Get-OptionalMember $Request 'dispatchDraftId')
    $parsed = [Guid]::Empty
    if (-not [Guid]::TryParseExact($draftId, 'D', [ref]$parsed) -or -not $drafts.ContainsKey($draftId)) {
        throw '[invalid-request] dispatchDraftId is unknown or malformed.'
    }
    return @{ DraftId = $draftId; Draft = $drafts[$draftId] }
}

function Add-AgentConsumedWideningChallenge {
    <#
        Per-draft bounded consumed-challenge ring, max 8 (issue #105 PR4 requirement 4): rejects an
        exact replay of any challenge this draft's widening flow has ever issued and consumed, not
        merely one matching the CURRENT stage name -- a restarted flow (a fresh describe-widening
        call) issues a new challenge at the same stage name, and an old, already-consumed challenge
        for an earlier attempt must still never be replayable.
    #>
    param([Parameter(Mandatory)][hashtable]$Widening, [Parameter(Mandatory)][string]$Challenge)
    if ($Widening.ConsumedChallenges.Contains($Challenge)) { throw '[widening-replay] Challenge has already been consumed.' }
    $Widening.ConsumedChallenges.Add($Challenge)
    while ($Widening.ConsumedChallenges.Count -gt 8) { $Widening.ConsumedChallenges.RemoveAt(0) }
}

function Assert-AgentInteractiveWideningAvailable {
    <#
        issue #105 final headless-broker bypass fix: gates every interactive-widening RPC
        (describe-widening/confirm-widening-preview/confirm-widening-mint/cancel-widening) and,
        separately, dispatch of an already-minted grant (see Invoke-Dispatch). $interactiveWideningAvailable
        is computed exactly once, at broker startup, by Test-AgentDashboardLaunchProvenance -- it
        never changes for the life of this broker process. Placed FIRST in every gated operation,
        before any other request validation, so a direct-pwsh caller is rejected identically
        regardless of whether the rest of their request would otherwise have been valid.
    #>
    if (-not $interactiveWideningAvailable) {
        throw '[widening-interactive-required] Interactive widening requires a broker process launched by the trusted Dashboard.'
    }
}

function Invoke-DescribeWidening {
    param([hashtable]$Request)
    Assert-AgentInteractiveWideningAvailable
    $resolved = Resolve-DraftWideningDraft $Request
    $draftId = $resolved.DraftId; $draft = $resolved.Draft
    Assert-AgentWideningRequestBinding -Request $Request -Draft $draft
    # issue #105 PR4 requirement 4: once a grant is minted, describe-widening must never silently
    # clobber it with a fresh (unminted) widening-preview stage -- that would discard a live grant
    # an operator might still intend to dispatch. Require an explicit cancel-widening first.
    if ($draft.Widening -and $draft.Widening.Stage -ceq 'minted') {
        throw '[widening-invalid] A widening grant is already minted for this draft; dispatch it or cancel-widening before describing a different widening.'
    }
    $capability = [string]$Request.capability
    $harnessRole = Get-AgentHarnessCapabilityDescriptor -Role $draft.Role
    if ($capability -cnotmatch '^[A-Za-z][A-Za-z0-9]*$' -or $capability -cne $harnessRole.delegableDefaultOff) {
        throw "[widening-invalid] capability is not the recognized delegable capability for role '$($draft.Role)'."
    }
    # issue #114: rejected before the delegation policy is even consulted -- a preview-only launch's
    # absolute denies are terminal and non-delegable, so no policy, grant, or confirmation sequence
    # can reach past them.
    if (@($draft.RoleDescriptor.absoluteDenies) -ccontains $capability) {
        throw '[widening-invalid] capability is absolutely denied for this launch and can never be widened.'
    }
    $delegationPolicy = Get-AgentDelegationPolicyOrThrow -ToolkitRoot $toolkitRoot
    if (-not (Test-AgentDelegationAllows -Policy $delegationPolicy -Role $draft.Role -Capability $capability -RepositoryKey $draft.RepositoryIdentity.key)) {
        throw '[delegation-not-allowed] The checked-in delegation policy does not permit this capability for this repository.'
    }
    $candidate = Get-DraftWideningCandidate -Draft $draft -Capability $capability
    $diff = Resolve-AgentWideningEffectiveDiff -Current $candidate.Current -Widened $candidate.Widened -Role $draft.Role -GrantCapability $capability
    $challenge = New-AgentWideningChallenge
    $expiresAtUtc = [DateTime]::UtcNow.AddSeconds($WideningChallengeTtlSeconds)
    $draft.Widening = @{
        Capability = $capability; Stage = 'widening-preview'; Challenge = $challenge; ExpiresAtUtc = $expiresAtUtc
        ConsumedChallenges = [Collections.Generic.List[string]]::new()
        DelegationPolicyPathHash = $delegationPolicy.PathHash; DelegationPolicyContentSha256 = $delegationPolicy.ContentSha256
        GrantNonce = $null; MintedAtUtc = $null; GrantExpiresAtUtc = $null
    }
    $draft.WideningGeneration++
    Write-DispatchProtocolMessage @{
        schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'widening-preview'
        state = 'previewed'; dispatchDraftId = $draftId; capability = $capability; challenge = $challenge
        effectiveDiff = $diff; expiresAtUtc = $expiresAtUtc.ToString('o'); generation = $draft.WideningGeneration
    }
}

function Invoke-ConfirmWideningPreview {
    param([hashtable]$Request)
    Assert-AgentInteractiveWideningAvailable
    $resolved = Resolve-DraftWideningDraft $Request
    $draftId = $resolved.DraftId; $draft = $resolved.Draft
    Assert-AgentWideningRequestBinding -Request $Request -Draft $draft
    $capability = [string]$Request.capability
    $challenge = [string]$Request.challenge
    $w = $draft.Widening
    if (-not $w -or $w.Stage -cne 'widening-preview' -or $w.Capability -cne $capability) {
        throw '[widening-invalid] No widening preview is pending for this capability.'
    }
    if ([DateTime]::UtcNow -ge $w.ExpiresAtUtc) { throw '[widening-expired] Widening preview challenge has expired.' }
    if (-not (Test-AgentWideningChallengeShape -Challenge $challenge) -or $challenge -cne $w.Challenge) {
        throw '[widening-invalid] Challenge does not match the pending widening preview.'
    }
    Add-AgentConsumedWideningChallenge -Widening $w -Challenge $challenge
    $delegationPolicy = Get-AgentDelegationPolicyOrThrow -ToolkitRoot $toolkitRoot
    if ($delegationPolicy.PathHash -cne $w.DelegationPolicyPathHash -or $delegationPolicy.ContentSha256 -cne $w.DelegationPolicyContentSha256 -or
        -not (Test-AgentDelegationAllows -Policy $delegationPolicy -Role $draft.Role -Capability $capability -RepositoryKey $draft.RepositoryIdentity.key)) {
        $draft.Widening = $null; $draft.WideningGeneration++
        throw '[delegation-not-allowed] The checked-in delegation policy changed and no longer permits this capability.'
    }
    $candidate = Get-DraftWideningCandidate -Draft $draft -Capability $capability
    $diff = Resolve-AgentWideningEffectiveDiff -Current $candidate.Current -Widened $candidate.Widened -Role $draft.Role -GrantCapability $capability
    $newChallenge = New-AgentWideningChallenge
    $expiresAtUtc = [DateTime]::UtcNow.AddSeconds($WideningChallengeTtlSeconds)
    $w.Stage = 'widening-summary'; $w.Challenge = $newChallenge; $w.ExpiresAtUtc = $expiresAtUtc
    $draft.WideningGeneration++
    Write-DispatchProtocolMessage @{
        schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'widening-summary'
        state = 'awaiting-final-confirmation'; dispatchDraftId = $draftId; capability = $capability; challenge = $newChallenge
        effectiveDiff = $diff; expiresAtUtc = $expiresAtUtc.ToString('o'); generation = $draft.WideningGeneration
    }
}

function Invoke-ConfirmWideningMint {
    param([hashtable]$Request)
    Assert-AgentInteractiveWideningAvailable
    $resolved = Resolve-DraftWideningDraft $Request
    $draftId = $resolved.DraftId; $draft = $resolved.Draft
    Assert-AgentWideningRequestBinding -Request $Request -Draft $draft
    $capability = [string]$Request.capability
    $challenge = [string]$Request.challenge
    $w = $draft.Widening
    if (-not $w -or $w.Stage -cne 'widening-summary' -or $w.Capability -cne $capability) {
        throw '[widening-invalid] No widening confirmation is pending for this capability.'
    }
    if ([DateTime]::UtcNow -ge $w.ExpiresAtUtc) { throw '[widening-expired] Widening confirmation challenge has expired.' }
    if (-not (Test-AgentWideningChallengeShape -Challenge $challenge) -or $challenge -cne $w.Challenge) {
        throw '[widening-invalid] Challenge does not match the pending widening confirmation.'
    }
    Add-AgentConsumedWideningChallenge -Widening $w -Challenge $challenge
    $delegationPolicy = Get-AgentDelegationPolicyOrThrow -ToolkitRoot $toolkitRoot
    if ($delegationPolicy.PathHash -cne $w.DelegationPolicyPathHash -or $delegationPolicy.ContentSha256 -cne $w.DelegationPolicyContentSha256 -or
        -not (Test-AgentDelegationAllows -Policy $delegationPolicy -Role $draft.Role -Capability $capability -RepositoryKey $draft.RepositoryIdentity.key)) {
        $draft.Widening = $null; $draft.WideningGeneration++
        throw '[delegation-not-allowed] The checked-in delegation policy changed and no longer permits this capability.'
    }
    $candidate = Get-DraftWideningCandidate -Draft $draft -Capability $capability
    $diff = Resolve-AgentWideningEffectiveDiff -Current $candidate.Current -Widened $candidate.Widened -Role $draft.Role -GrantCapability $capability
    if (-not $diff.pairedCapabilityActive) {
        throw "[widening-invalid] $($diff.pairedCapability) must already be active before $capability can be granted."
    }
    $grantNonce = New-AgentNonce
    $grantExpiresAtUtc = $draft.CreatedAt.AddSeconds($DraftLifetimeSeconds)
    $w.Stage = 'minted'; $w.GrantNonce = $grantNonce; $w.MintedAtUtc = [DateTime]::UtcNow; $w.GrantExpiresAtUtc = $grantExpiresAtUtc
    $w.DelegationPolicyPathHash = $delegationPolicy.PathHash; $w.DelegationPolicyContentSha256 = $delegationPolicy.ContentSha256
    # Update the draft's own bound policy/digest to the WIDENED partition -- exactly the same
    # ordered-field shape Invoke-Describe used, so dispatch()'s existing capabilityPolicyDigest
    # binding check keeps working unmodified against this new, wider value.
    $draft.Policy = [ordered]@{
        schemaVersion = 1; repositoryIdentity = $draft.Policy.repositoryIdentity; role = $draft.Role
        capabilities = $candidate.Widened.capabilities; mandatoryDenies = $candidate.Widened.mandatoryDenies
        ceilingCapabilities = $draft.Policy.ceilingCapabilities; ceilingMandatoryDenies = $draft.Policy.ceilingMandatoryDenies
        configSnapshotSha256 = $draft.Policy.configSnapshotSha256
    }
    $draft.PolicyDigest = Get-AgentCanonicalDigest $draft.Policy
    $draft.WideningGeneration++
    Write-DispatchProtocolMessage @{
        schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'widening-minted'
        state = 'minted'; dispatchDraftId = $draftId; capability = $capability
        capabilities = $draft.Policy.capabilities; mandatoryDenies = $draft.Policy.mandatoryDenies
        capabilityPolicyDigest = $draft.PolicyDigest; effectiveDiff = $diff
        grantExpiresAtUtc = (ConvertTo-AgentCanonicalEpochSeconds $grantExpiresAtUtc); generation = $draft.WideningGeneration
    }
}

function Invoke-CancelWidening {
    param([hashtable]$Request)
    Assert-AgentInteractiveWideningAvailable
    $resolved = Resolve-DraftWideningDraft $Request
    $draftId = $resolved.DraftId; $draft = $resolved.Draft
    Assert-AgentWideningRequestBinding -Request $Request -Draft $draft
    # issue #105 PR4 requirement 12: generation must be an exact, present, safe integer -- never
    # defaulted. A request that omits it (Get-OptionalMember returns $null, and PowerShell's own
    # [int64] cast on $null silently coerces to 0) must never be treated as if it explicitly named
    # generation 0; that would let an omitted-generation request slip through whenever a draft's
    # WideningGeneration happens to still be 0.
    $requestedGeneration = ConvertTo-AgentSafeIntegralNumber (Get-OptionalMember $Request 'generation')
    if ($null -eq $requestedGeneration) {
        throw '[invalid-request] generation must be an exact, present, safe integer.'
    }
    if ($requestedGeneration -ne [int64]$draft.WideningGeneration) {
        throw '[widening-stale] Widening state has moved on; re-open the widening panel and try again.'
    }
    $harnessRole = Get-AgentHarnessCapabilityDescriptor -Role $draft.Role
    # Cancel must stay usable even when the delegation policy cannot be loaded (issue #105 PR4
    # requirement 3/9) -- an operator must always be able to cancel a stuck/unwanted widening
    # attempt; only the delegableAvailable hint in the response degrades to empty.
    $delegationPolicyForCancel = Get-AgentDelegationPolicyOrNull -ToolkitRoot $toolkitRoot
    $delegableAvailable = @()
    if ($delegationPolicyForCancel -and @($draft.RoleDescriptor.absoluteDenies) -cnotcontains $harnessRole.delegableDefaultOff -and
        (Test-AgentDelegationAllows -Policy $delegationPolicyForCancel -Role $draft.Role -Capability $harnessRole.delegableDefaultOff -RepositoryKey $draft.RepositoryIdentity.key)) {
        $delegableAvailable = @($harnessRole.delegableDefaultOff)
    }
    $capabilityLock = Enter-AgentCapabilityOverrideLock -RepositoryRoot $draft.RoleDescriptor.repositoryRoot -TimeoutMilliseconds 2000
    if (-not $capabilityLock.Acquired) { throw "[already-running] $($capabilityLock.Reason)" }
    try {
        $override = Resolve-AgentEffectiveCapabilitySettings -RepositoryIdentity $draft.RepositoryIdentity `
            -RepositoryRoot $draft.RoleDescriptor.repositoryRoot -PullRequestId $draft.PullRequestId -CurrentSourceCommit $draft.PrSnapshot.sourceCommit
    }
    finally { Exit-AgentLock $capabilityLock.Stream }
    $unwidened = Resolve-AgentCapabilityPolicyPartition -RoleDescriptor $draft.RoleDescriptor `
        -PersistedNarrowing $override.Settings -AbsoluteDenies @($draft.RoleDescriptor.absoluteDenies)
    $draft.Widening = $null
    $draft.Policy = [ordered]@{
        schemaVersion = 1; repositoryIdentity = $draft.Policy.repositoryIdentity; role = $draft.Role
        capabilities = $unwidened.capabilities; mandatoryDenies = $unwidened.mandatoryDenies
        ceilingCapabilities = $draft.Policy.ceilingCapabilities; ceilingMandatoryDenies = $draft.Policy.ceilingMandatoryDenies
        configSnapshotSha256 = $draft.Policy.configSnapshotSha256
    }
    $draft.PolicyDigest = Get-AgentCanonicalDigest $draft.Policy
    $draft.WideningGeneration++
    Write-DispatchProtocolMessage @{
        schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'widening-cancelled'
        state = 'cancelled'; dispatchDraftId = $draftId
        capabilities = $draft.Policy.capabilities; mandatoryDenies = $draft.Policy.mandatoryDenies
        capabilityPolicyDigest = $draft.PolicyDigest; delegableAvailable = $delegableAvailable
        generation = $draft.WideningGeneration
    }
}

function Publish-ProtectedPrompt {
    param([hashtable]$Draft, [string]$Text)
    $validated = Test-AgentOperatorPrompt -Prompt $Text
    $runtimeRoot = $Draft.Snapshot.RuntimeRoot
    $promptPath = Join-Path $runtimeRoot 'operator-context.txt'
    $tempPath = Join-Path $runtimeRoot ("prompt-{0}.tmp" -f [Guid]::NewGuid().ToString('N'))
    $bytes = $utf8.GetBytes($validated.Text)
    $guardian = $null
    $guardianCompletion = $null
    try {
        if (-not $IsWindows) {
            $token = -join ((1..32) | ForEach-Object { '{0:x}' -f [Security.Cryptography.RandomNumberGenerator]::GetInt32(0, 16) })
            $guardianDiagnostics = Join-Path $runtimeRoot 'guardian-diagnostics'
            $guardian = New-AgentRedirectedProcess -FilePath (Resolve-AgentPwshPath) -ArgumentList @(
                '-NoLogo', '-NoProfile', '-NonInteractive', '-File',
                (Join-Path $PSScriptRoot 'Invoke-DevPilotPromptGuardian.ps1'),
                '-RuntimeRoot', $runtimeRoot, '-BrokerProcessId', [string]$PID,
                '-BrokerStartIdentity',
                (Get-AgentProcessStartIdentity -Process ([Diagnostics.Process]::GetCurrentProcess())),
                '-Token', $token
            ) -StandardOutputPath "$guardianDiagnostics.stdout" -StandardErrorPath "$guardianDiagnostics.stderr"
            $readyPath = Join-Path $runtimeRoot "guardian-$token.ready"
            $readyDeadline = [DateTime]::UtcNow.AddSeconds(10)
            while (-not (Test-Path -LiteralPath $readyPath)) {
                if ($guardian.Process.HasExited -or [DateTime]::UtcNow -ge $readyDeadline) {
                    if (-not $guardian.Process.HasExited) {
                        Stop-ProcessTree $guardian.Process
                        [void]$guardian.Process.WaitForExit(5000)
                    }
                    $guardianCompletion = Complete-AgentRedirectedProcess $guardian
                    throw "[launch-failed] Prompt guardian did not become ready: $($guardianCompletion.SafeErrorTail)"
                }
                Start-Sleep -Milliseconds 25
            }
        }
        $options = [IO.FileOptions]::WriteThrough
        $share = [IO.FileShare]::None
        if ($IsWindows) {
            $options = $options -bor [IO.FileOptions]::DeleteOnClose
            $share = [IO.FileShare]::Read -bor [IO.FileShare]::Delete
        }
        $stream = [IO.FileStream]::new($tempPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write,
            $share, 4096, $options)
        try {
            if (-not $IsWindows) { [IO.File]::SetUnixFileMode($tempPath, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite) }
            if (-not $IsWindows) {
                $registration = Join-Path $runtimeRoot "guardian-$token.json"
                [IO.File]::WriteAllText($registration, (ConvertTo-AgentCanonicalJson @{
                            token = $token
                            paths = @((Split-Path -Leaf $tempPath), (Split-Path -Leaf $promptPath))
                        }), [Text.UTF8Encoding]::new($false))
                [IO.File]::SetUnixFileMode($registration, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite)
                $registeredPath = Join-Path $runtimeRoot "guardian-$token.registered"
                $registeredDeadline = [DateTime]::UtcNow.AddSeconds(10)
                while (-not (Test-Path -LiteralPath $registeredPath)) {
                    if ($guardian.Process.HasExited -or [DateTime]::UtcNow -ge $registeredDeadline) {
                        if (-not $guardian.Process.HasExited) {
                            Stop-ProcessTree $guardian.Process
                            [void]$guardian.Process.WaitForExit(5000)
                        }
                        $guardianCompletion = Complete-AgentRedirectedProcess $guardian
                        throw "[launch-failed] Prompt guardian did not register the protected identity: $($guardianCompletion.SafeErrorTail)"
                    }
                    Start-Sleep -Milliseconds 25
                }
            }
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
            [IO.File]::Move($tempPath, $promptPath)
            if ($IsWindows) {
                $Draft['PromptGuard'] = $stream
                $stream = $null
            }
        }
        finally { if ($stream) { $stream.Dispose() } }
        if ($guardian) {
            $Draft['Guardian'] = $guardian
            $Draft['GuardianToken'] = $token
        }
        return $promptPath
    }
    catch {
        Remove-Item -LiteralPath $tempPath, $promptPath -Force -ErrorAction SilentlyContinue
        if ($guardian) {
            $guardian.Process.Refresh()
            if (-not $guardian.Process.HasExited) {
                Stop-ProcessTree $guardian.Process
                [void]$guardian.Process.WaitForExit(5000)
            }
            if (-not $guardianCompletion) {
                $guardianCompletion = Complete-AgentRedirectedProcess $guardian
            }
        }
        throw
    }
    finally { if ($bytes.Length) { [Array]::Clear($bytes, 0, $bytes.Length) } }
}

function Get-ManualTurnKey {
    param([string]$RepositoryKey, [string]$Role)
    return "$RepositoryKey|$Role"
}

function Get-ManualWrapperNotificationArguments {
    param(
        [Parameter(Mandatory)][ValidateSet('reviewer', 'review-handler')][string]$Role,
        [Parameter(Mandatory)][hashtable]$RoleDescriptor
    )
    # These are wrapper permissions, not request-editable or delegable model capabilities.
    if (@($RoleDescriptor.absoluteDenies).Count -gt 0) { return '-PreviewOnly' }
    if (-not $descriptor.ContainsKey('launcherControl')) { return }
    $sources = @($descriptor.launcherControl.automaticWorkers | Where-Object { $_.role -ceq $Role })
    if ($sources.Count -ne 1) { return }
    $ownedArguments = @($sources[0].arguments)
    $switches = @()
    for ($i = 0; $i -lt $ownedArguments.Count; $i++) {
        if ($ownedArguments[$i] -cin @('-File', '-ConfigFile', '-StateDir', '-DurableStateRoot', '-LeaseRoot',
            '-AgentName', '-OperatorAlias', '-OutputMode', '-IntervalSeconds', '-PullRequestId', '-Model', '-ReasoningEffort')) { $i++; continue }
        $switches += $ownedArguments[$i]
    }
    if ($switches -ccontains '-PreviewOnly' -or $switches -cnotcontains '-EnableTeamsNotifications') { return }
    '-EnableTeamsNotifications'
    if ($Role -ceq 'review-handler' -and $switches -ccontains '-EnableTeamsPrReferenceWrites') {
        '-EnableTeamsPrReferenceWrites'
    }
}

function Initialize-BrokerLauncherControl {
    if (-not $descriptor.ContainsKey('launcherControl')) { return }
    $control = $descriptor.launcherControl
    if (-not $trustedDashboardLauncher -or $control -isnot [Collections.IDictionary] -or
        $control.schemaVersion -ne 1 -or $control.sessionId -cnotmatch '^[0-9a-f-]{36}$' -or
        $control.ownerStartIdentity -cnotmatch '^(utc|linux):[0-9]+$') {
        throw '[scheduling-unavailable] Automatic-worker ownership requires the trusted current dashboard launcher.'
    }
    $dashboardPid = Get-AgentImmediateParentProcessId -ProcessId $PID
    $watchPid = Get-AgentImmediateParentProcessId -ProcessId $dashboardPid
    if ($watchPid -ne $descriptor.ownerProcessId -or
        (Get-AgentProcessStartIdentity -Process (Get-Process -Id $watchPid)) -cne $control.ownerStartIdentity) {
        throw '[not-owner] Launcher identity no longer matches this session.'
    }
    $specs = @($control.automaticWorkers)
    if ($specs.Count -lt 1 -or $specs.Count -gt 2) { throw '[launcher-control-invalid] Invalid automatic worker count.' }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($spec in $specs) {
        if ($spec -isnot [hashtable] -or $spec.role -cnotin @('reviewer', 'review-handler') -or
            -not $seen.Add($spec.role) -or $spec.continuous -isnot [bool]) {
            throw '[launcher-control-invalid] Invalid automatic worker specification.'
        }
        $argv = @($spec.arguments)
        if ($argv.Count -lt 5 -or $argv.Count -gt 64 -or
            @($argv | Where-Object { $_ -isnot [string] -or $_.Length -gt 4096 -or $_ -match '[\x00-\x1f\x7f]' }).Count -gt 0 -or
            $argv[0] -cne '-NoLogo' -or $argv[1] -cne '-NoProfile' -or $argv[2] -cne '-NonInteractive' -or
            $argv[3] -cne '-File' -or $argv[4] -cne $expectedRoleScripts[$spec.role]) {
            throw '[launcher-control-invalid] Invalid automatic worker argument vector.'
        }
        $role = Get-RoleDescriptor $spec.role
        $known = Get-AgentHarnessCapabilityDescriptor -Role $spec.role
        $capabilities = @($known.operationalTiers.base)
        if ($spec.role -ceq 'review-handler') { $capabilities += @($known.operationalTiers.codeUpdate) }
        $values = @{}
        for ($i = 5; $i -lt $argv.Count; $i++) {
            $option = $argv[$i]
            if ($values.ContainsKey($option)) { throw '[launcher-control-invalid] Repeated automatic option.' }
            if ($option -cin @('-ConfigFile', '-StateDir', '-DurableStateRoot', '-LeaseRoot', '-AgentName',
                    '-OperatorAlias', '-OutputMode', '-IntervalSeconds', '-PullRequestId', '-Model', '-ReasoningEffort')) {
                $i++
                if ($i -ge $argv.Count) { throw '[launcher-control-invalid] Missing automatic option value.' }
                if ($option -ceq '-ReasoningEffort' -and
                    $argv[$i] -cnotin @('none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max')) {
                    throw '[launcher-control-invalid] Invalid automatic reasoning effort.'
                }
                $values[$option] = $argv[$i]
            }
            elseif ($option -cin @('-Once', '-IncludeOwnPullRequests', '-EnableTeamsNotifications', '-EnableTeamsPrReferenceWrites', '-PreviewOnly') -or
                ($option.StartsWith('-') -and $option.Substring(1) -cin $capabilities)) {
                if ($option.Substring(1) -cin @($role.absoluteDenies) -or
                    ($option -cin @('-EnableTeamsNotifications', '-EnableTeamsPrReferenceWrites') -and @($role.absoluteDenies).Count -gt 0) -or
                    ($option -ceq '-EnableTeamsPrReferenceWrites' -and $spec.role -cne 'review-handler')) {
                    throw '[launcher-control-invalid] Automatic option exceeds the launch ceiling.'
                }
                $values[$option] = $true
            }
            else { throw '[launcher-control-invalid] Unsupported automatic option.' }
        }
        if (($values.ContainsKey('-EnableTeamsPrReferenceWrites') -and -not $values.ContainsKey('-EnableTeamsNotifications')) -or
            ($values.ContainsKey('-PreviewOnly') -and @($values.Keys | Where-Object {
                $_ -cin @('-EnableTeamsNotifications', '-EnableTeamsPrReferenceWrites') -or $_.Substring(1) -cin $capabilities
            }).Count -gt 0)) {
            throw '[launcher-control-invalid] Notification permission exceeds the launch ceiling.'
        }
        if ($values.ContainsKey('-PreviewOnly')) {
            $previewDenies = @((Get-AgentHarnessCapabilityDescriptor -Role $spec.role -PreviewOnly).absoluteDenies)
            if (@($previewDenies | Where-Object { @($role.absoluteDenies) -cnotcontains $_ }).Count -gt 0) {
                throw '[launcher-control-invalid] Preview requires the complete manual and automatic launch ceiling.'
            }
        }
        foreach ($binding in @(
            @('-ConfigFile', $role.configFile), @('-StateDir', (Join-Path $stateRoot $spec.role)),
            @('-DurableStateRoot', $durableRoot), @('-LeaseRoot', $leaseRoot),
            @('-OperatorAlias', $descriptor.operatorAlias), @('-OutputMode', 'Json'))) {
            if ($values[$binding[0]] -cne $binding[1]) { throw '[launcher-control-invalid] Automatic launch binding changed.' }
        }
        if ($values['-AgentName'] -cnotmatch '^[A-Za-z0-9._-]+$' -or
            ($spec.continuous -and ($values['-IntervalSeconds'] -notmatch '^\d+$' -or
                [int]$values['-IntervalSeconds'] -lt 30 -or [int]$values['-IntervalSeconds'] -gt 86400 -or $values.ContainsKey('-Once'))) -or
            (-not $spec.continuous -and (-not $values.ContainsKey('-Once') -or $values.ContainsKey('-IntervalSeconds')))) {
            throw '[launcher-control-invalid] Automatic cycling policy is malformed.'
        }
        $spec['ConfigPath'] = $role.configFile
        $spec['IntervalSeconds'] = if ($spec.continuous) { [int]$values['-IntervalSeconds'] } else { $null }
        $spec['ConfigDigest'] = [Convert]::ToHexString(
            [Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($role.configFile))).ToLowerInvariant()
    }
    # A broker restart cannot replay this Watch session's launch authority or its old queue.
    # The marker is never deleted, and the live handle excludes simultaneous brokers.
    $script:launcherClaim = [IO.File]::Open((Join-Path $stateRoot "launcher-$($control.sessionId).claim"),
        [IO.FileMode]::CreateNew, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $script:launcherControl = $control
    foreach ($spec in $specs) { Start-AutomaticWorker $spec }
}

function Start-AutomaticWorker {
    param([hashtable]$Spec)
    [void](Assert-AgentTrustedFile -Path $Spec.ConfigPath)
    $configDigest = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData([IO.File]::ReadAllBytes($Spec.ConfigPath))).ToLowerInvariant()
    if ($configDigest -cne $Spec.ConfigDigest) {
        throw '[automatic-policy-changed] Automatic configuration changed; start a new launcher to approve its policy.'
    }
    $role = [string]$Spec.role
    $workerId = [Guid]::NewGuid().ToString('D')
    $captureName = if ($automaticWorkers.ContainsKey($role)) { "$role-$workerId" } else { $role }
    $runtime = Join-Path (Join-Path $stateRoot 'automatic-control') $workerId
    New-Item -ItemType Directory -Path $runtime -Force | Out-Null
    if (-not $IsWindows) {
        [IO.File]::SetUnixFileMode($runtime, [IO.UnixFileMode]::UserRead -bor
            [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
    }
    $pipeName = New-AgentPipeName
    $pipe = [IO.Pipes.NamedPipeServerStream]::new($pipeName, [IO.Pipes.PipeDirection]::InOut, 1,
        [IO.Pipes.PipeTransmissionMode]::Byte,
        [IO.Pipes.PipeOptions]::Asynchronous -bor [IO.Pipes.PipeOptions]::CurrentUserOnly)
    $manifest = @{
        schemaVersion = 1; kind = 'launcher-worker'; role = $role; workerId = $workerId
        nonce = New-AgentNonce; startupPipe = $pipeName; runtimeRoot = $runtime
        brokerProcessId = $PID; brokerProcessStartIdentity = $brokerProcessStartIdentity
        brokerDescriptorPath = $descriptorFullPath; brokerDescriptorDigest = $descriptorDigest
        brokerScriptSha256 = $brokerScriptSha256
    }
    $manifestPath = Join-Path $runtime 'worker.json'
    [IO.File]::WriteAllText($manifestPath, (ConvertTo-AgentCanonicalJson $manifest), $utf8)
    $secret = New-AgentBrokerAttestationSecret
    $attestation = [IO.Pipes.AnonymousPipeServerStream]::new([IO.Pipes.PipeDirection]::Out,
        [IO.HandleInheritability]::Inheritable)
    $entry = @{
        Spec = $Spec; Manifest = $manifest; Secret = $secret; Pipe = $pipe
        Connect = $pipe.WaitForConnectionAsync(); Read = $null; Reader = $null; Writer = $null
        Child = $null; Containment = $null; Phase = 'starting'; Sequence = 0
        WorkId = ''; RepositoryKey = ''; PullRequestId = 0
        Deadline = [DateTime]::UtcNow.AddSeconds(30); ExitConfirmed = $false
        StartupDeadline = [DateTime]::UtcNow.AddSeconds($AutomaticStartupInitialDeadlineSeconds)
        StartupAcknowledged = $false; RetryAttempt = 0; RetryDelaySeconds = 0; RetryAtUtc = $null
        ExitResult = $null; FailureCode = ''; ExpectedExit = $false; WakePending = $false
    }
    $automaticWorkers[$role] = $entry
    try {
        $entry.Child = New-AgentRedirectedProcess -FilePath (Resolve-AgentPwshPath) `
            -ArgumentList (@($Spec.arguments) + @('-LauncherWorkerManifest', $manifestPath)) `
            -StandardOutputPath (Join-Path $stateRoot "$captureName.stdout.jsonl") `
            -StandardErrorPath (Join-Path $stateRoot "$captureName.stderr.log") -WorkingDirectory $toolkitRoot `
            -LiveStandardOutput -AdditionalEnvironmentVariables @{
                DEVPILOT_BROKER_ATTESTATION_HANDLE = $attestation.GetClientHandleAsString()
            }
        # The worker cannot leave its early barrier until containment exists.
        $entry.Containment = New-AgentProcessContainment $entry.Child.Process
        $attestation.DisposeLocalCopyOfClientHandle()
        $attestation.Write($secret, 0, $secret.Length)
        $attestation.Flush()
        Write-DispatchProtocolMessage @{
            schemaVersion = 1; requestId = '00000000-0000-0000-0000-000000000000'; operation = 'local-observation'
            streams = @($automaticWorkers.Values | Where-Object { $_.Child -and -not $_.ExitConfirmed } | ForEach-Object {
                @{ role = $_.Spec.role; processId = $_.Child.Process.Id; eventLogPath = $_.Child.StdOutPath }
            })
        }
    }
    finally { $attestation.Dispose() }
}

function Update-AutomaticWorkers {
    foreach ($entry in @($automaticWorkers.Values)) {
        if ($entry.Phase -cne 'idle' -or $entry.ExitConfirmed -or (Test-AutomaticManualPriority $entry)) {
            $entry['WakePending'] = $false
        }
        if ($entry.ExitConfirmed -or -not $entry.Child) { continue }
        $entry.Child.Process.Refresh()
        if ($entry.Child.Process.HasExited) {
            $entry['WakePending'] = $false
            $entry['LeaderExitCode'] = $entry.Child.Process.ExitCode
            $treeExited = Test-AgentProcessContainmentExited $entry.Containment $entry.Child.Process
            if ($treeExited) {
                $entry.ExitResult = Complete-AgentRedirectedProcess $entry.Child
                $entry.ExitConfirmed = $true
                $entry.Pipe.Dispose()
                Close-AgentProcessContainment $entry.Containment
                [Array]::Clear($entry.Secret, 0, $entry.Secret.Length)
            }
            $reason = "exited with code $($entry.LeaderExitCode)"
            if (-not $treeExited) { $reason += '; contained-tree exit remains unconfirmed' }
            if (-not $entry.StartupAcknowledged) {
                Stop-BrokerForAutomaticFailure $entry automatic-startup-failed "$reason before acknowledging initialization"
            }
            if (-not $entry.ExpectedExit -and $entry.Phase -cne 'yielding' -and
                ($entry.Spec.continuous -or $entry.LeaderExitCode -ne 0)) {
                Stop-BrokerForAutomaticFailure $entry automatic-worker-failed "$reason unexpectedly"
            }
            if ($treeExited) { continue }
        }
        if (-not $entry.StartupAcknowledged -and [DateTime]::UtcNow -gt $entry.StartupDeadline) {
            Stop-BrokerForAutomaticFailure $entry automatic-startup-failed 'did not acknowledge initialization before the deadline'
        }
        if (-not $entry.Connect.IsCompleted) {
            if ([DateTime]::UtcNow -gt $entry.Deadline) {
                Stop-BrokerForAutomaticFailure $entry automatic-startup-failed 'did not connect to its startup barrier'
            }
            continue
        }
        if (-not $entry.Reader) {
            $entry.Connect.GetAwaiter().GetResult()
            $entry.Reader = [IO.StreamReader]::new($entry.Pipe, $utf8, $false, 1024, $true)
            $entry.Writer = [IO.StreamWriter]::new($entry.Pipe, $utf8, 1024, $true)
            $entry.Writer.AutoFlush = $true
            $entry.Read = $entry.Reader.ReadLineAsync()
        }
        if (-not $entry.Read.IsCompleted) { continue }
        $line = $entry.Read.GetAwaiter().GetResult()
        if ($null -eq $line) { continue } # Tree exit, not pipe closure, releases ownership.
        if ($line.Length -gt 4096) { throw '[launcher-control-invalid] Worker checkpoint is too large.' }
        $message = $line | ConvertFrom-Json -AsHashtable -Depth 10
        $r = $message.record
        $proof = Get-AgentAttestationProof -SecretBytes $entry.Secret -Nonce $entry.Manifest.nonce `
            -Digest (Get-AgentCanonicalDigest $r)
        if ($message.proof -cne $proof -or $r.workerId -cne $entry.Manifest.workerId -or
            $r.sequence -ne ($entry.Sequence + 1) -or
            $r.phase -cnotin @('ready', 'retrying', 'started', 'admission', 'acquired', 'released', 'idle', 'scanning')) {
            throw '[launcher-control-invalid] Worker checkpoint authentication failed.'
        }
        $entry.Sequence++
        $action = 'proceed'
        if (($r.phase -ceq 'ready' -and $entry.Phase -cne 'starting') -or
            ($r.phase -ceq 'started' -and $entry.Phase -cne 'ready') -or
            ($r.phase -cin @('admission', 'acquired', 'released', 'idle', 'scanning') -and -not $entry.StartupAcknowledged)) {
            throw '[launcher-control-invalid] Worker has not completed the startup protocol.'
        }
        if (($r.phase -ceq 'idle' -and $entry.Phase -cnotin @('started', 'scanning', 'released', 'idle')) -or
            ($r.phase -ceq 'scanning' -and $entry.Phase -cnotin @('idle', 'waking'))) {
            throw '[launcher-control-invalid] Worker idle interval transition is invalid.'
        }
        if ($r.phase -ceq 'retrying') {
            if ($entry.StartupAcknowledged -or $entry.Phase -cne 'ready' -or
                $r.repositoryKey -cne '' -or $r.pullRequestId -ne 0 -or $r.workId -cne '' -or
                -not (Test-StrictJsonInt -Value $r.retryAttempt -Min 1 -Max ([int]::MaxValue)) -or
                -not (Test-StrictJsonInt -Value $r.retryDelaySeconds -Min 0 -Max 300)) {
                throw '[launcher-control-invalid] Worker startup retry checkpoint is invalid.'
            }
            $entry.RetryAttempt = [int]$r.retryAttempt
            $entry.RetryDelaySeconds = [int]$r.retryDelaySeconds
            $entry.RetryAtUtc = [DateTime]::UtcNow.AddSeconds($entry.RetryDelaySeconds)
            $entry.StartupDeadline = [DateTime]::UtcNow.AddSeconds(
                [Math]::Max(
                    $AutomaticStartupInitialDeadlineSeconds,
                    $entry.RetryDelaySeconds + $AutomaticStartupRetryAttemptBudgetSeconds))
        }
        elseif ($r.phase -ceq 'admission') {
            if ($entry.Phase -cnotin @('started', 'scanning', 'released') -or
                $r.repositoryKey -isnot [string] -or $r.repositoryKey.Length -gt 512 -or
                $r.repositoryKey -cnotmatch '^v1:(github|azuredevops):' -or
                ($r.pullRequestId -isnot [int] -and $r.pullRequestId -isnot [long]) -or
                $r.pullRequestId -lt 1 -or $r.pullRequestId -gt [int]::MaxValue -or
                $r.workId -cnotmatch '^[0-9a-f-]{36}$') {
                throw '[launcher-control-invalid] Worker admission transition is invalid.'
            }
            $entry.RepositoryKey = $r.repositoryKey
            $entry.PullRequestId = $r.pullRequestId
            $entry.WorkId = $r.workId
        }
        elseif ($r.phase -ceq 'acquired' -and ($entry.Phase -cne 'admission' -or $r.workId -cne $entry.WorkId)) {
            throw '[launcher-control-invalid] Worker authority checkpoint is invalid.'
        }
        elseif ($r.phase -ceq 'released' -and $r.workId -cne $entry.WorkId) {
            throw '[launcher-control-invalid] Worker release checkpoint is invalid.'
        }
        if ($r.phase -cne 'retrying') {
            $entry.Phase = $r.phase
            if ($r.phase -cne 'idle') { $entry['WakePending'] = $false }
            $key = Get-ManualTurnKey $entry.RepositoryKey $entry.Spec.role
            if (($manualTurns.ContainsKey($key) -and $r.phase -cin @('admission', 'acquired', 'released')) -or
                ($r.phase -cin @('idle', 'scanning') -and (Test-AutomaticManualPriority $entry))) {
                $action = 'yield'
                $entry.Phase = 'yielding'
                $entry['WakePending'] = $false
            }
            elseif ($r.phase -ceq 'idle' -and $entry.Spec.continuous -and $entry.WakePending) {
                $action = 'wake'
                $entry.WakePending = $false
                $entry.Phase = 'waking'
            }
        }
        $reply = @{ workerId = $entry.Manifest.workerId; sequence = $entry.Sequence; action = $action }
        $entry.Writer.WriteLine((ConvertTo-AgentCanonicalJson @{
            record = $reply
            proof = Get-AgentAttestationProof -SecretBytes $entry.Secret -Nonce $entry.Manifest.nonce `
                -Digest (Get-AgentCanonicalDigest $reply)
        }))
        if ($r.phase -ceq 'started') {
            $entry.StartupAcknowledged = $true
            $entry.RetryAttempt = 0
            $entry.RetryDelaySeconds = 0
            $entry.RetryAtUtc = $null
            foreach ($turnKey in @($manualTurns.Keys)) {
                $turn = $manualTurns[$turnKey]
                if ($turn.Phase -ceq 'resuming' -and $turn.ResumeWorkerId -ceq $entry.Manifest.workerId) {
                    Complete-ManualTurn $turnKey $turn
                }
            }
        }
        $entry.Read = $entry.Reader.ReadLineAsync()
    }
}

function Test-AutomaticManualPriority {
    param([hashtable]$Worker)
    # A worker that has not selected any PR yet has no repository checkpoint. The role's
    # configured launcher reservation still wins; observation metadata is never authority.
    return @($manualTurns.Values | Where-Object { $_.Summary.role -ceq $Worker.Spec.role }).Count -gt 0
}

function Get-AutomaticPollingState {
    param([hashtable]$Worker)
    if ($Worker.FailureCode -or $Worker.Phase -ceq 'failed') { return 'failed' }
    if (-not $Worker.StartupAcknowledged -and [int]$Worker.RetryAttempt -gt 0) { return 'retrying' }
    if (Test-AutomaticManualPriority $Worker) { return 'paused' }
    if ($Worker.ExitConfirmed -or ($Worker.Child -and $Worker.Child.Process.HasExited)) { return 'stopped' }
    if ($Worker.ExpectedExit -or $Worker.Phase -ceq 'yielding') { return 'paused' }
    if (-not $Worker.StartupAcknowledged) { return 'starting' }
    if ($Worker.Phase -ceq 'idle') { return 'waiting' }
    return 'scanning'
}

function Assert-AutomationRequest {
    param([hashtable]$Request, [string]$Operation)
    if ($Request.Count -ne 3 -or
        @($Request.Keys | Where-Object { $_ -cnotin @('schemaVersion', 'requestId', 'operation') }).Count -gt 0 -or
        ($Request.schemaVersion -isnot [int] -and $Request.schemaVersion -isnot [long]) -or
        $Request.schemaVersion -ne 1 -or $Request.operation -isnot [string] -or $Request.operation -cne $Operation -or
        $Request.requestId -isnot [string] -or
        $Request.requestId -cnotmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') {
        throw '[invalid-request] Automation requests accept only the version, request ID and exact operation.'
    }
}

function Invoke-GetAutomationStatus {
    param([hashtable]$Request)
    Assert-AutomationRequest $Request 'get-automation-status'
    $agents = @()
    if ($launcherControl) {
        foreach ($role in @('reviewer', 'review-handler')) {
            if (-not $automaticWorkers.ContainsKey($role)) { continue }
            $worker = $automaticWorkers[$role]
            $state = Get-AutomaticPollingState $worker
            $agents += @{
                role = $role; continuous = [bool]$worker.Spec.continuous; intervalSeconds = $worker.Spec.IntervalSeconds
                state = $state; canScanNow = ($state -ceq 'waiting' -and $worker.Spec.continuous -and -not $worker.WakePending)
                retryAttempt = [int]$worker.RetryAttempt; retryDelaySeconds = [int]$worker.RetryDelaySeconds
                retryAtUtc = $(if ($worker.RetryAtUtc) { ([DateTime]$worker.RetryAtUtc).ToString('O') } else { $null })
            }
        }
    }
    Write-DispatchProtocolMessage @{
        schemaVersion = 1; requestId = $Request.requestId; operation = 'automation-status'; automationVersion = 1
        available = [bool]$launcherControl; scope = $(if ($launcherControl) { 'current-launcher' } else { $null })
        agents = @($agents)
    }
}

function Invoke-ScanNow {
    param([hashtable]$Request)
    Assert-AutomationRequest $Request 'scan-now'
    if (-not $launcherControl) { throw '[automation-unavailable] This launcher does not own automatic workers.' }
    $results = @()
    foreach ($role in @('reviewer', 'review-handler')) {
        if (-not $automaticWorkers.ContainsKey($role)) { continue }
        $worker = $automaticWorkers[$role]
        $state = Get-AutomaticPollingState $worker
        $outcome = if (-not $worker.Spec.continuous -or $state -cin @('starting', 'retrying', 'stopped', 'failed')) {
            'unavailable'
        }
        elseif ($state -ceq 'paused') { 'manual-priority' }
        elseif ($state -ceq 'waiting' -and -not $worker.WakePending) {
            $worker.WakePending = $true
            'requested'
        }
        else { 'already-running' }
        if ($outcome -cin @('unavailable', 'manual-priority')) { $worker.WakePending = $false }
        $results += @{ role = $role; outcome = $outcome }
    }
    Write-DispatchProtocolMessage @{
        schemaVersion = 1; requestId = $Request.requestId; operation = 'scan-now-result'; automationVersion = 1
        scope = 'current-launcher'; results = @($results)
    }
}

function Stop-BrokerForAutomaticFailure {
    param([hashtable]$Worker, [ValidateSet('automatic-startup-failed', 'automatic-worker-failed')][string]$Code,
        [string]$Reason)
    $Worker.FailureCode = $Code
    $Worker['WakePending'] = $false
    $Worker.Phase = 'failed'
    foreach ($turn in @($manualTurns.Values)) {
        if ($turn.Summary.role -ceq $Worker.Spec.role) {
            $turn.Phase = 'blocked'
            foreach ($progress in @(Get-TurnProgressRecords $turn)) { Write-RunProgress $progress blocked $Code }
        }
    }
    # Reserved, unsolicited rejection is fatal, not a request response. The typed client
    # forwards this bounded role/exit-code explanation to its existing broker-failure hook.
    $detail = "Automatic $($Worker.Spec.role) worker $Reason. This launcher is stopping; no automatic restart was attempted."
    Write-Rejection '00000000-0000-0000-0000-000000000000' $Code $detail
    throw "[$Code] $detail"
}

function Test-BrokerStartupInputPending {
    # Bounded servicing of the new bare automation RPCs prevents a five-second status
    # poll from cancelling/starving an already-consented manual startup. Other input,
    # malformed frames and EOF remain pending for the existing interruption path.
    for ($count = 0; $count -lt 4 -and $readTask.IsCompleted; $count++) {
        $line = $readTask.GetAwaiter().GetResult()
        if ($null -eq $line -or $utf8.GetByteCount($line) + 1 -gt $MaximumLineBytes) { return $true }
        try {
            $request = $line | ConvertFrom-Json -AsHashtable -Depth 30 -ErrorAction Stop
            if ($request -isnot [hashtable] -or $request.operation -cnotin @('get-automation-status', 'scan-now')) { return $true }
            Assert-AutomationRequest $request $request.operation
        }
        catch [Management.Automation.RuntimeException] { return $true }
        if (-not (Register-BrokerRequestId -Id $request.requestId -AutomationPoll:($request.operation -ceq 'get-automation-status'))) {
            return $true
        }
        if ($request.operation -ceq 'get-automation-status') { Invoke-GetAutomationStatus $request }
        else { Invoke-ScanNow $request }
        $script:readTask = $protocolReader.ReadLineAsync()
    }
    return $readTask.IsCompleted
}

function Get-OwnedRunConflict {
    param([string]$RepositoryKey, [string]$Role)
    $matches = @($children.GetEnumerator() | Where-Object {
        -not $_.Value.ContainsKey('StartupFailed') -and $_.Value.Draft.Role -ceq $Role -and
        $_.Value.Draft.RepositoryIdentity.key -ceq $RepositoryKey
    })
    if ($matches.Count -gt 0) {
        if ($matches.Count -ne 1) { throw '[not-owner] Conflicting authority is ambiguous.' }
        return @{ kind = 'manual'; workId = $matches[0].Key; generation = $matches[0].Key
            pullRequestId = $matches[0].Value.Draft.PullRequestId }
    }
    if ($automaticWorkers.ContainsKey($Role)) {
        $entry = $automaticWorkers[$Role]
        if (-not $entry.ExitConfirmed -and $entry.Phase -ceq 'acquired' -and $entry.RepositoryKey -ceq $RepositoryKey) {
            return @{ kind = 'automatic'; workId = $entry.WorkId; generation = $entry.Manifest.workerId
                pullRequestId = $entry.PullRequestId }
        }
    }
    return $null
}

function Assert-ScheduleRequest {
    param([hashtable]$Request, [string[]]$Fields)
    if (-not $launcherControl) { throw '[scheduling-unavailable] This launcher does not own schedulable workers.' }
    if (($Request.schemaVersion -isnot [int] -and $Request.schemaVersion -isnot [long]) -or
        $Request.schemaVersion -ne 1 -or $Request.operation -isnot [string] -or
        $Request.operation -cnotin @('prepare-run', 'confirm-run', 'cancel-queued')) {
        throw '[invalid-request] Unsupported scheduling envelope.'
    }
    foreach ($name in $Request.Keys) {
        if ($name -cnotin (@('schemaVersion', 'requestId', 'operation') + $Fields)) {
            throw '[invalid-request] Unexpected scheduling request field.'
        }
    }
}

function Remove-ScheduleDraft {
    param([hashtable]$Summary)
    if ($drafts.ContainsKey($Summary.dispatchDraftId)) {
        Remove-DraftResidue $drafts[$Summary.dispatchDraftId]
        $drafts.Remove($Summary.dispatchDraftId)
    }
}

function Get-RevalidatedRunSummary {
    param([hashtable]$Summary, [string]$Binding = '')
    $fresh = Invoke-Describe @{
        requestId = $Summary.requestId; role = $Summary.role
        repositoryKey = $Summary.repositoryIdentity.key; pullRequestId = $Summary.prSnapshot.pullRequestId
    } -PassThru
    if ($fresh.capabilityPolicyDigest -cne $Summary.capabilityPolicyDigest -or
        $fresh.prStateFingerprint -cne $Summary.prStateFingerprint -or
        ($Binding -and $drafts[$fresh.dispatchDraftId].SchedulingBinding -cne $Binding)) {
        Remove-ScheduleDraft $fresh
        throw '[schedule-repreview-required] Target, source, configuration or permissions changed; preview again. Widening grants cannot be queued.'
    }
    return $fresh
}

function Invoke-PrepareRun {
    param([hashtable]$Request)
    Assert-ScheduleRequest $Request @('role', 'repositoryKey', 'pullRequestId', 'mode',
        'capabilityPolicyDigest', 'prStateFingerprint', 'operatorPrompt')
    if ($Request.mode -isnot [string] -or $Request.mode -cnotin @('replace', 'next') -or
        $Request.repositoryKey -isnot [string] -or $Request.repositoryKey.Length -gt 512 -or
        $Request.capabilityPolicyDigest -isnot [string] -or $Request.capabilityPolicyDigest -cnotmatch '^[0-9a-f]{64}$' -or
        $Request.prStateFingerprint -isnot [string] -or $Request.prStateFingerprint -cnotmatch '^[0-9a-f]{64}$' -or
        $Request.operatorPrompt -isnot [string]) { throw '[invalid-request] Invalid run preparation.' }
    $prompt = Test-AgentOperatorPrompt -Prompt $Request.operatorPrompt
    $summary = Invoke-Describe $Request -PassThru
    try {
        if ($summary.capabilityPolicyDigest -cne $Request.capabilityPolicyDigest -or
            $summary.prStateFingerprint -cne $Request.prStateFingerprint) {
            throw '[schedule-repreview-required] Preview again; target or permissions changed, or a widening grant cannot be queued.'
        }
        $key = Get-ManualTurnKey $summary.repositoryIdentity.key $summary.role
        if ($manualTurns.ContainsKey($key) -and $manualTurns[$key].Phase -cne 'running') {
            throw '[queue-full] This repository and role already has a pending manual turn.'
        }
        $conflict = Get-OwnedRunConflict $summary.repositoryIdentity.key $summary.role
        if (-not $conflict) { throw '[not-owner] No currently acquired conflicting authority belongs to this launcher.' }
        if ($runPreparations.Count -ge 16) { throw '[queue-full] Too many pending confirmations.' }
        $token = New-AgentWideningChallenge
        $expiry = [DateTime]::UtcNow.AddSeconds(60)
        $runPreparations[$token] = @{
            Summary = $summary; Binding = $drafts[$summary.dispatchDraftId].SchedulingBinding
            Conflict = $conflict; Mode = $Request.mode; Prompt = $prompt.Text; Expires = $expiry
        }
        Write-DispatchProtocolMessage @{
            schemaVersion = 1; requestId = $Request.requestId; operation = 'run-prepared'; schedulingVersion = 1
            scope = 'current-launcher'; confirmationToken = $token; expiresAtUtc = $expiry.ToString('o')
            role = $summary.role; repositoryKey = $summary.repositoryIdentity.key
            pullRequestId = $summary.prSnapshot.pullRequestId; mode = $Request.mode; conflict = $conflict
        }
    }
    catch { Remove-ScheduleDraft $summary; throw }
}

function Write-RunProgress {
    param([hashtable]$Turn, [string]$State, [string]$Code = '')
    if ($Turn.Progress -ceq $State -and $Turn.Code -ceq $Code) { return }
    $Turn.Progress = $State; $Turn.Code = $Code
    Write-DispatchProtocolMessage @{
        schemaVersion = 1; requestId = $Turn.RequestId; operation = 'run-progress'; schedulingVersion = 1
        queueId = $Turn.QueueId; state = $State; code = $Code
    }
}

function Invoke-ConfirmRun {
    param([hashtable]$Request)
    Assert-ScheduleRequest $Request @('confirmationToken', 'expectedWorkId', 'expectedGeneration')
    $token = $Request.confirmationToken
    if ($token -isnot [string] -or $token -cnotmatch '^[0-9a-f]{48}$' -or -not $runPreparations.ContainsKey($token)) {
        throw '[schedule-stale] Confirmation is unknown or consumed.'
    }
    $prepared = $runPreparations[$token]
    $runPreparations.Remove($token)
    try {
        if ([DateTime]::UtcNow -ge $prepared.Expires) { throw '[schedule-expired] Confirmation expired.' }
        $s = $prepared.Summary
        $key = Get-ManualTurnKey $s.repositoryIdentity.key $s.role
        if ($manualTurns.ContainsKey($key) -and $manualTurns[$key].Phase -cne 'running') {
            throw '[queue-full] A manual turn is already reserved.'
        }
        $current = Get-OwnedRunConflict $s.repositoryIdentity.key $s.role
        if (-not $current -or $Request.expectedWorkId -isnot [string] -or $Request.expectedGeneration -isnot [string] -or
            $Request.expectedWorkId -cne $prepared.Conflict.workId -or
            $Request.expectedGeneration -cne $prepared.Conflict.generation -or
            (Get-AgentCanonicalDigest $current) -cne (Get-AgentCanonicalDigest $prepared.Conflict)) {
            throw '[schedule-stale] Owned work changed; preview and confirm again.'
        }
        $predecessor = $null
        if ($current.kind -ceq 'manual') {
            if (-not $manualTurns.ContainsKey($key) -or $manualTurns[$key].DispatchId -cne $current.workId) {
                throw '[schedule-stale] The predecessor manual reservation changed.'
            }
            $predecessor = $manualTurns[$key]
            if (@(Get-OptionalMember $predecessor 'DeferredProgress').Count -ge 32) {
                throw '[queue-full] Too many outcomes are awaiting automatic resumption.'
            }
        }
        $fresh = Get-RevalidatedRunSummary $s $prepared.Binding
        Remove-ScheduleDraft $s
        $prepared.Summary = $fresh
        $queueId = [Guid]::NewGuid().ToString('D')
        $turn = @{
            QueueId = $queueId; RequestId = $Request.requestId; Summary = $fresh; Binding = $prepared.Binding
            Conflict = $current; Mode = $prepared.Mode; Prompt = $prepared.Prompt; Phase = 'pending'
            Expires = [DateTime]::UtcNow.AddSeconds($DraftLifetimeSeconds); Cancelled = $false
            Progress = ''; Code = ''; CancelSent = $false; CancelDeadline = $null; DispatchId = ''
            Predecessor = $predecessor; DeferredProgress = @()
        }
        # Closing admission precedes cancellation/yield. Only this broker can acknowledge
        # another automatic acquisition, so no unobserved successor can slip past this gate.
        $manualTurns[$key] = $turn
        Write-DispatchProtocolMessage @{
            schemaVersion = 1; requestId = $Request.requestId; operation = 'run-queued'; schedulingVersion = 1
            queueId = $queueId; mode = $turn.Mode
        }
        Write-RunProgress $turn queued
    }
    catch { Remove-ScheduleDraft $prepared.Summary; throw }
}

function Test-RunAuthorityAvailable {
    param([hashtable]$Summary, [int]$ConflictPullRequestId = 0)
    $execution = Get-AgentExecutionKey -RepositoryIdentity $Summary.repositoryIdentity `
        -PullRequestId $Summary.prSnapshot.pullRequestId -Role $Summary.role
    $context = Get-AgentDurableStateContext -DurableStateRoot $durableRoot `
        -RepositoryIdentity $Summary.repositoryIdentity -Role $Summary.role -Create
    $opened = [Collections.Generic.List[IO.FileStream]]::new()
    try {
        $paths = @((Join-Path $leaseRoot "$(Get-AgentSha256 $execution).lease"), $context.LockPath)
        if ($ConflictPullRequestId -gt 0 -and $ConflictPullRequestId -ne $Summary.prSnapshot.pullRequestId) {
            $prior = Get-AgentExecutionKey -RepositoryIdentity $Summary.repositoryIdentity `
                -PullRequestId $ConflictPullRequestId -Role $Summary.role
            $paths += Join-Path $leaseRoot "$(Get-AgentSha256 $prior).lease"
        }
        foreach ($path in $paths) {
            $opened.Add([IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None))
        }
        return $true
    }
    catch [IO.IOException] { return $false }
    finally { foreach ($stream in $opened) { $stream.Dispose() } }
}

function Complete-ManualTurn {
    param([string]$Key, [hashtable]$Turn)
    if ($Turn.Summary) { Remove-ScheduleDraft $Turn.Summary }
    $predecessor = Get-OptionalMember $Turn 'Predecessor'
    if ($predecessor) {
        # Retiring B must not retire A's still-live reservation, including the window
        # after A exits but before its authority release has been independently observed.
        Add-DeferredTurnProgress -Destination $predecessor -Source $Turn
        $Turn.Predecessor = $null
        $manualTurns[$Key] = $predecessor
        if ($Turn.QueueId) { Write-RunProgress $Turn waiting-authority predecessor-running }
        return
    }
    if ($automaticWorkers.ContainsKey($Turn.Summary.role)) {
        $worker = $automaticWorkers[$Turn.Summary.role]
        if ($worker.FailureCode) {
            $Turn.Phase = 'blocked'
            foreach ($progress in @(Get-TurnProgressRecords $Turn)) { Write-RunProgress $progress blocked $worker.FailureCode }
            return
        }
        if ($worker.ExitConfirmed -and $worker.Phase -ceq 'yielding') {
            try {
                Start-AutomaticWorker $worker.Spec
                $worker = $automaticWorkers[$Turn.Summary.role]
            }
            catch {
                $Turn.Phase = 'blocked'
                $code = if ($_.Exception.Message -match '^\[([a-z-]+)\]') { $Matches[1] } else { 'launch-failed' }
                if ($Turn.QueueId) { Write-RunProgress $Turn blocked $code }
                else { Write-Rejection $Turn.RequestId $code 'Automatic resumption failed; admission remains closed.' }
                return
            }
        }
        if (-not $worker.StartupAcknowledged) {
            $Turn.Phase = 'resuming'
            $Turn['ResumeWorkerId'] = $worker.Manifest.workerId
            foreach ($progress in @(Get-TurnProgressRecords $Turn)) { Write-RunProgress $progress waiting-authority automatic-starting }
            return
        }
    }
    $manualTurns.Remove($Key)
    foreach ($progress in @(Get-TurnProgressRecords $Turn)) { Write-RunProgress $progress resumed }
}

function Get-TurnProgressRecords {
    param([hashtable]$Turn)
    if ($Turn.QueueId) {
        @{ QueueId = $Turn.QueueId; RequestId = $Turn.RequestId; Progress = $Turn.Progress; Code = $Turn.Code }
    }
    foreach ($progress in @(Get-OptionalMember $Turn 'DeferredProgress')) {
        if ($progress) { $progress }
    }
}

function Add-DeferredTurnProgress {
    param([hashtable]$Destination, [hashtable]$Source)
    $records = @(@(Get-OptionalMember $Destination 'DeferredProgress') | Where-Object { $null -ne $_ })
    $records += @(Get-TurnProgressRecords $Source)
    $Destination['DeferredProgress'] = $records
}

function Invoke-CancelQueued {
    param([hashtable]$Request)
    Assert-ScheduleRequest $Request @('queueId')
    if ($Request.queueId -isnot [string] -or $Request.queueId -cnotmatch '^[0-9a-f-]{36}$') {
        throw '[invalid-request] Invalid queue ID.'
    }
    $entry = @($manualTurns.GetEnumerator() | Where-Object { $_.Value.QueueId -ceq $Request.queueId })
    if ($entry.Count -ne 1 -or $entry[0].Value.Phase -cne 'pending') {
        throw '[not-queued] This intent is not pending; cancel accepted work separately.'
    }
    $entry[0].Value.Cancelled = $true
    Write-DispatchProtocolMessage @{
        schemaVersion = 1; requestId = $Request.requestId; operation = 'queue-cancelled'; schedulingVersion = 1
        queueId = $Request.queueId
    }
}

function Update-ManualTurns {
    foreach ($token in @($runPreparations.Keys)) {
        if ([DateTime]::UtcNow -ge $runPreparations[$token].Expires) {
            Remove-ScheduleDraft $runPreparations[$token].Summary
            $runPreparations.Remove($token)
        }
    }
    foreach ($key in @($manualTurns.Keys)) {
        $turn = $manualTurns[$key]
        if ($turn.Phase -cin @('blocked', 'resuming')) { continue }
        if ($turn.Phase -ceq 'running') {
            if (-not $children.ContainsKey($turn.DispatchId)) {
                if (Test-RunAuthorityAvailable $turn.Summary) { Complete-ManualTurn $key $turn }
                elseif ($turn.QueueId) { Write-RunProgress $turn waiting-authority authority-contended }
            }
            continue
        }
        try {
            if ([DateTime]::UtcNow -ge $turn.Expires) {
                $turn.Cancelled = $true
                Write-RunProgress $turn blocked schedule-expired
            }
            if ($turn.Conflict.kind -ceq 'automatic') {
                $worker = $automaticWorkers[$turn.Summary.role]
                if ($worker.Manifest.workerId -cne $turn.Conflict.generation) { throw '[schedule-stale] Worker generation changed.' }
                if (-not $worker.ExitConfirmed) {
                    if ($turn.Cancelled -and -not $turn.CancelSent -and $worker.Phase -cne 'yielding') {
                        Complete-ManualTurn $key $turn
                        continue
                    }
                    if ($turn.Mode -ceq 'replace' -and -not $turn.CancelSent) {
                        $record = @{ operation = 'cancel'; workerId = $worker.Manifest.workerId; workId = $turn.Conflict.workId }
                        $cancel = @{ record = $record; proof = Get-AgentAttestationProof -SecretBytes $worker.Secret `
                            -Nonce $worker.Manifest.nonce -Digest (Get-AgentCanonicalDigest $record) }
                        $path = Join-Path $worker.Manifest.runtimeRoot 'cancel.json'
                        [IO.File]::WriteAllText("$path.new", (ConvertTo-AgentCanonicalJson $cancel), $utf8)
                        [IO.File]::Move("$path.new", $path, $true)
                        $turn.CancelSent = $true; $turn.CancelDeadline = [DateTime]::UtcNow.AddSeconds(5)
                        $worker.ExpectedExit = $true
                        Write-RunProgress $turn quiescing
                    }
                    else { Write-RunProgress $turn waiting-authority }
                    if ($turn.CancelSent -and [DateTime]::UtcNow -ge $turn.CancelDeadline) {
                        if (-not (Stop-AgentProcessContainment $worker.Containment $worker.Child.Process)) {
                            $turn.Phase = 'blocked'
                            Write-RunProgress $turn blocked termination-failed
                            continue
                        }
                        $worker.Phase = 'yielding'
                    }
                    continue
                }
            }
            elseif ($children.ContainsKey($turn.Conflict.workId)) {
                if ($turn.Cancelled) { Complete-ManualTurn $key $turn; continue }
                if ($turn.Mode -ceq 'replace' -and -not $turn.CancelSent) {
                    Write-RunProgress $turn quiescing
                    $turn.CancelSent = $true
                    Stop-BrokerChild $turn.Conflict.workId $turn.RequestId
                    if ($children.ContainsKey($turn.Conflict.workId)) {
                        $turn.Phase = 'blocked'
                        Write-RunProgress $turn blocked termination-failed
                    }
                }
                else { Write-RunProgress $turn waiting-authority }
                continue
            }
            if ($turn.Cancelled) { Complete-ManualTurn $key $turn; continue }
            if (-not (Test-RunAuthorityAvailable $turn.Summary -ConflictPullRequestId $turn.Conflict.pullRequestId)) {
                Write-RunProgress $turn waiting-authority
                continue
            }
            Write-RunProgress $turn revalidating
            $fresh = Get-RevalidatedRunSummary $turn.Summary $turn.Binding
            Remove-ScheduleDraft $turn.Summary
            $turn.Summary = $fresh
            # A cancel/EOF that arrived during bounded provider revalidation wins over
            # admission. The main loop services the buffered input before another turn.
            if (Test-BrokerStartupInputPending) { continue }
            if ($turn.Predecessor) {
                Add-DeferredTurnProgress -Destination $turn -Source $turn.Predecessor
                $turn.Predecessor = $null
            }
            Invoke-Dispatch @{
                schemaVersion = 1; requestId = $turn.RequestId; role = $fresh.role
                repositoryKey = $fresh.repositoryIdentity.key; pullRequestId = $fresh.prSnapshot.pullRequestId
                dispatchDraftId = $fresh.dispatchDraftId; capabilityPolicyDigest = $fresh.capabilityPolicyDigest
                prStateFingerprint = $fresh.prStateFingerprint; operatorPrompt = $turn.Prompt
            } -ScheduledTurn $turn
        }
        catch {
            $code = if ($_.Exception.Message -match '^\[([a-z-]+)\]') { $Matches[1] } else { 'launch-failed' }
            Write-RunProgress $turn blocked $code
            if ($code -ceq 'termination-failed') { $turn.Phase = 'blocked' }
            else { Complete-ManualTurn $key $turn }
        }
    }
}

function Invoke-Dispatch {
    param([hashtable]$Request, [hashtable]$ScheduledTurn)
    if (-not $launcherControl -or $ScheduledTurn) {
        Invoke-DispatchCore $Request -Turn $ScheduledTurn
        return
    }
    $draftId = [string](Get-OptionalMember $Request 'dispatchDraftId')
    if (-not $drafts.ContainsKey($draftId)) { throw '[invalid-request] Unknown dispatch draft.' }
    $draft = $drafts[$draftId]
    $key = Get-ManualTurnKey $draft.RepositoryIdentity.key $draft.Role
    if ($manualTurns.ContainsKey($key)) { throw '[already-running] A manual turn is already reserved.' }
    if (Get-OwnedRunConflict $draft.RepositoryIdentity.key $draft.Role) {
        # This refusal consumes the draft too; busy scheduling deliberately binds intent, not
        # a retry of an already-used dispatch authorization.
        $draft.Consumed = $true
        throw '[already-running] state-contended'
    }
    $turn = @{
        QueueId = ''; RequestId = $Request.requestId; Phase = 'running'; DispatchId = ''
        Summary = @{ dispatchDraftId = $draftId; repositoryIdentity = $draft.RepositoryIdentity
            role = $draft.Role; prSnapshot = $draft.PrSnapshot }
    }
    $manualTurns[$key] = $turn
    try { Invoke-DispatchCore $Request -Turn $turn }
    catch {
        if (@($children.Values | Where-Object { $_.DraftId -ceq $draftId }).Count -gt 0) { $turn.Phase = 'blocked' }
        else { Complete-ManualTurn $key $turn }
        throw
    }
}

function Invoke-DispatchCore {
    param([hashtable]$Request, [hashtable]$Turn)
    $draftId = [string](Get-OptionalMember $Request 'dispatchDraftId')
    $parsed = [Guid]::Empty
    if (-not [Guid]::TryParseExact($draftId, 'D', [ref]$parsed) -or -not $drafts.ContainsKey($draftId)) {
        throw '[invalid-request] dispatchDraftId is unknown or malformed.'
    }
    $draft = $drafts[$draftId]
    if ($draft.Consumed) { throw '[invalid-request] dispatchDraftId has already been consumed.' }
    $draft.Consumed = $true
    if (([DateTime]::UtcNow - $draft.CreatedAt).TotalSeconds -gt $DraftLifetimeSeconds) {
        throw '[invalid-request] dispatchDraftId has expired.'
    }
    # issue #114: terminal ceiling recheck at the one boundary that actually launches a child. The
    # draft's bound policy is re-derived from the descriptor on every describe, so this can only
    # fire if the policy was widened after the draft was bound -- it must never reach a child argv.
    $dispatchAbsoluteDenies = @($draft.RoleDescriptor.absoluteDenies)
    if (@($draft.Policy.capabilities | Where-Object { $dispatchAbsoluteDenies -ccontains $_ }).Count -gt 0) {
        throw '[role-not-allowed] The requested dispatch includes a capability this launch absolutely denies.'
    }
    foreach ($binding in @(
            @('role', $draft.Role), @('pullRequestId', $draft.PullRequestId),
            @('repositoryKey', $draft.RepositoryIdentity.key),
            @('capabilityPolicyDigest', $draft.PolicyDigest), @('prStateFingerprint', $draft.PrFingerprint))) {
        if ([string]$Request[$binding[0]] -cne [string]$binding[1]) { throw '[invalid-request] Dispatch binding does not match its draft.' }
    }
    $snapshotBytes = [IO.File]::ReadAllBytes($draft.Snapshot.SnapshotPath)
    $snapshotHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($snapshotBytes)).ToLowerInvariant()
    if ($snapshotBytes.Length -ne $draft.Snapshot.SnapshotLength -or $snapshotHash -cne $draft.Snapshot.SnapshotSha256) {
        throw '[policy-changed] Config snapshot changed after describe.'
    }
    $snapshotRoleDescriptor = @{} + $draft.RoleDescriptor
    $snapshotRoleDescriptor.configFile = $draft.Snapshot.SnapshotPath
    $snapshotRoleDescriptor.configRoot = Split-Path $draft.Snapshot.SnapshotPath -Parent
    $resolvedProvider = Resolve-BrokerProviderSnapshot -RoleDescriptor $snapshotRoleDescriptor -Request @{
        repositoryKey = $draft.RepositoryIdentity.key
    } -PullRequestId $draft.PullRequestId
    $provider = $resolvedProvider.Provider
    try {
        $identity = $resolvedProvider.Identity
        $livePr = $resolvedProvider.PullRequest
        if ([string]$livePr.sourceCommit -cne [string]$draft.PrSnapshot.sourceCommit -or
            [string]$livePr.sourceRef -cne [string]$draft.PrSnapshot.sourceRef) { throw '[source-changed] Pull request source changed.' }
        $liveFingerprint = Get-AgentCanonicalDigest ([ordered]@{
                schemaVersion = 1; repositoryKey = $identity.key; pullRequestId = $draft.PullRequestId
                sourceCommit = $livePr.sourceCommit; sourceRef = $livePr.sourceRef; targetRef = $livePr.targetRef
                active = $livePr.active; draft = $livePr.draft; author = $livePr.author
            })
        if ($liveFingerprint -cne $draft.PrFingerprint) { throw '[pr-state-changed] Pull request state changed.' }
    }
    finally { if ($provider.Session) { Close-AgentMcpSession $provider.Session } }

    # issue #105 PR4: dispatch-time revalidation of a minted widening grant. The mint step (§
    # Invoke-ConfirmWideningMint) is in-memory only -- this is the FIRST point a grant can be acted
    # on, so it is re-verified in full, fresh, right before the sealed artifact/child are created.
    $grantCapability = if ($draft.Widening -and $draft.Widening.Stage -ceq 'minted') { $draft.Widening.Capability } else { $null }
    if ($grantCapability) {
        # issue #105 final headless-broker bypass fix: $interactiveWideningAvailable is invariant
        # for the life of this broker process, so a minted grant can only ever exist here if it
        # was already true throughout describe-widening/confirm-widening-preview/-mint above --
        # this is defense-in-depth, never reachable through the normal request sequence, but
        # dispatch of an already-minted grant must still independently require it rather than
        # trust that the earlier gates were never bypassed by a future code change.
        if (-not $interactiveWideningAvailable) {
            $draft.Widening = $null; $draft.WideningGeneration++
            throw '[widening-interactive-required] Interactive widening requires a broker process launched by the trusted Dashboard.'
        }
        if ([DateTime]::UtcNow -ge $draft.Widening.GrantExpiresAtUtc) { throw '[grant-invalidated] Widening grant has expired.' }
        # issue #105 PR4 CRITICAL-1: recheck the kill switch at dispatch preflight too (not only at
        # child startup) -- an operator who flips it on any time after mint, even before the child
        # is ever launched, must have the grant invalidated and dispatch rejected, not silently
        # honored just because the mint-time check already passed.
        $killSwitchLock = Enter-AgentCapabilityOverrideLock -RepositoryRoot $draft.RoleDescriptor.repositoryRoot -TimeoutMilliseconds 2000
        if (-not $killSwitchLock.Acquired) { throw "[already-running] $($killSwitchLock.Reason)" }
        try {
            $dispatchKillSwitchState = Get-AgentCapabilityOverrideKillSwitchState -RepositoryRoot $draft.RoleDescriptor.repositoryRoot
        }
        finally { Exit-AgentLock $killSwitchLock.Stream }
        if ($dispatchKillSwitchState.Active) {
            $draft.Widening = $null; $draft.WideningGeneration++
            throw '[grant-invalidated] Capability-override kill switch is active; the widening grant has been invalidated.'
        }
        $liveDelegationPolicy = Get-AgentDelegationPolicyOrThrow -ToolkitRoot $toolkitRoot
        if ($liveDelegationPolicy.PathHash -cne $draft.Widening.DelegationPolicyPathHash -or
            $liveDelegationPolicy.ContentSha256 -cne $draft.Widening.DelegationPolicyContentSha256 -or
            -not (Test-AgentDelegationAllows -Policy $liveDelegationPolicy -Role $draft.Role -Capability $grantCapability -RepositoryKey $identity.key)) {
            throw '[grant-invalidated] Delegation policy changed since the grant was minted.'
        }
        # issue #105 PR4 requirement 10: reassert the SAME two dispatch-blocking conditions
        # mint-time already checked, live, right before launch -- narrowing/override state can
        # change in the window between mint and dispatch. Shares Get-DraftWideningCandidate's
        # single fresh, lock-held resolution so current/widened can never disagree with what
        # describe-widening/confirm-widening-mint themselves would compute right now.
        $dispatchCandidate = Get-DraftWideningCandidate -Draft $draft -Capability $grantCapability
        $dispatchDiff = Resolve-AgentWideningEffectiveDiff -Current $dispatchCandidate.Current -Widened $dispatchCandidate.Widened -Role $draft.Role -GrantCapability $grantCapability
        if (-not $dispatchDiff.pairedCapabilityActive) {
            $draft.Widening = $null; $draft.WideningGeneration++
            throw "[grant-invalidated] $($dispatchDiff.pairedCapability) is no longer active; the widening grant has been invalidated."
        }
        if ($draft.Role -eq 'review-handler' -and $grantCapability -ceq 'EnableAutoComplete') {
            $handlerDurableContext = Get-AgentDurableStateContext -DurableStateRoot $durableRoot -RepositoryIdentity $identity -Role review-handler
            $handledStateSnapshot = Get-AgentDurableRecordsSnapshot -Context $handlerDurableContext
            if (Test-AgentAutoCompleteGrantWouldBeNoOp -HandledState $handledStateSnapshot -PullRequestId $draft.PullRequestId) {
                throw '[grant-noop] Forced redispatch already has prior delivery state; the auto-complete grant would be a no-op.'
            }
        }
    }

    $dispatchId = [Guid]::NewGuid().ToString('D')
    $promptPath = Publish-ProtectedPrompt $draft ([string]$Request.operatorPrompt)
    $pipeName = New-AgentPipeName
    $pipe = [IO.Pipes.NamedPipeServerStream]::new($pipeName, [IO.Pipes.PipeDirection]::InOut, 1,
        [IO.Pipes.PipeTransmissionMode]::Byte,
        [IO.Pipes.PipeOptions]::Asynchronous -bor [IO.Pipes.PipeOptions]::CurrentUserOnly)
    $eventDir = Join-Path (Join-Path (Join-Path $stateRoot 'logs') 'events') $draft.Role
    New-Item -ItemType Directory -Path $eventDir -Force | Out-Null
    $manifestPath = Join-Path $draft.Snapshot.RuntimeRoot 'dispatch-manifest.json'
    $cancellationNonce = New-AgentNonce
    $draft['CancellationNonce'] = $cancellationNonce
    # issue #105 PR4 CRITICAL-2 hardening: mint the ephemeral, broker-only attestation secret and
    # anonymous-pipe channel for THIS dispatch attempt. Computed from the broker's own in-memory
    # draft/grant state, never from anything the manifest will later echo back -- the child
    # independently re-derives the identical fields from its own live state
    # (Enter-AgentManualDispatchStartup) and the two digests must match exactly.
    $attestationSecret = New-AgentBrokerAttestationSecret
    $attestationPipe = [IO.Pipes.AnonymousPipeServerStream]::new([IO.Pipes.PipeDirection]::Out, [IO.HandleInheritability]::Inheritable)
    $attestationWorktreeId = Get-AgentWorktreeIdentity -RepositoryRoot $draft.RoleDescriptor.repositoryRoot
    $brokerAttestationDigest = Get-AgentAttestationDigest -DispatchId $dispatchId -Role $draft.Role `
        -RepositoryKey $identity.key -WorktreeId $attestationWorktreeId -PullRequestId $draft.PullRequestId `
        -SourceCommit $draft.PrSnapshot.sourceCommit -CapabilityPolicyDigest $draft.PolicyDigest `
        -GrantCapability $grantCapability `
        -GrantNonce $(if ($grantCapability) { $draft.Widening.GrantNonce } else { $null }) `
        -GrantExpiresAtUtc $(if ($grantCapability) { ConvertTo-AgentCanonicalEpochSeconds $draft.Widening.GrantExpiresAtUtc } else { $null })
    if ($grantCapability) {
        # issue #105 PR4: seal the grant SELECTION into the child's own runtime root -- a
        # selection, never an authority (ANT-2); the child independently re-derives and re-verifies
        # every field below from its own live state before ever acting on it (§ Enter-
        # AgentManualDispatchStartup).
        [void](New-AgentWideningGrantArtifact -RuntimeRoot $draft.Snapshot.RuntimeRoot -DraftId $draftId -DispatchId $dispatchId `
                -Capability $grantCapability -Role $draft.Role -RepositoryKey $identity.key `
                -WorktreeId (Get-AgentWorktreeIdentity -RepositoryRoot $draft.RoleDescriptor.repositoryRoot) `
                -PullRequestId $draft.PullRequestId -SourceCommit $draft.PrSnapshot.sourceCommit `
                -PolicyPathHash $draft.Widening.DelegationPolicyPathHash -PolicyContentSha256 $draft.Widening.DelegationPolicyContentSha256 `
                -GrantNonce $draft.Widening.GrantNonce -ExpiresAtUtc (ConvertTo-AgentCanonicalEpochSeconds $draft.Widening.GrantExpiresAtUtc))
    }
    $manifest = [ordered]@{
        schemaVersion = 1; dispatchId = $dispatchId; role = $draft.Role
        repositoryKey = $identity.key; pullRequestId = $draft.PullRequestId
        capabilityPolicyDigest = $draft.PolicyDigest; prStateFingerprint = $draft.PrFingerprint
        policy = $draft.Policy; runtimeRoot = $draft.Snapshot.RuntimeRoot
        dispatchDraftId = $draftId; grantCapability = $grantCapability
        operatorPromptPath = $promptPath; startupPipe = $pipeName; eventLogDirectory = $eventDir
        prStateFingerprintSourceCommit = $draft.PrSnapshot.sourceCommit
        cancellationNonce = $cancellationNonce
        cancellationRequestPath = (Join-Path $draft.Snapshot.RuntimeRoot 'cancel.requested.json')
        cancellationAcknowledgementPath = (Join-Path $draft.Snapshot.RuntimeRoot 'cancel.acknowledged.json')
        # issue #105 PR5 (broker-issuer anchor): every value below is derived from THIS broker's
        # own live process/trusted descriptor -- computed once at script startup, never from
        # $Request/$draft -- so Assert-AgentBrokerProcessAnchor (child side) can bind this exact
        # dispatch to a real, verified broker ancestor instead of trusting the manifest alone.
        brokerProcessId = $PID; brokerProcessStartIdentity = $brokerProcessStartIdentity
        brokerDescriptorPath = $descriptorFullPath; brokerDescriptorDigest = $descriptorDigest
        brokerScriptSha256 = $brokerScriptSha256
    }
    [IO.File]::WriteAllText($manifestPath, (ConvertTo-AgentCanonicalJson $manifest), [Text.UTF8Encoding]::new($false))
    # issue #105 PR4 requirement 6: -ForceAnalysis is omitted ONLY for a reviewer's valid
    # vote-grant dispatch -- forcing an already-reviewed PR's analysis while a vote is granted risks
    # a duplicate/stale-analysis vote. Every other combination (unwidened reviewer, any
    # review-handler dispatch including an auto-complete grant) keeps -ForceAnalysis exactly as
    # before, so Start-ReviewHandlerAgent.ps1's own $forcedRedispatchReadOnly safety valve is
    # unaffected -- see the grant-noop preflight above, which is what actually protects that path.
    $includeForceAnalysis = -not ($draft.Role -eq 'reviewer' -and $grantCapability -ceq 'EnableApprovalVote')
    $args = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', [string]$expectedRoleScripts[$draft.Role],
        '-ConfigFile', $draft.Snapshot.SnapshotPath, '-RepoPath', [string]$draft.RoleDescriptor.repositoryRoot,
        '-StateDir', (Join-Path $draft.Snapshot.RuntimeRoot 'agent'),
        '-EventLogDirectory', $eventDir,
        '-DurableStateRoot', $durableRoot, '-LeaseRoot', $leaseRoot, '-OperatorAlias', [string]$descriptor.operatorAlias,
        '-PullRequestId', [string]$draft.PullRequestId, '-Once')
    if ($includeForceAnalysis) { $args += '-ForceAnalysis' }
    $args += @('-OutputMode', 'Json', '-ManualDispatchManifest', $manifestPath)
    # An explicitly selected manual PR may belong to the operator; automatic scans keep their default.
    if ($draft.Role -eq 'reviewer') { $args += '-IncludeOwnPullRequests' }
    foreach ($capability in @($draft.Policy.capabilities)) {
        $args += "-$capability"
    }
    $args += @(Get-ManualWrapperNotificationArguments -Role $draft.Role -RoleDescriptor $draft.RoleDescriptor)
    $diagnostics = Join-Path $draft.Snapshot.Root 'diagnostics'
    # issue #105 PR5 requirement 7: everything from child creation through the pipe write/flush is
    # its own try/catch so a failure ANYWHERE in this sequence (e.g. the child executable fails to
    # start, or the pipe write fails because the child never even reached the point of inheriting
    # the handle) still disposes attestationPipe and clears attestationSecret -- previously a
    # failure here left both leaked until process exit (known limitation, now closed): neither was
    # covered by the try/finally that only starts below, once the child is already known to exist.
    $child = $null
    $containment = $null
    try {
        $child = New-AgentRedirectedProcess -FilePath (Resolve-AgentPwshPath) -ArgumentList $args `
            -StandardOutputPath (Join-Path $diagnostics 'stdout.log') -StandardErrorPath (Join-Path $diagnostics 'stderr.log') `
            -WorkingDirectory $toolkitRoot `
            -AdditionalEnvironmentVariables @{ DEVPILOT_BROKER_ATTESTATION_HANDLE = $attestationPipe.GetClientHandleAsString() }
        # The broker's own copy of the CLIENT-side handle must be released immediately once it has
        # been duplicated into the child at process-creation time -- and only a process the OS
        # itself handed this exact inherited handle to can ever open it; a forged manifest plus a
        # same-named fake pipe can never obtain it. The early child guard waits for these
        # bytes before provider setup, so install containment before releasing that barrier.
        $attestationPipe.DisposeLocalCopyOfClientHandle()
        $containment = New-AgentProcessContainment -Process $child.Process
        $attestationPipe.Write($attestationSecret, 0, $attestationSecret.Length)
        $attestationPipe.Flush()
    }
    catch {
        $attestationPipe.Dispose()
        [Array]::Clear($attestationSecret, 0, $attestationSecret.Length)
        if ($grantCapability) { Remove-AgentWideningGrantArtifact -RuntimeRoot $draft.Snapshot.RuntimeRoot }
        if ($draft['PromptGuard']) { $draft['PromptGuard'].Dispose(); $draft['PromptGuard'] = $null }
        Remove-Item -LiteralPath $promptPath -Force -ErrorAction SilentlyContinue
        if ($child) {
            $terminated = if ($containment) { Stop-AgentProcessContainment $containment $child.Process }
            else { Stop-ProcessTree $child.Process; $child.Process.WaitForExit(5000) }
            if (-not $terminated) {
                $children[$dispatchId] = @{
                    Child = $child; RequestId = [string]$Request.requestId; Pipe = $pipe
                    Draft = $draft; DraftId = $draftId; Containment = $containment; StartupFailed = $true
                }
                throw '[termination-failed] Early startup cleanup could not confirm child exit.'
            }
            [void](Complete-AgentRedirectedProcess $child)
        }
        Close-AgentProcessContainment $containment
        $pipe.Dispose()
        throw
    }
    $completionResult = $null
    try {
        if (-not $IsWindows -and $draft.ContainsKey('GuardianToken') -and $draft['GuardianToken']) {
            $registration = Join-Path $draft.Snapshot.RuntimeRoot "guardian-$($draft['GuardianToken']).json"
            $guardianRecord = Get-Content -LiteralPath $registration -Raw -Encoding UTF8 |
                ConvertFrom-Json -AsHashtable -ErrorAction Stop
            $guardianRecord['childProcessId'] = $child.Process.Id
            $guardianRecord['childLeaderStartIdentity'] = $containment.LeaderStartIdentity
            $registrationTemp = "$registration.new"
            [IO.File]::WriteAllText($registrationTemp, (ConvertTo-AgentCanonicalJson $guardianRecord), [Text.UTF8Encoding]::new($false))
            [IO.File]::SetUnixFileMode($registrationTemp, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite)
            [IO.File]::Move($registrationTemp, $registration, $true)
        }
        $connect = $pipe.WaitForConnectionAsync()
        $connectDeadline = [DateTime]::UtcNow.AddSeconds(20)
        while (-not $connect.IsCompleted) {
            $child.Process.Refresh()
            if ($child.Process.HasExited) {
                $completionResult = Complete-AgentRedirectedProcess $child
                throw "[launch-failed] Child exited before readiness (exit $($completionResult.ExitCode)): $($completionResult.SafeErrorTail)"
            }
            if ([DateTime]::UtcNow -ge $connectDeadline) {
                throw '[launch-failed] Child readiness timed out.'
            }
            Start-Sleep -Milliseconds 25
        }
        $connect.GetAwaiter().GetResult()
        $reader = [IO.StreamReader]::new($pipe, $utf8, $false, 1024, $true)
        $writer = [IO.StreamWriter]::new($pipe, [Text.UTF8Encoding]::new($false), 1024, $true)
        $writer.AutoFlush = $true
        $readyTask = $reader.ReadLineAsync()
        $readyDeadline = [DateTime]::UtcNow.AddSeconds(20)
        while (-not $readyTask.IsCompleted) {
            $child.Process.Refresh()
            if ($child.Process.HasExited) {
                $completionResult = Complete-AgentRedirectedProcess $child
                throw "[launch-failed] Child exited during readiness (exit $($completionResult.ExitCode)): $($completionResult.SafeErrorTail)"
            }
            if ([DateTime]::UtcNow -ge $readyDeadline) {
                throw '[launch-failed] Child readiness timed out.'
            }
            Start-Sleep -Milliseconds 25
        }
        $ready = $readyTask.Result | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ([string]$ready.operation -ceq 'rejected') {
            if ([string]$ready.dispatchId -cne $dispatchId) {
                throw '[launch-failed] Child rejection identity mismatch.'
            }
            $startupCode = [string](Get-OptionalMember $ready 'code')
            if ($startupCode -notin @('already-running', 'delivery-pending', 'grant-invalidated', 'grant-noop')) {
                $startupCode = 'launch-failed'
            }
            $startupDetail = [string](Get-OptionalMember $ready 'detail')
            if ($startupCode -eq 'already-running' -and
                $startupDetail -notin @('lease-contended', 'state-contended')) {
                $startupDetail = 'authority-contended'
            }
            throw "[$startupCode] $startupDetail"
        }
        if ([string]$ready.operation -cne 'ready' -or [string]$ready.dispatchId -cne $dispatchId -or
            [int]$ready.processId -ne $child.Process.Id) { throw '[launch-failed] Child readiness identity mismatch.' }
        $readyCapabilities = @(Get-OptionalMember $ready 'boundCapabilities')
        $readyDenies = @(Get-OptionalMember $ready 'enforcedDenies')
        if ((ConvertTo-AgentCanonicalJson @($readyCapabilities | Sort-Object -Unique)) -cne
                (ConvertTo-AgentCanonicalJson @($draft.Policy.capabilities | Sort-Object -Unique)) -or
            (ConvertTo-AgentCanonicalJson @($readyDenies | Sort-Object -Unique)) -cne
                (ConvertTo-AgentCanonicalJson @($draft.Policy.mandatoryDenies | Sort-Object -Unique))) {
            throw '[launch-failed] Child capability attestation does not match the dispatch policy.'
        }
        # issue #105 PR4 CRITICAL-2 hardening: the broker-origin attestation is the one check that
        # a caller-authored manifest/artifact plus a same-named fake pipe cannot satisfy. The child
        # can only have produced a valid attestationProof if it actually read SecretBytes -- which
        # never left this broker process except through the anonymous-pipe handle inherited by the
        # exact child this broker itself spawned above. attestationDigest is recomputed here from
        # the broker's OWN in-memory draft/grant state (never trusted from the child's message) and
        # must match exactly before the proof is even considered.
        $readyAttestationNonce = [string](Get-OptionalMember $ready 'attestationNonce')
        $readyAttestationDigest = [string](Get-OptionalMember $ready 'attestationDigest')
        $readyAttestationProof = [string](Get-OptionalMember $ready 'attestationProof')
        $expectedAttestationProof = Get-AgentAttestationProof -SecretBytes $attestationSecret -Nonce $readyAttestationNonce -Digest $brokerAttestationDigest
        if ($readyAttestationDigest -cne $brokerAttestationDigest -or $readyAttestationProof -cne $expectedAttestationProof) {
            throw '[broker-attestation-failed] Child broker-origin attestation could not be verified.'
        }
        $eventPath = [IO.Path]::GetFullPath([string]$ready.eventLogPath)
        if (-not (Test-AgentPathWithin -Path $eventPath -Root $eventDir) -or
            [IO.Path]::GetExtension($eventPath) -cne '.jsonl') {
            throw '[launch-failed] Child event path escaped the canonical log directory.'
        }
        if ($draft.ContainsKey('PromptGuard') -and $draft['PromptGuard']) {
            $draft['PromptGuard'].Dispose()
            $draft['PromptGuard'] = $null
        }
        if (Test-Path -LiteralPath $promptPath) { throw '[launch-failed] Child did not remove the operator prompt.' }
        if ($Turn -and $Turn.QueueId -and (Test-BrokerStartupInputPending)) {
            throw '[schedule-interrupted] Dashboard input interrupted queued startup; preview and confirm again.'
        }
        $writer.WriteLine((ConvertTo-AgentCanonicalJson ([ordered]@{
                    schemaVersion = 1; operation = 'proceed'; dispatchId = $dispatchId
                })))
        if ($grantCapability) {
            # issue #105 PR4: the handshake concluded successfully -- the sealed grant-selection
            # artifact has done its job (the child already independently re-verified it under its
            # own capability-override lock before sending ready) and must not linger for the
            # remaining lifetime of the running child.
            Remove-AgentWideningGrantArtifact -RuntimeRoot $draft.Snapshot.RuntimeRoot
        }
        $attestationPipe.Dispose()
        [Array]::Clear($attestationSecret, 0, $attestationSecret.Length)
        $children[$dispatchId] = @{
            Child = $child; RequestId = [string]$Request.requestId; Pipe = $pipe
            Draft = $draft; DraftId = $draftId; Containment = $containment
        }
        $accepted = @{
            schemaVersion = 1; requestId = [string]$Request.requestId; operation = 'accepted'
            dispatchId = $dispatchId; repositoryIdentity = $identity; pullRequestId = $draft.PullRequestId
            role = $draft.Role; capabilityPolicyDigest = $draft.PolicyDigest
            prStateFingerprint = $draft.PrFingerprint; childProcessId = $child.Process.Id; eventLogPath = $eventPath
        }
        if ($Turn) {
            $Turn.Phase = 'running'; $Turn.DispatchId = $dispatchId
            if ($Turn.QueueId) { $accepted.queueId = $Turn.QueueId }
        }
        Write-DispatchProtocolMessage $accepted
    }
    catch {
        $startupError = $_
        $terminated = if ($containment) { Stop-AgentProcessContainment $containment $child.Process }
        else { Stop-ProcessTree $child.Process; $child.Process.WaitForExit(5000) }
        $attestationPipe.Dispose()
        [Array]::Clear($attestationSecret, 0, $attestationSecret.Length)
        if ($grantCapability) { Remove-AgentWideningGrantArtifact -RuntimeRoot $draft.Snapshot.RuntimeRoot }
        if ($draft['PromptGuard']) { $draft['PromptGuard'].Dispose(); $draft['PromptGuard'] = $null }
        Remove-Item -LiteralPath $promptPath -Force -ErrorAction SilentlyContinue
        if (-not $terminated) {
            # Keep ownership and runtime files until the tree really exits; cleanup results
            # must never become protocol output or authorize deleting a live child's state.
            $children[$dispatchId] = @{
                Child = $child; RequestId = [string]$Request.requestId; Pipe = $pipe
                Draft = $draft; DraftId = $draftId; Containment = $containment; StartupFailed = $true
            }
            throw "[termination-failed] Startup cleanup could not confirm child exit. Original startup error: $($startupError.Exception.Message)"
        }
        if (-not $completionResult) { [void](Complete-AgentRedirectedProcess $child) }
        Close-AgentProcessContainment $containment
        $pipe.Dispose()
        throw
    }
}

function Complete-ExitedChildren {
    foreach ($id in @($children.Keys)) {
        $entry = $children[$id]
        $entry.Child.Process.Refresh()
        if (-not $entry.Child.Process.HasExited) { continue }
        if ($entry.Containment -and -not (Test-AgentProcessContainmentExited -Containment $entry.Containment -Process $entry.Child.Process)) {
            continue
        }
        $result = Complete-AgentRedirectedProcess $entry.Child
        $entry.Pipe.Dispose()
        Close-AgentProcessContainment $entry.Containment
        if (-not $entry.ContainsKey('StartupFailed')) {
            Write-DispatchProtocolMessage @{
                schemaVersion = 1; requestId = $entry.RequestId; operation = 'completed'
                dispatchId = $id; exitCode = $result.ExitCode
            }
        }
        $children.Remove($id)
        Remove-DraftResidue $entry.Draft
        $drafts.Remove([string]$entry.DraftId)
    }
}

function Stop-BrokerChild {
    param([string]$DispatchId, [string]$RequestId, [switch]$BrokerShutdown)
    if (-not $children.ContainsKey($DispatchId)) { Write-Rejection $RequestId 'not-owner'; return }
    $entry = $children[$DispatchId]
    $cancelPath = Join-Path ([string]$entry.Draft.Snapshot.RuntimeRoot) 'cancel.requested.json'
    $cancelAckPath = Join-Path ([string]$entry.Draft.Snapshot.RuntimeRoot) 'cancel.acknowledged.json'
    $cancelRequest = [ordered]@{
        schemaVersion = 1; operation = 'cancel'; dispatchId = $DispatchId
        nonce = [string]$entry.Draft.CancellationNonce
    }
    [IO.File]::WriteAllText($cancelPath, (ConvertTo-AgentCanonicalJson $cancelRequest), [Text.UTF8Encoding]::new($false))
    if (-not $IsWindows) {
        [IO.File]::SetUnixFileMode($cancelPath,
            [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite)
    }
    [void]$entry.Child.Process.WaitForExit(5000)
    $treeExited = if ($entry.Containment) {
        Test-AgentProcessContainmentExited -Containment $entry.Containment -Process $entry.Child.Process
    }
    else { $entry.Child.Process.HasExited }
    $cooperative = $false
    $acknowledgementPresent = Test-Path -LiteralPath $cancelAckPath -PathType Leaf
    if ($treeExited -and $acknowledgementPresent) {
        try {
            [void](Assert-AgentTrustedFile -Path $cancelAckPath `
                -AllowedRoot ([string]$entry.Draft.Snapshot.RuntimeRoot) -Private)
            $ack = Get-Content -LiteralPath $cancelAckPath -Raw -Encoding UTF8 |
                ConvertFrom-Json -AsHashtable -Depth 10 -ErrorAction Stop
            $cooperative = (
                [int]$ack.schemaVersion -eq 1 -and
                [string]$ack.operation -ceq 'cancel-acknowledged' -and
                [string]$ack.dispatchId -ceq $DispatchId -and
                [string]$ack.nonce -ceq [string]$entry.Draft.CancellationNonce -and
                [int]$ack.processId -eq $entry.Child.Process.Id)
        }
        catch [Management.Automation.RuntimeException] {
            Write-Warning "Cancellation acknowledgement was rejected; forcing containment: $($_.Exception.Message)"
        }
        catch [IO.IOException] {
            Write-Warning "Cancellation acknowledgement could not be read; forcing containment: $($_.Exception.Message)"
        }
        catch [UnauthorizedAccessException] {
            Write-Warning "Cancellation acknowledgement access was denied; forcing containment: $($_.Exception.Message)"
        }
    }
    $graceOutcome = Get-AgentCancellationOutcome `
        -AcknowledgementPresent $acknowledgementPresent `
        -AuthenticatedAcknowledgement $cooperative `
        -TreeExitedDuringGrace $treeExited `
        -ForcedContainmentSucceeded $false
    if ($graceOutcome.Result -eq 'completed') {
        $authorityAvailable = Test-RunAuthorityAvailable @{
            repositoryIdentity = $entry.Draft.RepositoryIdentity; prSnapshot = $entry.Draft.PrSnapshot; role = $entry.Draft.Role
        }
        $natural = Complete-AgentRedirectedProcess $entry.Child
        Close-AgentProcessContainment $entry.Containment
        $entry.Pipe.Dispose()
        $children.Remove($DispatchId)
        Remove-DraftResidue $entry.Draft
        $drafts.Remove([string]$entry.DraftId)
        Write-DispatchProtocolMessage @{
            schemaVersion = 1; requestId = $RequestId; operation = 'completed'
            dispatchId = $DispatchId; exitCode = $natural.ExitCode
            handleReleaseObserved = $authorityAvailable
        }
        return
    }
    $terminated = $false
    if ($graceOutcome.Result -ne 'cancelled-cooperative') {
        $terminated = if ($entry.Containment) {
            Stop-AgentProcessContainment $entry.Containment $entry.Child.Process
        }
        else { Stop-ProcessTree $entry.Child.Process; $entry.Child.Process.WaitForExit(5000) }
        $treeExited = [bool]$terminated
    }
    $outcome = Get-AgentCancellationOutcome `
        -AcknowledgementPresent $acknowledgementPresent `
        -AuthenticatedAcknowledgement ($graceOutcome.Result -eq 'cancelled-cooperative') `
        -TreeExitedDuringGrace ($graceOutcome.Result -eq 'cancelled-cooperative') `
        -ForcedContainmentSucceeded ($graceOutcome.Result -ne 'cancelled-cooperative' -and $terminated)
    if ($outcome.Result -eq 'termination-failed') {
        if ($BrokerShutdown) { throw '[termination-failed] Contained process tree did not exit within the bounded termination period.' }
        Write-Rejection $RequestId 'termination-failed' 'Contained process tree did not exit within the bounded termination period.'
        return
    }
    $authorityAvailable = Test-RunAuthorityAvailable @{
        repositoryIdentity = $entry.Draft.RepositoryIdentity; prSnapshot = $entry.Draft.PrSnapshot; role = $entry.Draft.Role
    }
    [void](Complete-AgentRedirectedProcess $entry.Child)
    Close-AgentProcessContainment $entry.Containment
    $entry.Pipe.Dispose()
    $children.Remove($DispatchId)
    Remove-DraftResidue $entry.Draft
    $drafts.Remove([string]$entry.DraftId)
    Write-DispatchProtocolMessage @{
        schemaVersion = 1
        requestId = $(if ($BrokerShutdown) { $entry.RequestId } else { $RequestId })
        operation = $outcome.Operation
        dispatchId = $DispatchId
        result = $outcome.Result
        handleReleaseObserved = $authorityAvailable
    }
}

function Get-LocalWatchObservation {
    param(
        [Parameter(Mandatory)][Collections.IDictionary]$Descriptor,
        [Parameter(Mandatory)][string]$StateRoot,
        [switch]$DashboardProvenance
    )
    if (-not $DashboardProvenance -or -not $Descriptor.Contains('localObservation')) { return $null }
    try {
        $observation = $Descriptor.localObservation
        if ($observation -isnot [Collections.IDictionary] -or $observation.schemaVersion -ne 1 -or
            $observation.ownerStartIdentity -isnot [string] -or
            $observation.ownerStartIdentity -cnotmatch '^(utc|linux):[0-9]+$') { return $null }
        # A copied descriptor, a live/reused PID, or a local-looking path is not origin proof.
        # This must be the current Dashboard's actual launcher, with the captured start identity.
        $dashboardPid = Get-AgentImmediateParentProcessId -ProcessId $PID
        $launcherPid = Get-AgentImmediateParentProcessId -ProcessId $dashboardPid
        if ($launcherPid -ne $Descriptor.ownerProcessId) { return $null }
        $launcher = Get-Process -Id $launcherPid -ErrorAction Stop
        if ((Get-AgentProcessStartIdentity -Process $launcher) -cne $observation.ownerStartIdentity) { return $null }
        $streams = @($observation.streams)
        if ($streams.Count -gt 2) { return $null }
        $result = [Collections.Generic.List[object]]::new()
        $roles = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($stream in $streams) {
            if ($stream -isnot [Collections.IDictionary] -or $stream.role -cnotin @('reviewer', 'review-handler') -or
                ($stream.processId -isnot [int] -and $stream.processId -isnot [long]) -or
                $stream.processId -le 0 -or $stream.processId -gt [int]::MaxValue -or
                -not $roles.Add($stream.role) -or $stream.eventLogPath -isnot [string] -or
                -not [IO.Path]::IsPathFullyQualified($stream.eventLogPath)) { return $null }
            $expectedPath = Join-Path $StateRoot "$($stream.role).stdout.jsonl"
            $path = Assert-AgentTrustedFile -Path ([IO.Path]::GetFullPath([string]$stream.eventLogPath)) `
                -AllowedRoot $StateRoot -ExpectedPath $expectedPath -Private
            [void]$result.Add(@{ role = $stream.role; processId = $stream.processId; eventLogPath = $path })
        }
        return @{
            schemaVersion = 1; requestId = '00000000-0000-0000-0000-000000000000'
            operation = 'local-observation'; streams = @($result.ToArray())
        }
    }
    catch {
        # Unavailable origin metadata never makes an arbitrary stream locally observable.
        return $null
    }
}

$localObservation = Get-LocalWatchObservation -Descriptor $descriptor -StateRoot $stateRoot `
    -DashboardProvenance:$trustedDashboardLauncher
if ($null -ne $localObservation) { Write-DispatchProtocolMessage $localObservation }

$protocolReader = [IO.StreamReader]::new([Console]::OpenStandardInput(), $utf8, $false, 1024, $true)
try {
    Initialize-BrokerLauncherControl
    # Console.In's synchronized reader can execute ReadLineAsync synchronously, starving
    # child completion/cleanup while the dashboard has no next request to send.
    $readTask = $protocolReader.ReadLineAsync()
    while ($accepting) {
        Update-AutomaticWorkers
        Complete-ExitedChildren
        Remove-ExpiredDrafts
        Remove-ExpiredNarrowingPreviews
        if ($null -eq (Get-Process -Id ([int]$descriptor.ownerProcessId) -ErrorAction SilentlyContinue)) { break }
        if (-not $readTask.Wait(100)) {
            Update-ManualTurns
            continue
        }
        $line = $readTask.Result
        if ($null -eq $line) { break }
        $requestId = ''
        $request = $null
        try {
            if ($utf8.GetByteCount($line) + 1 -gt $MaximumLineBytes) { throw '[invalid-request] Protocol line is too large.' }
            $request = $line | ConvertFrom-Json -AsHashtable -Depth 30 -ErrorAction Stop
            if ([int]$request.schemaVersion -ne 1) { throw '[invalid-request] Unsupported protocol version.' }
            $requestId = [string]$request.requestId
            if ($requestId -notmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' -or
                -not (Register-BrokerRequestId -Id $requestId -AutomationPoll:($request.operation -ceq 'get-automation-status'))) {
                throw '[invalid-request] requestId is malformed or duplicated.'
            }
            switch ([string]$request.operation) {
                'describe' { Invoke-Describe $request }
                'profile' { Invoke-Profile $request }
                'profile-current' { Invoke-ProfileCurrent $request }
                'preview-narrowing' { Invoke-PreviewNarrowing $request }
                'apply-narrowing' { Invoke-ApplyNarrowing $request }
                'set-kill-switch' { Invoke-SetKillSwitch $request }
                'describe-widening' { Invoke-DescribeWidening $request }
                'confirm-widening-preview' { Invoke-ConfirmWideningPreview $request }
                'confirm-widening-mint' { Invoke-ConfirmWideningMint $request }
                'cancel-widening' { Invoke-CancelWidening $request }
                'dispatch' { Invoke-Dispatch $request }
                'prepare-run' { Invoke-PrepareRun $request }
                'confirm-run' { Invoke-ConfirmRun $request }
                'cancel-queued' { Invoke-CancelQueued $request }
                'get-automation-status' { Invoke-GetAutomationStatus $request }
                'scan-now' { Invoke-ScanNow $request }
                'cancel' { Stop-BrokerChild ([string]$request.dispatchId) $requestId }
                'shutdown' {
                    $accepting = $false
                    $shutdownRequestId = $requestId
                    foreach ($id in @($children.Keys)) { Stop-BrokerChild $id $requestId -BrokerShutdown }
                }
                default { throw '[invalid-request] Unknown operation.' }
            }
        }
        catch {
            $message = $_.Exception.Message
            $code = if ($message -match '^\[([a-z-]+)\]') { $Matches[1] } else { 'launch-failed' }
            Write-Rejection $requestId $code $message
            $failedDraftId = [string](Get-OptionalMember $request 'dispatchDraftId')
            $draftStillOwned = @($children.Values | Where-Object { $_.DraftId -ceq $failedDraftId }).Count -gt 0
            if ($failedDraftId -and $drafts.ContainsKey($failedDraftId) -and -not $draftStillOwned) {
                $failedDraft = $drafts[$failedDraftId]
                Remove-DraftResidue $failedDraft
                $drafts.Remove($failedDraftId)
            }
        }
        if ($accepting) {
            $readTask = $protocolReader.ReadLineAsync()
        }
    }
}
finally {
    $protocolReader.Dispose()
    $terminationFailed = $false
    # A disconnect cancels all pending intent. Never resume automatic admission during cleanup.
    foreach ($worker in @($automaticWorkers.Values)) {
        if ($worker.ExitConfirmed) { continue }
        if ($worker.Child) {
            $stopped = if ($worker.Containment) {
                Stop-AgentProcessContainment $worker.Containment $worker.Child.Process
            }
            else {
                Stop-ProcessTree $worker.Child.Process
                $worker.Child.Process.WaitForExit(5000)
            }
            if (-not $stopped) { $terminationFailed = $true }
            else { [void](Complete-AgentRedirectedProcess $worker.Child) }
        }
        Close-AgentProcessContainment $worker.Containment
        $worker.Pipe.Dispose()
        [Array]::Clear($worker.Secret, 0, $worker.Secret.Length)
    }
    foreach ($id in @($children.Keys)) {
        $entry = $children[$id]
        $terminated = if ($entry.Containment) {
            Stop-AgentProcessContainment $entry.Containment $entry.Child.Process
        }
        else { Stop-ProcessTree $entry.Child.Process; $entry.Child.Process.WaitForExit(5000) }
        if (-not $terminated) {
            $terminationFailed = $true
            Close-AgentProcessContainment $entry.Containment
            $entry.Pipe.Dispose()
            continue
        }
        [void](Complete-AgentRedirectedProcess $entry.Child)
        Close-AgentProcessContainment $entry.Containment
        $entry.Pipe.Dispose()
        $children.Remove($id)
    }
    foreach ($draftId in @($drafts.Keys)) {
        if (@($children.Values | Where-Object { $_.DraftId -ceq $draftId }).Count -eq 0) {
            Remove-DraftResidue $drafts[$draftId]
        }
    }
    if ($launcherClaim) { $launcherClaim.Dispose() }
    if ($terminationFailed) { throw '[termination-failed] Broker shutdown could not confirm contained process exit; runtime state was retained.' }
    if ($shutdownRequestId) {
        Write-DispatchProtocolMessage @{ schemaVersion = 1; requestId = $shutdownRequestId; operation = 'shutdown-complete' }
    }
}
