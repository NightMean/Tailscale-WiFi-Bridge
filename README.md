# Tailscale WiFi Bridge

Turn any Windows 10/11 PC into an ad-hoc Wi-Fi Access Point and transparent L3 NAT gateway that bridges client devices directly into your private [Tailscale](https://tailscale.com) network (Tailnet), local LAN, and the Internet.

Connected devices require **no Tailscale client installation, no configuration profiles, and no root/jailbreak**.

---

## Use Cases

* **Unmanaged & IoT Devices:** Connect devices that cannot run Tailscale natively—such as Smart TVs, Apple TV, gaming consoles (PlayStation, Xbox, Nintendo Switch), microcontrollers (ESP32, Raspberry Pi Pico W), IP cameras, and network printers.
* **Travel Router Replacement:** When staying in hotels, Airbnbs, or using mobile hotspot tethering, turn your laptop into a portable travel router. All your companion devices connect to a single Wi-Fi SSID and immediately gain access to your home lab, NAS, internal DNS, and Tailscale Exit Nodes.
* **Guest & Lab Access:** Provide temporary Tailnet access to client or friend devices without having to invite their accounts into your Tailscale organization or install software on their phones.
* **Zero Tailscale Admin Approval:** Because the host PC acts as an outbound NAT gateway using its existing Tailscale identity, **no subnet routes (`--advertise-routes`) need to be approved** in your Tailscale admin console.

---

## Architecture & Packet Flow

```mermaid
graph TD
    subgraph Clients["Client Devices (No Tailscale installed)"]
        TV["Smart TV / Apple TV\n192.168.137.x"]
        Console["Console / Switch\n192.168.137.x"]
        Phone["Guest Phone / Tablet\n192.168.137.x"]
        IoT["Microcontroller / IoT\n192.168.137.x"]
    end

    subgraph Host["Windows Host (Tailscale WiFi Bridge)"]
        AP["Wi-Fi Mobile Hotspot AP\nSSID: WiFi_Hotspot\nGateway: 192.168.137.1"]
        NAT["Windows WinNAT Engine\n(New-NetNat)"]
        FWD["IPv4 Interface Forwarding\n(Set-NetIPInterface)"]
        LocalFW["Windows Firewall\nAllow clients to Host PC"]
    end

    subgraph Networks["Target Networks"]
        Tailnet["Tailscale Mesh (100.64.0.0/10)\nHome Lab / NAS / Servers / Exit Nodes"]
        Internet["Public Internet\n(Via Host Wi-Fi / Ethernet NIC)"]
        LAN["Local Physical LAN\n(192.168.1.0/24)"]
    end

    TV --> AP
    Console --> AP
    Phone --> AP
    IoT --> AP

    AP --> FWD
    FWD --> NAT
    NAT --> LocalFW

    NAT -->|Destination: 100.x.y.z| Tailnet
    NAT -->|Destination: Public Web| Internet
    NAT -->|Destination: Local Subnet| LAN
```

---

## Features

- **Automated WinRT Tethering:** Manages the native Windows Mobile Hotspot service programmatically via the `Windows.Networking.NetworkOperators.NetworkOperatorTetheringManager` WinRT API.
- **Kernel-Level NAT Routing:** Sets up Windows WinNAT (`New-NetNat`) and toggles IPv4 forwarding across connected network interfaces.
- **Safe Self-Elevation & Dual-Engine PowerShell Bridge:** WinRT tethering projections in .NET are historically unstable or non-functional under PowerShell 7+ Core. This script detects when it is launched under PS7 or without elevation, passes your settings to the new process in encrypted form, and relaunches under elevated **Windows PowerShell 5.1**.
- **Conflict Detection:** Scans existing WinNAT configurations (such as WSL2, Docker Desktop, or Hyper-V Default Switch) and refuses to overwrite foreign NATs to prevent system networking disruption.
- **Stateful Teardown & Restoration:** Persists pre-existing interface forwarding flags to `%ProgramData%\TailscaleWiFiBridge\state.json`. When stopped, it restores the original interface forwarding states, removes the dynamic WinNAT prefix, deletes firewall rules, and cleanly stops tethering.
- **Host PC Access Firewall Control:** Automatically manages inbound firewall rules so connected devices can communicate with local development servers or fileshares hosted on the host laptop.

---

## Prerequisites

1. **Operating System:** Windows 10 (version 1809+) or Windows 11.
2. **Wi-Fi Adapter:** Wireless network adapter supporting Wi-Fi Direct / Hosted Network / Tethering (virtually all modern laptop Wi-Fi cards).
3. **Tailscale:** Tailscale for Windows installed, logged in, and in a **Running** state.
4. **Permissions:** Administrator access (the script automatically prompts for UAC elevation if launched unelevated).

---

## Quick Start

### 1. Launch with Default Settings

Open PowerShell and execute:

```powershell
.\Tailscale-WiFi-Bridge.ps1
```

By default, the script creates:
- **SSID:** `WiFi_Hotspot`
- **Password:** `12345678`
- **Host Access:** Enabled (clients can access services running on this PC)

> [!WARNING]
> The default password is public. Anyone in Wi-Fi range who knows it can reach your Tailnet and your LAN. Set your own password with `-Password`.

### 2. Custom Wi-Fi Credentials via CLI

You can specify a custom SSID and secure passphrase directly:

```powershell
.\Tailscale-WiFi-Bridge.ps1 -SSID "MyPrivateBridge" -Password "SecretPassphrase123"
```

To start without the firewall rule that lets clients reach services on this PC:

```powershell
.\Tailscale-WiFi-Bridge.ps1 -SSID "GuestTailnet" -Password "GuestPass123" -AllowAccessToThisPC $false
```

This does not isolate the PC. Clients can still reach services that your other Windows Firewall rules allow.

### 3. Start or Stop Without the Menu

Run them from an elevated prompt to avoid the UAC dialog. The exit code is `0` on success.

```powershell
.\Tailscale-WiFi-Bridge.ps1 -Start -SSID "MyPrivateBridge" -Password "SecretPassphrase123"
```

```powershell
.\Tailscale-WiFi-Bridge.ps1 -Stop
```

`powershell -File` cannot pass `$false` to a script. To turn off host access from another program, use `powershell -Command "& '.\Tailscale-WiFi-Bridge.ps1' -Start -AllowAccessToThisPC 0"`.

---

## Interactive Console Menu

When launched, the script presents an interactive dashboard:

```text
==========================================
        Tailscale WiFi Bridge             
==========================================

PowerShell      : 5.1.26100.2161
Administrator   : Yes

1. START hotspot + NAT routing
2. STOP hotspot + restore configuration
3. Show status / NAT sessions
4. Exit

------------------------------------------
Select an option (1-4):
```

### Options Overview:
* **`1. START hotspot + NAT routing`:**
  - Verifies prerequisites and active Tailscale connection.
  - Saves current forwarding states to `%ProgramData%\TailscaleWiFiBridge\state.json`.
  - Restarts Windows Internet Connection Sharing (ICS) if it is running.
  - Adds a temporary route to your DNS server if a Tailscale subnet route covers it.
  - Configures and starts the Windows Mobile Hotspot AP.
  - Detects the newly provisioned hotspot adapter and subnet (e.g. `192.168.137.0/24`).
  - Enables IPv4 interface forwarding and provisions the WinNAT router.
  - Adds a scoped Windows Firewall rule allowing traffic from hotspot clients to the host PC.
* **`2. STOP hotspot + restore configuration`:**
  - Reads `%ProgramData%\TailscaleWiFiBridge\state.json`.
  - Stops the Mobile Hotspot tethering service.
  - Removes the dynamic firewall rule.
  - Removes the WinNAT configuration.
  - Reverts all network interface forwarding settings to their exact previous states, and checks that Windows does not change them again.
  - Removes the temporary DNS route.
  - Reports each step that fails and keeps the state file, so you can run STOP again.
* **`3. Show status / NAT sessions`:**
  - Displays Tailscale backend state and assigned Tailscale 100.x IPs.
  - Displays Mobile Hotspot operational status, and the SSID and password while it is on.
  - Lists active WinNAT sessions with source/destination IP mappings and ports.
  - Lists connected IPv4 interface indices, forwarding flags, and metrics.

---

## Parameters & Environment Overrides

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `-SSID` | String (1-32 chars) | `WiFi_Hotspot` | The Wi-Fi network name broadcast by the host PC. |
| `-Password` | String (8-63 chars) | `12345678` | WPA2-Personal passphrase for client authentication. |
| `-AllowAccessToThisPC` | Boolean | `$true` | When `$true`, creates an inbound firewall rule permitting hotspot clients to access services on the host PC. |
| `-Start` | Switch | Off | Starts the bridge without the menu. |
| `-Stop` | Switch | Off | Stops the bridge and restores the configuration without the menu. |

When the script elevates itself, it encrypts these values with Windows DPAPI (machine scope) and passes them to the elevated process. The Wi-Fi password does not appear in plain text on the command line, but a user on this PC who can read that command line can decrypt it.

---

## How It Works Under the Hood

### 1. WinRT Tethering Dispatch
Windows Mobile Hotspot is powered by Windows Runtime (WinRT) APIs under `Windows.Networking.NetworkOperators`. PowerShell lacks native `await` syntax for WinRT's `IAsyncOperation<T>` and `IAsyncAction` primitives. The script uses reflection over `[System.WindowsRuntimeSystemExtensions]::AsTask()` to unwrap asynchronous tasks synchronously.

### 2. Interface Discovery & Dynamic CIDR Calculation
Once the hotspot starts, the script queries `Get-NetIPAddress` for the virtual Wi-Fi Direct tethering adapter (standardized at `192.168.137.1` or dynamically assigned). It performs bitwise subnet mask calculations to determine the exact CIDR block (e.g., `192.168.137.0/24`).

### 3. WinNAT & IPv4 Packet Forwarding
Unlike simple ICS (Internet Connection Sharing) bridges which can interfere with VPN adapters, `New-NetNat` hooks directly into the Windows TCP/IP stack at layer 3:
1. `Set-NetIPInterface -Forwarding Enabled` instructs Windows kernel networking to forward packets arriving on the Wi-Fi adapter to other interfaces.
2. Because the host's route table already has routes for:
   - `100.64.0.0/10` -> Tailscale virtual adapter
   - `0.0.0.0/0` -> Physical default gateway / Wi-Fi
   - Subnet routes -> Tailscale tunnel
3. Packets from client devices destined for Tailscale IPs (or the internet) are translated by WinNAT and routed seamlessly out through the appropriate adapter.

---

## Troubleshooting

### Error: "An existing WinNAT configuration was found"
Windows only allows a single internal WinNAT configuration prefix at a time. If you run WSL2, Docker with NAT drivers, or Hyper-V NAT switches:
1. Inspect the existing NAT with:
   ```powershell
   Get-NetNat
   ```
2. If it is an orphaned or leftover NAT from a previous session, you can remove it with:
   ```powershell
   Remove-NetNat -Name "<NatName>"
   ```

### Error: "Tailscale is not connected"
Ensure Tailscale is running on the host PC:
```powershell
tailscale status
tailscale up
```

### Websites do not open on the host PC while the hotspot is on
This occurs when Tailscale accepts a subnet route for the network that the host PC is on. Windows then sends its DNS queries into the Tailscale route and gets no answer. START prevents this with a direct route to the DNS server. If you connect to a different network while the bridge is on, run STOP and START again.

### Internet Connection Sharing crashes
The Windows sharing service can crash in `ipnathlp.dll` when a hotspot starts. This was seen when the service had run for many hours, for example because WSL uses it. START restarts the service to prevent this. If WSL is running, its network connection can stop for a short time.

### Hotspot Stops Automatically When Idle
Windows Mobile Hotspot includes a power-saving timeout that shuts down tethering if no clients connect within a few minutes. Connect at least one client promptly after starting the bridge.

---

## Repository Structure

```text
Tailscale-WiFi-Bridge/
├── Tailscale-WiFi-Bridge.ps1  # Main executable script
├── .gitignore                 # Standard repository ignores
├── LICENSE                    # MIT license
└── README.md                  # Documentation and architecture guide
```

---

## Support this project

<p align="center"><sub><sub>
  <a href="https://github.com/sponsors/NightMean"><img src="https://raw.githubusercontent.com/NightMean/NightMean/main/assets/sponsors/sponsor-github.png" width="184" height="37" alt="Sponsor NightMean on GitHub"></a>
  <a href="https://www.buymeacoffee.com/nightmean"><img src="https://raw.githubusercontent.com/NightMean/NightMean/main/assets/sponsors/sponsor-buy-me-a-coffee.png" width="132" height="37" alt="Buy me a coffee"></a>
  <a href="https://ko-fi.com/nightmean"><img src="https://raw.githubusercontent.com/NightMean/NightMean/main/assets/sponsors/sponsor-ko-fi.png" width="184" height="37" alt="Support me on Ko-fi"></a>
</sub></sub></p>

---

## License

MIT License. See [LICENSE](LICENSE) for details.
