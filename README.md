# OptiCapture — Offline Voice-First Hotspot Image Capture & Transfer

An ultra-fast, offline-capable local Wi-Fi Hotspot camera capture and transfer system designed for visually impaired (blind) users.

## Repository Structure

- `desktop-receiver/` — Asynchronous Rust TCP/UDP receiver (`desktop-receiver.exe`)
- `mobile-app/` — Accessible voice-first Flutter Android application (`app-release.apk`)
- `.github/workflows/build.yml` — GitHub Actions CI/CD pipeline building both binaries and publishing GitHub Releases

## Windows Firewall Rules (Run as Administrator)

Allow UDP discovery (`8888`) and TCP image transfer (`8080`) over the Windows Mobile Hotspot:

```powershell
New-NetFirewallRule -DisplayName "OptiCapture UDP Discovery (8888)" -Direction Inbound -Protocol UDP -LocalPort 8888 -Action Allow -Profile Any
New-NetFirewallRule -DisplayName "OptiCapture TCP Receiver (8080)" -Direction Inbound -Protocol TCP -LocalPort 8080 -Action Allow -Profile Any
```

## Desktop Receiver Usage

```powershell
.\desktop-receiver.exe
# Or override folder / ports:
.\desktop-receiver.exe --output-dir "D:\MyPhotos" --tcp-port 8080 --udp-port 8888
```
