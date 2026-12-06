# Style.Tests.ps1 -- enforces two promises made in the design:
#   1. Windows PowerShell 5.1 compatibility (no PowerShell 7-only syntax).
#   2. Heavy commenting, so a church volunteer who inherits the code can follow it.
# WHY a test and not a convention: the build sandbox runs PowerShell 7, which happily
# accepts syntax that would crash on the church PC's built-in 5.1. This test catches
# that in the sandbox. The comment-ratio check is only a rough proxy for "well
# commented"; a human still has to read the comments.
BeforeAll {
    $repo = Resolve-Path (Join-Path $PSScriptRoot '..')
    $codeFiles = @(Get-ChildItem -Path (Join-Path $repo 'src') -Include '*.psm1' -Recurse) +
                 @(Get-ChildItem -Path $repo -Filter 'PulpitCam.ps1' -ErrorAction SilentlyContinue)
    function Get-Parsed($file) {
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
        [pscustomobject]@{ Ast = $ast; Tokens = $tokens; Errors = $errors }
    }
}

Describe 'Style test setup' {
    It 'actually finds source files to check (a vacuous pass would hide everything)' {
        @($codeFiles).Count | Should -BeGreaterThan 0
    }
}

Describe 'PowerShell 5.1 compatibility' {
    It 'every source file parses without errors' {
        foreach ($f in $codeFiles) { (Get-Parsed $f).Errors.Count | Should -Be 0 }
    }
    It 'uses none of the PowerShell 7-only operators' {
        $banned = 'QuestionQuestion', 'QuestionQuestionEquals', 'QuestionDot', 'QuestionLBracket', 'AndAnd', 'OrOr', 'Question'
        foreach ($f in $codeFiles) {
            $bad = (Get-Parsed $f).Tokens | Where-Object { $banned -contains $_.Kind.ToString() }
            if ($bad) { throw "$($f.Name) uses PowerShell 7-only syntax: $(($bad | ForEach-Object { $_.Text }) -join ' ')" }
        }
    }
    It 'uses none of the PowerShell 7-only AST node types' {
        $banned = 'TernaryExpressionAst', 'PipelineChainAst', 'NullConditionalMemberAccessAst'
        foreach ($f in $codeFiles) {
            $nodes = (Get-Parsed $f).Ast.FindAll({ $true }, $true) | Where-Object { $banned -contains $_.GetType().Name }
            if ($nodes) { throw "$($f.Name) uses PowerShell 7-only syntax: $($nodes[0].Extent.Text)" }
        }
    }
    It 'avoids $IsWindows (undefined in 5.1) and ForEach-Object -Parallel' {
        foreach ($f in $codeFiles) {
            $text = Get-Content -LiteralPath $f.FullName -Raw
            if ($text -match '\$IsWindows') { throw "$($f.Name) uses `$IsWindows" }
            if ($text -match 'ForEach-Object\s+-Parallel') { throw "$($f.Name) uses -Parallel" }
        }
    }
}

Describe 'Commenting' {
    It 'every file opens with a header comment' {
        foreach ($f in $codeFiles) {
            $first = Get-Content -LiteralPath $f.FullName | Where-Object { $_.Trim() -ne '' } | Select-Object -First 1
            if ($first.Trim() -notmatch '^#') { throw "$($f.Name) does not start with a comment" }
        }
    }
    It 'every function has .SYNOPSIS and .DESCRIPTION help' {
        foreach ($f in $codeFiles) {
            $funcs = (Get-Parsed $f).Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
            foreach ($fn in $funcs) {
                $help = $fn.GetHelpContent()
                if (-not $help -or -not $help.Synopsis -or -not $help.Description) { throw "$($f.Name): function $($fn.Name) lacks .SYNOPSIS/.DESCRIPTION" }
            }
        }
    }
    It 'comment lines are at least 30 percent of non-blank lines' {
        foreach ($f in $codeFiles) {
            $lines = @(Get-Content -LiteralPath $f.FullName | Where-Object { $_.Trim() -ne '' })
            $comments = @($lines | Where-Object { $_.Trim() -match '^#|^<#|^#>|^\.[A-Z]+' }).Count
            # Lines inside <# ... #> blocks do not start with '#', so count block content too.
            $inBlock = $false; $blockLines = 0
            foreach ($l in $lines) {
                $t = $l.Trim()
                if ($t.StartsWith('<#')) { $inBlock = $true }
                if ($inBlock -and -not ($t -match '^#|^<#|^\.[A-Z]+')) { $blockLines++ }
                if ($t.EndsWith('#>')) { $inBlock = $false }
            }
            $ratio = ($comments + $blockLines) / [Math]::Max(1, $lines.Count)
            if ($ratio -lt 0.30) { throw ("{0}: only {1:P0} comment lines" -f $f.Name, $ratio) }
        }
    }
}
