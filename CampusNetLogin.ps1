param(
    [switch]$Setup,
    [switch]$PlainTextPassword,
    [switch]$Once,
    [string]$ConfigPath = "$env:ProgramData\CampusNetAutoLogin\config.json",
    [string]$LogPath = "$env:ProgramData\CampusNetAutoLogin\login.log"
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = "Stop"

$ConfigDir = Split-Path -Parent $ConfigPath
$LogDir = Split-Path -Parent $LogPath

foreach ($dir in @($ConfigDir, $LogDir)) {
    if ($dir -and !(Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
}

function Write-Log {
    param([string]$Message)

    $time = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "[$time] $Message"
    Write-Host $line
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
}

function Read-Default {
    param(
        [string]$Prompt,
        [string]$DefaultValue
    )

    if ([string]::IsNullOrWhiteSpace($DefaultValue)) {
        return Read-Host $Prompt
    }

    $value = Read-Host "$Prompt [$DefaultValue]"
    if ([string]::IsNullOrWhiteSpace($value)) {
        return $DefaultValue
    }

    return $value
}

function UrlEncode {
    param([AllowNull()][string]$Text)

    if ($null -eq $Text) {
        return ""
    }

    return [System.Uri]::EscapeDataString($Text)
}

function UrlDecode {
    param([AllowNull()][string]$Text)

    if ($null -eq $Text) {
        return ""
    }

    return [System.Uri]::UnescapeDataString($Text.Replace("+", " "))
}

function Split-QueryString {
    param([string]$Query)

    $result = [ordered]@{}
    if ([string]::IsNullOrWhiteSpace($Query)) {
        return $result
    }

    $text = $Query.TrimStart("?")
    foreach ($pair in $text.Split("&", [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $index = $pair.IndexOf("=")
        if ($index -lt 0) {
            $key = UrlDecode $pair
            $value = ""
        } else {
            $key = UrlDecode $pair.Substring(0, $index)
            $value = UrlDecode $pair.Substring($index + 1)
        }

        if (![string]::IsNullOrWhiteSpace($key)) {
            $result[$key] = $value
        }
    }

    return $result
}

function Convert-SecureStringToPlainText {
    param([securestring]$SecureString)

    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    }
}

function Convert-PlainTextFromEncrypted {
    param([string]$EncryptedPassword)

    $secure = $EncryptedPassword | ConvertTo-SecureString
    return Convert-SecureStringToPlainText -SecureString $secure
}

function Get-PasswordFromConfig {
    param([object]$Config)

    if (
        $Config.PSObject.Properties.Name -contains "PlainPassword" -and
        ![string]::IsNullOrWhiteSpace([string]$Config.PlainPassword)
    ) {
        return [string]$Config.PlainPassword
    }

    if (
        $Config.PSObject.Properties.Name -contains "EncryptedPassword" -and
        ![string]::IsNullOrWhiteSpace([string]$Config.EncryptedPassword)
    ) {
        return Convert-PlainTextFromEncrypted -EncryptedPassword $Config.EncryptedPassword
    }

    throw "No password found in config. Run setup again."
}

function Get-CurrentSSID {
    try {
        $output = netsh wlan show interfaces
        $ssidLine = $output |
            Where-Object { $_ -match "^\s*SSID\s*:\s*(.+)$" -and $_ -notmatch "^\s*BSSID\s*:" } |
            Select-Object -First 1

        if ($ssidLine -match "^\s*SSID\s*:\s*(.+)$") {
            return $matches[1].Trim()
        }
    } catch {
        Write-Log "Failed to read current Wi-Fi SSID: $($_.Exception.Message)"
    }

    return ""
}

function Get-LocalIPForPortal {
    param([string]$LoginUrl)

    try {
        $uri = [Uri]$LoginUrl
        $port = $uri.Port
        if ($port -lt 0) {
            if ($uri.Scheme -eq "https") {
                $port = 443
            } else {
                $port = 80
            }
        }

        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $client.Connect($uri.Host, $port)
            $localEndPoint = [System.Net.IPEndPoint]$client.Client.LocalEndPoint
            $ip = $localEndPoint.Address.ToString()
            if ($ip -and $ip -ne "0.0.0.0") {
                return $ip
            }
        } finally {
            $client.Close()
        }
    } catch {
        Write-Log "Failed to get local IP through portal TCP route. Falling back to adapter IPv4."
    }

    try {
        $ips = Get-NetIPConfiguration |
            Where-Object { $_.IPv4Address -ne $null -and $_.NetAdapter.Status -eq "Up" } |
            ForEach-Object { $_.IPv4Address.IPAddress } |
            Where-Object { $_ -notmatch "^127\." -and $_ -notmatch "^169\.254\." }

        $firstIp = $ips | Select-Object -First 1
        if ($firstIp) {
            return $firstIp
        }
    } catch {
        Write-Log "Failed to get local IP through Get-NetIPConfiguration: $($_.Exception.Message)"
    }

    return ""
}

function Test-PortalLikeContent {
    param(
        [string]$Text,
        [object]$Config
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $false
    }

    $patterns = @($Config.PortalIndicators)
    if ($patterns.Count -eq 0) {
        $patterns = @("eportal", "portal", "Dr\.?COM", "login_method", "user_account", "auth", "login")
    }

    foreach ($pattern in $patterns) {
        if ($Text -match $pattern) {
            return $true
        }
    }

    return $false
}

function Test-Internet {
    param([object]$Config)

    $urls = @($Config.ConnectivityTestUrls)
    if ($urls.Count -eq 0) {
        $urls = @(
            "http://www.msftconnecttest.com/connecttest.txt",
            "http://connectivitycheck.gstatic.com/generate_204",
            "http://www.baidu.com"
        )
    }

    $portalHost = ""
    try {
        $portalHost = ([Uri]$Config.LoginUrl).Host
    } catch {
        $portalHost = ""
    }

    foreach ($url in $urls) {
        try {
            $response = Invoke-WebRequest `
                -Uri $url `
                -Method Get `
                -TimeoutSec 8 `
                -MaximumRedirection 3 `
                -UseBasicParsing

            $finalUrl = ""
            if ($response.BaseResponse -and $response.BaseResponse.ResponseUri) {
                $finalUrl = $response.BaseResponse.ResponseUri.AbsoluteUri
            }

            if ($portalHost -and $finalUrl -match [regex]::Escape($portalHost)) {
                continue
            }

            if (Test-PortalLikeContent -Text $response.Content -Config $Config) {
                continue
            }

            if ([int]$response.StatusCode -ge 200 -and [int]$response.StatusCode -lt 400) {
                return $true
            }
        } catch {
            continue
        }
    }

    return $false
}

function Resolve-TemplateValue {
    param(
        [AllowNull()][string]$Value,
        [hashtable]$Context
    )

    if ($null -eq $Value) {
        return ""
    }

    $resolved = [string]$Value
    foreach ($key in $Context.Keys) {
        $resolved = $resolved.Replace("{{$key}}", [string]$Context[$key])
    }

    return $resolved
}

function ConvertTo-ParameterMap {
    param(
        [object]$Parameters,
        [hashtable]$Context
    )

    $map = [ordered]@{}
    foreach ($property in $Parameters.PSObject.Properties) {
        $map[$property.Name] = Resolve-TemplateValue -Value ([string]$property.Value) -Context $Context
    }

    return $map
}

function ConvertTo-FormBody {
    param([hashtable]$Parameters)

    $pairs = foreach ($item in $Parameters.GetEnumerator()) {
        "$(UrlEncode $item.Key)=$(UrlEncode $item.Value)"
    }

    return [string]::Join("&", $pairs)
}

function Parse-Jsonp {
    param([string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }

    $trimmed = $Text.Trim()
    if ($trimmed -match "^[a-zA-Z0-9_.$]+\((.*)\);?\s*$") {
        try {
            return $matches[1] | ConvertFrom-Json
        } catch {
            return $null
        }
    }

    try {
        return $trimmed | ConvertFrom-Json
    } catch {
        return $null
    }
}

function Test-LoginResponseSuccess {
    param(
        [AllowNull()][object]$ResponseObject,
        [string]$ResponseText,
        [object]$Config
    )

    $patterns = @($Config.SuccessPatterns)
    if ($patterns.Count -eq 0) {
        $patterns = @("success", "online", "\u6210\u529f", "\u5df2\u5728\u7ebf", "\u767b\u5f55\u6210\u529f", "\u8ba4\u8bc1\u6210\u529f")
    }

    foreach ($pattern in $patterns) {
        if ($ResponseText -match $pattern) {
            return $true
        }
    }

    if ($null -eq $ResponseObject) {
        return $false
    }

    foreach ($name in @("code", "result", "ret_code", "status")) {
        if ($ResponseObject.PSObject.Properties.Name -contains $name) {
            $value = [string]$ResponseObject.$name
            if ($value -in @("1", "0", "success", "ok", "true")) {
                return $true
            }
        }
    }

    return $false
}

function New-ConfigFromCapturedUrl {
    param(
        [string]$CapturedUrl,
        [string]$SSID,
        [string]$Account,
        [string]$PlainPassword,
        [string]$EncryptedPassword
    )

    $uri = [Uri]$CapturedUrl
    $baseUrl = "$($uri.Scheme)://$($uri.Authority)$($uri.AbsolutePath)"
    $params = Split-QueryString -Query $uri.Query

    $accountKeys = @("user_account", "account", "username", "user", "userId", "userid", "login", "name")
    $passwordKeys = @("user_password", "password", "passwd", "pwd", "pass")
    $ipKeys = @("wlan_user_ip", "user_ip", "client_ip", "ip")
    $ipv6Keys = @("wlan_user_ipv6", "user_ipv6", "client_ipv6", "ipv6")
    $randomKeys = @("v", "_", "callbackVersion", "t", "ts", "timestamp")

    foreach ($key in @($params.Keys)) {
        $lower = $key.ToLowerInvariant()
        if ($accountKeys -contains $lower) {
            $params[$key] = "{{account}}"
        } elseif ($passwordKeys -contains $lower) {
            $params[$key] = "{{password}}"
        } elseif ($ipKeys -contains $lower) {
            $params[$key] = "{{local_ip}}"
        } elseif ($ipv6Keys -contains $lower) {
            $params[$key] = "{{local_ipv6}}"
        } elseif ($randomKeys -contains $lower) {
            $params[$key] = "{{random4}}"
        }
    }

    if (!($params.Keys | Where-Object { $accountKeys -contains $_.ToLowerInvariant() } | Select-Object -First 1)) {
        $params["user_account"] = "{{account}}"
    }

    if (!($params.Keys | Where-Object { $passwordKeys -contains $_.ToLowerInvariant() } | Select-Object -First 1)) {
        $params["user_password"] = "{{password}}"
    }

    if (!($params.Keys | Where-Object { $ipKeys -contains $_.ToLowerInvariant() } | Select-Object -First 1)) {
        $params["wlan_user_ip"] = "{{local_ip}}"
    }

    return [ordered]@{
        Version = 1
        ProfileName = "campus"
        CampusSSID = $SSID
        LoginUrl = $baseUrl
        Method = "GET"
        Referer = "$($uri.Scheme)://$($uri.Host)/"
        UserAccount = $Account
        PlainPassword = $PlainPassword
        EncryptedPassword = $EncryptedPassword
        Parameters = $params
        Headers = [ordered]@{
            Accept = "*/*"
            "Accept-Language" = "zh-CN,zh;q=0.9,en;q=0.8"
            "Cache-Control" = "no-cache"
            Pragma = "no-cache"
            "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome Safari"
        }
        ConnectivityTestUrls = @(
            "http://www.msftconnecttest.com/connecttest.txt",
            "http://connectivitycheck.gstatic.com/generate_204",
            "http://www.baidu.com"
        )
        PortalIndicators = @("eportal", "portal", "Dr\.?COM", "login_method", "user_account", "auth", "login")
        SuccessPatterns = @("success", "online", "\u6210\u529f", "\u5df2\u5728\u7ebf", "\u767b\u5f55\u6210\u529f", "\u8ba4\u8bc1\u6210\u529f")
    }
}

function New-DefaultEportalConfig {
    param(
        [string]$SSID,
        [string]$Account,
        [string]$PlainPassword,
        [string]$EncryptedPassword
    )

    $portal = Read-Default -Prompt "Portal login base URL" -DefaultValue "http://192.168.255.193:801/eportal/portal/login"
    $uri = [Uri]$portal

    return [ordered]@{
        Version = 1
        ProfileName = "campus"
        CampusSSID = $SSID
        LoginUrl = "$($uri.Scheme)://$($uri.Authority)$($uri.AbsolutePath)"
        Method = "GET"
        Referer = "$($uri.Scheme)://$($uri.Host)/"
        UserAccount = $Account
        PlainPassword = $PlainPassword
        EncryptedPassword = $EncryptedPassword
        Parameters = [ordered]@{
            callback = "dr1003"
            login_method = "1"
            user_account = "{{account}}"
            user_password = "{{password}}"
            wlan_user_ip = "{{local_ip}}"
            wlan_user_ipv6 = ""
            wlan_user_mac = "000000000000"
            wlan_ac_ip = ""
            wlan_ac_name = ""
            jsVersion = "4.2"
            terminal_type = "1"
            lang = "zh-cn"
            v = "{{random4}}"
        }
        Headers = [ordered]@{
            Accept = "*/*"
            "Accept-Language" = "zh-CN,zh;q=0.9,en;q=0.8"
            "Cache-Control" = "no-cache"
            Pragma = "no-cache"
            "User-Agent" = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome Safari"
        }
        ConnectivityTestUrls = @(
            "http://www.msftconnecttest.com/connecttest.txt",
            "http://connectivitycheck.gstatic.com/generate_204",
            "http://www.baidu.com"
        )
        PortalIndicators = @("eportal", "portal", "Dr\.?COM", "login_method", "user_account", "auth", "login")
        SuccessPatterns = @("success", "online", "\u6210\u529f", "\u5df2\u5728\u7ebf", "\u767b\u5f55\u6210\u529f", "\u8ba4\u8bc1\u6210\u529f")
    }
}

function Initialize-Config {
    param([switch]$UsePlainTextPassword)

    Write-Host ""
    Write-Host "===== CampusNet AutoLogin setup ====="
    Write-Host ""

    $ssid = Read-Default -Prompt "Campus Wi-Fi SSID. Type NONE to disable SSID check" -DefaultValue ""
    if ($ssid -eq "NONE") {
        $ssid = ""
    }

    $capturedUrl = Read-Host "Paste full login request URL from browser DevTools. Press Enter to use generic eportal template"
    $account = Read-Host "Campus account"
    $securePassword = Read-Host "Campus password. Input is hidden" -AsSecureString

    $plainPassword = ""
    $encryptedPassword = ""
    if ($UsePlainTextPassword) {
        $plainPassword = Convert-SecureStringToPlainText -SecureString $securePassword
    } else {
        $encryptedPassword = $securePassword | ConvertFrom-SecureString
    }

    if ([string]::IsNullOrWhiteSpace($capturedUrl)) {
        $config = New-DefaultEportalConfig -SSID $ssid -Account $account -PlainPassword $plainPassword -EncryptedPassword $encryptedPassword
    } else {
        $config = New-ConfigFromCapturedUrl -CapturedUrl $capturedUrl -SSID $ssid -Account $account -PlainPassword $plainPassword -EncryptedPassword $encryptedPassword
    }

    $config | ConvertTo-Json -Depth 10 | Set-Content -Path $ConfigPath -Encoding UTF8

    Write-Host ""
    Write-Host "Config saved to: $ConfigPath"
    if ($UsePlainTextPassword) {
        Write-Host "Password was saved as plain text for startup-before-logon tasks."
    } else {
        Write-Host "Password was encrypted for the current Windows user."
    }
    Write-Host ""
}

function Invoke-CampusLogin {
    param([object]$Config)

    Write-Log "Starting CampusNet AutoLogin."

    $currentSSID = Get-CurrentSSID
    Write-Log "Current Wi-Fi SSID: $currentSSID"

    if (![string]::IsNullOrWhiteSpace($Config.CampusSSID) -and $currentSSID -ne $Config.CampusSSID) {
        Write-Log "SSID does not match configured value. Skipping login. Configured SSID: $($Config.CampusSSID)"
        return 0
    }

    if (Test-Internet -Config $Config) {
        Write-Log "Internet access is already available. Login is not needed."
        return 0
    }

    $localIp = Get-LocalIPForPortal -LoginUrl $Config.LoginUrl
    if ([string]::IsNullOrWhiteSpace($localIp)) {
        Write-Log "Error: failed to get local IPv4 for portal route."
        return 1
    }

    Write-Log "Detected local IPv4: $localIp"

    $password = Get-PasswordFromConfig -Config $Config
    $context = @{
        account = [string]$Config.UserAccount
        password = $password
        local_ip = $localIp
        local_ipv6 = ""
        random4 = [string](Get-Random -Minimum 1000 -Maximum 9999)
        timestamp = [string]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    }

    $parameters = ConvertTo-ParameterMap -Parameters $Config.Parameters -Context $context
    $body = ConvertTo-FormBody -Parameters $parameters
    $method = ([string]$Config.Method).ToUpperInvariant()
    if ([string]::IsNullOrWhiteSpace($method)) {
        $method = "GET"
    }

    $headers = @{}
    foreach ($property in $Config.Headers.PSObject.Properties) {
        $headers[$property.Name] = [string]$property.Value
    }

    if (![string]::IsNullOrWhiteSpace([string]$Config.Referer)) {
        $headers["Referer"] = [string]$Config.Referer
    }

    Write-Log "Login endpoint: $($Config.LoginUrl)"
    Write-Log "Login account: $($Config.UserAccount)"

    try {
        if ($method -eq "POST") {
            $response = Invoke-WebRequest `
                -Uri $Config.LoginUrl `
                -Method Post `
                -Headers $headers `
                -Body $body `
                -ContentType "application/x-www-form-urlencoded" `
                -TimeoutSec 12 `
                -UseBasicParsing
        } else {
            $joiner = "?"
            if ([string]$Config.LoginUrl -match "\?") {
                $joiner = "&"
            }

            $requestUrl = "$($Config.LoginUrl)$joiner$body"
            $response = Invoke-WebRequest `
                -Uri $requestUrl `
                -Method Get `
                -Headers $headers `
                -TimeoutSec 12 `
                -UseBasicParsing
        }

        $responseText = [string]$response.Content
        Write-Log "Server response: $responseText"

        Start-Sleep -Seconds 2
        if (Test-Internet -Config $Config) {
            Write-Log "Internet access is available after login. Login succeeded."
            return 0
        }

        $obj = Parse-Jsonp -Text $responseText
        if (Test-LoginResponseSuccess -ResponseObject $obj -ResponseText $responseText -Config $Config) {
            Write-Log "Server response indicates login success."
            return 0
        }

        Write-Log "Login may have failed. Internet check did not pass."
        return 1
    } catch {
        Write-Log "Login request exception: $($_.Exception.Message)"
        return 1
    }
}

if ($Setup -or !(Test-Path $ConfigPath)) {
    Initialize-Config -UsePlainTextPassword:$PlainTextPassword
}

$config = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
exit (Invoke-CampusLogin -Config $config)
