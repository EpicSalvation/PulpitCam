# Smoke.Tests.ps1 -- proves the test runner itself works (variables set in BeforeAll are
# visible in It, -Throw works, $PSScriptRoot resolves). WHY: every other test relies on
# the runner, so a broken runner must fail loudly here instead of silently passing.
BeforeAll {
    $here = $PSScriptRoot
    $shared = 41
}
Describe 'test runner' {
    BeforeAll { $inner = $shared + 1 }
    It 'shares BeforeAll variables with It blocks' { $inner | Should -Be 42 }
    It 'resolves PSScriptRoot inside test blocks' { $here | Should -Not -BeNullOrEmpty }
    It 'detects a thrown error' { { throw 'boom' } | Should -Throw 'boom' }
    It 'detects a missing throw' { { { 1 } | Should -Throw } | Should -Throw }
}
