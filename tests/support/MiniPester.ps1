# MiniPester.ps1 -- a tiny stand-in for the Pester 5 test framework.
#
# WHY THIS EXISTS: the build sandbox could not install Pester (the PowerShell Gallery
# and the GitHub source archive are blocked there), but the tests still had to be
# RUN, not just written. The tests in this repo therefore use only the small subset
# of Pester 5 syntax implemented below, so the SAME test files run under real
# Pester 5 (preferred, see Run-Tests.ps1) and under this shim.
#
# SUPPORTED: Describe, Context, It (-Skip), BeforeAll, BeforeEach, AfterEach, AfterAll,
#            Should (-Be -BeExactly -BeTrue -BeFalse -BeNullOrEmpty -Throw -Exist
#            -Contain -Match -BeLike -BeGreaterThan -HaveCount, each with -Not).
# NOT SUPPORTED: Mock, -ForEach, TestDrive, tags. Tests must avoid them.
#
# HOW IT WORKS (same two phases as Pester 5):
#   1. DISCOVERY: the test file is dot-sourced; Describe/Context/It/BeforeAll/... only
#      REGISTER blocks in a tree. Nothing real runs, so test code belongs in BeforeAll/It.
#   2. RUN: the tree is walked by ONE recursive function. BeforeAll blocks are
#      dot-sourced inside that function, so variables they set stay visible to the
#      It blocks run beneath them (this is the trap a naive shim falls into: dot-sourcing
#      inside a helper function would throw the variables away when it returned).

$script:MP = @{ Passed = 0; Failed = 0; Skipped = 0; Failures = @(); Current = $null }

function New-MPNode([string]$Type, [string]$Name, [scriptblock]$Block, [bool]$Skip = $false) {
    @{ Type = $Type; Name = $Name; Block = $Block; Skip = $Skip; Children = (New-Object System.Collections.ArrayList)
       BeforeAll = (New-Object System.Collections.ArrayList); AfterAll = (New-Object System.Collections.ArrayList)
       BeforeEach = (New-Object System.Collections.ArrayList); AfterEach = (New-Object System.Collections.ArrayList) }
}

function Add-MPGroup([string]$Name, [scriptblock]$Fixture) {
    $node = New-MPNode 'group' $Name $Fixture
    [void]$script:MP.Current.Children.Add($node)
    $parent = $script:MP.Current
    $script:MP.Current = $node
    try { & $Fixture } finally { $script:MP.Current = $parent }
}

function Describe { param([string]$Name, [scriptblock]$Fixture) Add-MPGroup $Name $Fixture }
function Context  { param([string]$Name, [scriptblock]$Fixture) Add-MPGroup $Name $Fixture }
function BeforeAll  { param([scriptblock]$Block) [void]$script:MP.Current.BeforeAll.Add($Block) }
function AfterAll   { param([scriptblock]$Block) [void]$script:MP.Current.AfterAll.Add($Block) }
function BeforeEach { param([scriptblock]$Block) [void]$script:MP.Current.BeforeEach.Add($Block) }
function AfterEach  { param([scriptblock]$Block) [void]$script:MP.Current.AfterEach.Add($Block) }
function It {
    param([string]$Name, [scriptblock]$Test, [switch]$Skip)
    [void]$script:MP.Current.Children.Add((New-MPNode 'test' $Name $Test ([bool]$Skip)))
}

function Invoke-MPNode {
    # Runs one group. Everything that must share variables runs directly in THIS function's scope.
    param($Node, [string]$Path, $InheritedEach)
    $each = @($InheritedEach) + @($Node.BeforeEach)
    $eachAfter = @($Node.AfterEach)
    try {
        foreach ($b in $Node.BeforeAll) { . $b }
        foreach ($child in $Node.Children) {
            $full = "$Path > $($child.Name)"
            if ($child.Type -eq 'group') { Invoke-MPNode -Node $child -Path $full -InheritedEach $each; continue }
            if ($child.Skip) { $script:MP.Skipped++; Write-Host "  [skip] $($child.Name)" -ForegroundColor DarkYellow; continue }
            try {
                foreach ($b in $each) { . $b }
                & $child.Block
                $script:MP.Passed++
                Write-Host "  [pass] $($child.Name)" -ForegroundColor Green
            } catch {
                $script:MP.Failed++
                $script:MP.Failures += "$full :: $($_.Exception.Message)"
                Write-Host "  [FAIL] $($child.Name)`n         $($_.Exception.Message)" -ForegroundColor Red
            } finally {
                foreach ($b in $eachAfter) { try { . $b } catch { } }
            }
        }
    } catch {
        $script:MP.Failed++
        $script:MP.Failures += "$Path :: (setup) $($_.Exception.Message)"
        Write-Host "  [FAIL] setup of '$($Node.Name)': $($_.Exception.Message)" -ForegroundColor Red
    } finally {
        foreach ($b in $Node.AfterAll) { try { . $b } catch { } }
    }
}

function Should {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline = $true)] $InputObject,
        [switch]$Not, [switch]$Be, [switch]$BeExactly, [switch]$BeTrue, [switch]$BeFalse,
        [switch]$BeNullOrEmpty, [switch]$Throw, [switch]$Exist, [switch]$Contain,
        [switch]$Match, [switch]$BeLike, [switch]$BeGreaterThan, [switch]$HaveCount,
        [Parameter(Position = 0)] $Expected
    )
    begin { $all = New-Object System.Collections.ArrayList }
    process { [void]$all.Add($InputObject) }
    end {
        # A single piped value is unwrapped, as Pester does; several stay an array.
        $actual = $null
        if ($all.Count -eq 1) { $actual = $all[0] } elseif ($all.Count -gt 1) { $actual = $all.ToArray() }
        $ok = $true; $what = ''
        if ($Throw) {
            # For -Throw the value under test is a scriptblock to run, not a result.
            $threw = $false; $msg = ''
            try { & $actual | Out-Null } catch { $threw = $true; $msg = $_.Exception.Message }
            $ok = $threw; $what = 'throw'
            if ($threw -and $Expected) { $ok = ($msg -like "*$Expected*"); $what = "throw '$Expected' (it threw '$msg')" }
        }
        elseif ($BeExactly)     { $ok = ($actual -ceq $Expected); $what = "be exactly '$Expected'" }
        elseif ($Be)            { $ok = ($actual -eq $Expected);  $what = "be '$Expected'" }
        elseif ($BeTrue)        { $ok = ($actual -eq $true);      $what = 'be $true' }
        elseif ($BeFalse)       { $ok = ($actual -eq $false);     $what = 'be $false' }
        elseif ($BeNullOrEmpty) { $ok = ($null -eq $actual) -or (@($actual).Count -eq 0) -or ("$actual" -eq ''); $what = 'be null or empty' }
        elseif ($Exist)         { $ok = Test-Path -LiteralPath $actual; $what = 'exist' }
        elseif ($Contain)       { $ok = (@($actual) -contains $Expected); $what = "contain '$Expected'" }
        elseif ($Match)         { $ok = ("$actual" -match $Expected); $what = "match '$Expected'" }
        elseif ($BeLike)        { $ok = ("$actual" -like $Expected); $what = "be like '$Expected'" }
        elseif ($BeGreaterThan) { $ok = ($actual -gt $Expected); $what = "be greater than $Expected" }
        # An empty array piped in produces NO items (not one $null), so count what actually arrived.
        elseif ($HaveCount)     { $ok = ($all.Count -eq $Expected); $what = "have count $Expected (got $($all.Count))" }
        if ($Not) { $ok = -not $ok }
        if (-not $ok) {
            $neg = if ($Not) { ' not' } else { '' }
            throw "Expected '$actual' to$neg $what."
        }
    }
}

function Invoke-MiniPester {
    param([string[]]$Path)
    $script:MP.Passed = 0; $script:MP.Failed = 0; $script:MP.Skipped = 0; $script:MP.Failures = @()
    foreach ($p in $Path) {
        foreach ($f in (Get-ChildItem -Path $p -Filter '*.Tests.ps1' -Recurse | Sort-Object FullName)) {
            Write-Host "`n== $($f.Name)" -ForegroundColor Cyan
            # One root group per file, so a file-level BeforeAll (module imports) works as in Pester 5.
            $root = New-MPNode 'group' $f.BaseName $null
            $script:MP.Current = $root
            try { . $f.FullName } catch { $script:MP.Failed++; $script:MP.Failures += "$($f.Name) :: (discovery) $($_.Exception.Message)"; Write-Host "  [FAIL] discovery: $($_.Exception.Message)" -ForegroundColor Red; continue }
            Invoke-MPNode -Node $root -Path $f.BaseName -InheritedEach @()
        }
    }
    Write-Host "`nTests Passed: $($script:MP.Passed), Failed: $($script:MP.Failed), Skipped: $($script:MP.Skipped)"
    foreach ($x in $script:MP.Failures) { Write-Host "  FAILED: $x" -ForegroundColor Red }
    return [pscustomobject]@{ PassedCount = $script:MP.Passed; FailedCount = $script:MP.Failed; SkippedCount = $script:MP.Skipped }
}
