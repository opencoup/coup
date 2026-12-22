<#
.SYNOPSIS
    A small DHCP server that runs in the console.

.DESCRIPTION
    Hands out addresses from a pool on the local adapter whose subnet contains that pool.
    Leases are kept in memory and are lost when the script stops. Press Ctrl+C to stop.

.PARAMETER Pool
    First and last address to hand out, for example 192.168.50.100-192.168.50.200.
    If omitted, the script asks for it, and also for the gateway and DNS servers.

.PARAMETER Gateway
    Default gateway for the clients. Must be in the same subnet as the pool. Optional.

.PARAMETER Dns
    One or more DNS servers for the clients, separated by commas. Optional.

.EXAMPLE
    .\coup.ps1 -Pool 192.168.50.100-192.168.50.200 -Gateway 192.168.50.1 -Dns 1.1.1.1,8.8.8.8

.EXAMPLE
    irm https://github.com/opencoup/coup/raw/main/coup.ps1 | iex

.EXAMPLE
    & ([scriptblock]::Create((irm https://github.com/opencoup/coup/raw/main/coup.ps1))) -Pool 192.168.50.100-192.168.50.200
#>
[CmdletBinding()]
param(
    [string]$Pool,
    [string]$Gateway,
    [string[]]$Dns
)

# "irm | iex" runs in the caller's session, so everything lives in a child scope to leave nothing behind.
# For the same reason, never use "exit" in this file: it would close the caller's window.
& {
    param([string]$Pool, [string]$Gateway, [string[]]$Dns)

    $ErrorActionPreference = 'Stop'

    $LeaseSeconds = 3600
    $OfferSeconds = 60

    $MessageNames = @{
        1 = 'DISCOVER';
        2 = 'OFFER';
        3 = 'REQUEST';
        4 = 'DECLINE';
        5 = 'ACK';
        6 = 'NAK';
        7 = 'RELEASE';
        8 = 'INFORM'
    }

    $leases = @{} # address as [uint32] -> @{ Mac; Expires }

    # --- Addresses ---

    $octet = '(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)'
    $ipv4 = "$octet(?:\.$octet){3}"

    function ConvertTo-Number([ipaddress]$Address) {
        $bytes = $Address.GetAddressBytes()
        [array]::Reverse($bytes)
        [BitConverter]::ToUInt32($bytes, 0)
    }

    function ConvertTo-Address([uint32]$Number) {
        $bytes = [BitConverter]::GetBytes($Number)
        [array]::Reverse($bytes)
        [ipaddress]::new($bytes)
    }

    function Get-LocalNetwork {
        foreach ($ip in Get-NetIPAddress -AddressFamily IPv4) {
            $size = [math]::Pow(2, 32 - $ip.PrefixLength)
            $mask = [uint32]([math]::Pow(2, 32) - $size)
            $address = ConvertTo-Number $ip.IPAddress
            $first = [uint32]($address -band $mask)
            [pscustomobject]@{
                Adapter      = $ip.InterfaceAlias
                Address      = $address
                PrefixLength = $ip.PrefixLength
                Mask         = $mask
                First        = $first
                Last         = [uint32]($first + $size - 1)
            }
        }
    }

    # Turns "start-end" into the pool plus the adapter that serves it, or throws a readable message.
    function Resolve-Pool([string]$Text) {
        if ($Text -notmatch "^\s*($ipv4)\s*-\s*($ipv4)\s*$") {
            throw "'$Text' is not a valid pool. Use first-last, for example 192.168.50.100-192.168.50.200."
        }

        $start = ConvertTo-Number $Matches[1]
        $end = ConvertTo-Number $Matches[2]
        if ($start -gt $end) {
            throw 'The first address of the pool is higher than the last one.'
        }

        $network = Get-LocalNetwork |
            Where-Object { $start -ge $_.First -and $end -le $_.Last } |
            Sort-Object PrefixLength -Descending |
            Select-Object -First 1

        if (-not $network) {
            throw "No adapter on this computer is in the subnet of $Text. Give the adapter a static address in that subnet first."
        }

        if ($start -eq $network.First -or $end -eq $network.Last) {
            throw 'The pool includes the network or broadcast address of the subnet.'
        }

        [pscustomobject]@{ Start = $start; End = $end; Network = $network; Gateway = $null; Dns = @() }
    }

    function Resolve-Gateway([string]$Text) {
        if ($Text -notmatch "^\s*($ipv4)\s*$") {
            throw "'$Text' is not a valid gateway address."
        }

        $address = ConvertTo-Number $Matches[1]
        if ($address -le $settings.Network.First -or $address -ge $settings.Network.Last) {
            throw "The gateway $Text is not a usable address in the subnet of the pool."
        }

        $address
    }

    function Resolve-DnsList([string]$Text) {
        foreach ($item in $Text -split '[,\s]+' -ne '') {
            if ($item -notmatch "^$ipv4$") {
                throw "'$item' is not a valid DNS server address."
            }

            ConvertTo-Number $item
        }
    }

    # Asks until the answer is valid. Returns nothing if the answer is blank.
    function Read-Valid([string]$Prompt, [scriptblock]$Resolve) {
        while ($true) {
            $text = Read-Host $Prompt.PadRight(49) # the longest prompt
            if ([string]::IsNullOrWhiteSpace($text)) { return }

            try {
                return & $Resolve $text
            }
            catch {
                Write-Host $_.Exception.Message -ForegroundColor Yellow
            }
        }
    }

    function Read-Pool {
        Write-Host 'Adapters on this computer:'

        Get-LocalNetwork | Where-Object Adapter -notlike 'Loopback*' | ForEach-Object {
            Write-Host ('  {0,-18} {1}' -f "$(ConvertTo-Address $_.Address)/$($_.PrefixLength)", $_.Adapter)
        }

        Read-Valid 'DHCP pool, first-last (blank to quit)' { Resolve-Pool $args[0] }
    }

    # --- Leases ---

    function Test-Available([uint32]$Address, [string]$Mac) {
        if ($Address -lt $settings.Start -or $Address -gt $settings.End) { return $false }
        if ($Address -in @($settings.Network.Address; $settings.Gateway; $settings.Dns)) { return $false }
        $lease = $leases[$Address]
        (-not $lease) -or $lease.Mac -eq $Mac -or $lease.Expires -lt (Get-Date)
    }

    # Prefers the address the client already has, then the one it asks for, then the first free one.
    function Find-Address([string]$Mac, [uint32]$Wanted) {
        foreach ($address in @($leases.Keys)) {
            if ($leases[$address].Mac -eq $Mac) { return $address }
        }

        if (Test-Available $Wanted $Mac) { return $Wanted }

        for ([uint32]$address = $settings.Start; $address -le $settings.End; $address++) {
            if (Test-Available $address $Mac) { return $address }
        }
    }

    function Remove-Lease([string]$Mac) {
        foreach ($address in @($leases.Keys)) {
            if ($leases[$address].Mac -eq $Mac) {
                $leases.Remove($address)
            }
        }
    }

    function Set-Lease([uint32]$Address, [string]$Mac, [int]$Seconds) {
        Remove-Lease $Mac
        $leases[$Address] = @{ Mac = $Mac; Expires = (Get-Date).AddSeconds($Seconds) }
    }

    # --- Packets (RFC 2131 and RFC 2132) ---

    # Throws a readable reason for anything that is not a usable DHCP request.
    function Read-Packet([byte[]]$Data) {
        if ($Data.Length -lt 241) { throw "$($Data.Length) bytes is too short for a DHCP message" }
        if ([BitConverter]::ToString($Data, 236, 4) -ne '63-82-53-63') { throw 'it is not a DHCP message' }
        if ($Data[0] -ne 1) { throw 'it is not a request from a client' }

        # The hardware type in $Data[1] is not checked, because some clients send 0 instead of 1 for Ethernet.
        if ($Data[2] -ne 6) { throw "the hardware address is $($Data[2]) bytes long instead of 6" }

        $options = @{}
        $i = 240
        while ($i -lt $Data.Length -and $Data[$i] -ne 255) {
            if ($Data[$i] -eq 0) { $i++; continue }
            if ($i + 1 -ge $Data.Length) { throw "option $($Data[$i]) is cut off" }
            $length = $Data[$i + 1]

            if ($i + 2 + $length -gt $Data.Length) { throw "option $($Data[$i]) is cut off" }
            $value = [byte[]]::new($length)
            [array]::Copy($Data, $i + 2, $value, 0, $length)
            $options[[int]$Data[$i]] = $value
            $i += 2 + $length
        }

        if (-not $options[53] -or $options[53].Length -ne 1) { throw 'the DHCP message type is missing' }

        $serverId = $null
        $current = ConvertTo-Number ([ipaddress]::new([byte[]]$Data[12..15]))
        $wanted = $current
        if ($options[54] -and $options[54].Length -eq 4) { $serverId = ConvertTo-Number ([ipaddress]::new($options[54])) }
        if ($options[50] -and $options[50].Length -eq 4) { $wanted = ConvertTo-Number ([ipaddress]::new($options[50])) }

        $mac = [BitConverter]::ToString($Data, 28, 6)

        # The name comes from the network, so keep control characters away from the console.
        $name = ''
        if ($options[12]) { $name = [Text.Encoding]::ASCII.GetString($options[12]) -replace '[^\w.-]', '' }

        [pscustomobject]@{
            Data     = $Data
            Type     = [int]$options[53][0]
            Mac      = $mac
            Client   = "$mac $name".Trim()
            Current  = $current
            Wanted   = $wanted
            ServerId = $serverId
            Relayed  = [BitConverter]::ToUInt32($Data, 24) -ne 0
        }
    }

    # In the log, "<-" is a message from a client and "->" is our answer.
    # The sender column fits a hardware address and a 15-character name, the longest a Windows PC normally has.
    function Write-Log([string]$From, [string]$Text, [string]$Color = 'Gray') {
        Write-Host "$(Get-Date -Format HH:mm:ss)  $($From.PadRight(33))  $Text" -ForegroundColor $Color
    }

    # An option whose value is one or more 4-byte numbers, such as addresses.
    function ConvertTo-Option([int]$Code, [uint32[]]$Numbers) {
        $Code
        4 * $Numbers.Count
        foreach ($number in $Numbers) {
            (ConvertTo-Address $number).GetAddressBytes()
        }
    }

    function Send-Reply($Request, [int]$Type, [uint32]$Address, [string]$Reason) {
        $options = @(53, 1, $Type)
        $options += ConvertTo-Option 54 $settings.Network.Address

        if ($Type -ne 6) {
            $options += ConvertTo-Option 1 $settings.Network.Mask
            $options += ConvertTo-Option 51 $LeaseSeconds

            if ($settings.Gateway) {
                $options += ConvertTo-Option 3 $settings.Gateway
            }

            if ($settings.Dns) {
                $options += ConvertTo-Option 6 $settings.Dns
            }
        }

        $options += 255

        $reply = [byte[]]::new([math]::Max(300, 240 + $options.Count))
        $reply[0] = 2
        [array]::Copy($Request.Data, 1, $reply, 1, 2)    # hardware type and address length
        [array]::Copy($Request.Data, 4, $reply, 4, 4)    # transaction id
        [array]::Copy($Request.Data, 10, $reply, 10, 2)  # flags
        [array]::Copy($Request.Data, 28, $reply, 28, 16) # client hardware address
        if ($Type -ne 6) {
            (ConvertTo-Address $Address).GetAddressBytes().CopyTo($reply, 16)
        }
        ([byte[]](99, 130, 83, 99)).CopyTo($reply, 236)
        ([byte[]]$options).CopyTo($reply, 240)

        # A client that renews its address expects the answer there. Others may not have one yet, so broadcast.
        $target = [ipaddress]::Broadcast
        if ($Type -eq 5 -and $Request.Current -eq $Address) {
            $target = ConvertTo-Address $Address
        }

        $step = "-> $($MessageNames[$Type].PadRight(8))"
        try {
            $null = $socket.SendTo($reply, [System.Net.IPEndPoint]::new($target, 68))
        }
        catch {
            Write-Log $Request.Client "$step FAILED, could not send: $($_.Exception.GetBaseException().Message)" Red
            return
        }

        if ($Type -eq 6) {
            Write-Log $Request.Client "$step $Reason" Red
        }
        else {
            Write-Log $Request.Client "$step $(ConvertTo-Address $Address)" Green
        }
    }

    function Invoke-Request($Request) {
        $mac = $Request.Mac
        $wanted = $Request.Wanted
        $wantedText = ConvertTo-Address $wanted
        $forOtherServer = $null -ne $Request.ServerId -and $Request.ServerId -ne $settings.Network.Address
        $holdsWanted = $leases[$wanted] -and $leases[$wanted].Mac -eq $mac

        $step = $MessageNames[$Request.Type]

        if (-not $step) {
            $step = "message type $($Request.Type)"
        }

        if ($wanted -ne 0) {
            $step = "$($step.PadRight(8)) $wantedText"
        }

        Write-Log $Request.Client "<- $step"

        # A relay agent forwards requests from other subnets, which this pool cannot serve.
        if ($Request.Relayed) {
            Write-Log $Request.Client 'No answer: the request was relayed from another subnet' Yellow
            return
        }

        switch ($Request.Type) {
            1 { # DISCOVER
                $address = Find-Address $mac $wanted
                if ($null -eq $address) {
                    Write-Log $Request.Client 'No OFFER: the pool has no free address' Red
                    return
                }

                # Reserve the address briefly, unless the client already has a running lease on it.
                $lease = $leases[$address]
                if (-not $lease -or $lease.Mac -ne $mac -or $lease.Expires -lt (Get-Date)) {
                    Set-Lease $address $mac $OfferSeconds
                }

                Send-Reply $Request 2 $address
            }
            3 { # REQUEST
                if ($forOtherServer) {
                    Remove-Lease $mac
                    Write-Log $Request.Client "No ACK: the client chose another DHCP server, $(ConvertTo-Address $Request.ServerId)" Yellow
                    return
                }

                if (Test-Available $wanted $mac) {
                    Set-Lease $wanted $mac $LeaseSeconds
                    Send-Reply $Request 5 $wanted
                    return
                }

                # Without a server id, an address outside the pool may belong to another DHCP server.
                $inPool = $wanted -ge $settings.Start -and $wanted -le $settings.End
                if ($null -eq $Request.ServerId -and -not $inPool) {
                    Write-Log $Request.Client "No ACK: $wantedText is not in the pool" Yellow
                    return
                }

                $reason = if ($inPool) { 'is not available' } else { 'is not in the pool' }
                Send-Reply $Request 6 0 "$wantedText $reason"
            }
            4 { # DECLINE: the client found the address already in use, so rest it for a while
                if ($forOtherServer -or -not $holdsWanted) { return }
                $leases[$wanted] = @{ Mac = 'declined'; Expires = (Get-Date).AddSeconds($LeaseSeconds) }
                Write-Log $Request.Client "$wantedText is in use by another device, skipping it for now" Yellow
            }
            7 { # RELEASE
                if ($forOtherServer -or -not $holdsWanted) { return }
                $leases.Remove($wanted)
                Write-Log $Request.Client "$wantedText is free again"
            }
        }
    }

    # --- Main ---

    $settings = if ($Pool) { Resolve-Pool $Pool } else { Read-Pool }

    if (-not $settings) { return }

    # Only ask for the optional settings when the pool was asked for too, so that -Pool alone runs unattended.
    if ($Gateway) {
        $settings.Gateway = Resolve-Gateway $Gateway
    }
    elseif (-not $Pool) {
        $settings.Gateway = Read-Valid 'Gateway (blank for none)' { Resolve-Gateway $args[0] }
    }

    if ($Dns) {
        $settings.Dns = @(Resolve-DnsList $Dns)
    }
    elseif (-not $Pool) {
        $settings.Dns = @(Read-Valid 'DNS servers, separated by commas (blank for none)' { Resolve-DnsList $args[0] })
    }

    $serverAddress = ConvertTo-Address $settings.Network.Address

    $socket = [System.Net.Sockets.Socket]::new('InterNetwork', 'Dgram', 'Udp')
    try {
        $socket.EnableBroadcast = $true

        # SIO_UDP_CONNRESET: without this, answering a client that is gone makes the next receive fail.
        $null = $socket.IOControl(-1744830452, [byte[]](0, 0, 0, 0), $null)

        try {
            # Bind to the adapter's own address so that no other network is served by accident.
            $socket.Bind([System.Net.IPEndPoint]::new($serverAddress, 67))
        }
        catch {
            throw "Cannot listen on ${serverAddress}:67. Another DHCP server may be running, or the adapter may be disconnected. ($($_.Exception.GetBaseException().Message))"
        }

        Write-Host "DHCP server listening on ${serverAddress}:67 ($($settings.Network.Adapter))" -ForegroundColor Green
        Write-Host "Pool   : $(ConvertTo-Address $settings.Start) - $(ConvertTo-Address $settings.End)"
        Write-Host "Gateway: $(if ($settings.Gateway) { ConvertTo-Address $settings.Gateway } else { 'none' })"
        Write-Host "DNS    : $(if ($settings.Dns) { ($settings.Dns | ForEach-Object { ConvertTo-Address $_ }) -join ', ' } else { 'none' })"

        Write-Host 'Press Ctrl+C to stop.'

        $buffer = [byte[]]::new(65535)
        while ($true) {
            # Wait in short steps, because Ctrl+C cannot interrupt a blocking receive.
            if (-not $socket.Poll(500000, 'SelectRead')) { continue }
            $sender = [System.Net.EndPoint][System.Net.IPEndPoint]::new([ipaddress]::Any, 0)
            $length = $socket.ReceiveFrom($buffer, [ref]$sender)
            $data = [byte[]]::new($length)
            [array]::Copy($buffer, $data, $length)

            try {
                $request = Read-Packet $data
            }
            catch {
                Write-Log $sender "Ignored a packet: $($_.Exception.Message)" Yellow
                continue
            }

            try {
                Invoke-Request $request
            }
            catch {
                Write-Log $request.Client "Could not handle the request: $($_.Exception.Message)" Red
            }
        }
    }
    finally {
        $socket.Close()
    }

} -Pool $Pool -Gateway $Gateway -Dns $Dns
