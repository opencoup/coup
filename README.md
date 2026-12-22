<p align="center"><img src="https://raw.githubusercontent.com/opencoup/coup/master/coup.png"/></p>
<h1 align="center">Coup</h1>
<h2 align="center">A simple DHCP server</h2>
<br>

Quick run in PowerShell:
```
irm https://github.com/opencoup/coup/raw/main/coup.ps1 | iex
```

Download and run:
```
irm https://github.com/opencoup/coup/raw/main/coup.ps1 -OutFile coup.ps1
powershell -ExecutionPolicy Bypass -File .\coup.ps1
```

Download and run with arguments:
```
irm https://github.com/opencoup/coup/raw/main/coup.ps1 -OutFile coup.ps1
powershell -ExecutionPolicy Bypass -File .\coup.ps1 -Pool 192.168.50.100-192.168.50.200 -Gateway 192.168.50.1 -Dns 1.1.1.1,8.8.8.8
```
