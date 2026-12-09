function Get-GSProcessIntegrity {
    try {
        $groups=& (Join-Path $env:SystemRoot 'System32\whoami.exe') /groups /fo csv /nh 2>$null
        $label=[regex]::Match(($groups -join ' '),'\bS-1-16-(\d+)\b')
        if($label.Success){return $label.Value}
    }catch{}
    return 'unknown'
}
