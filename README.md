# Cockpit

A small macOS menu bar system monitor: CPU, GPU, RAM, disk and network at a glance, with an Activity Monitor style panel one click away.

One Swift file, no dependencies, no network access.

![Cockpit menu bar and panel](docs/screenshot.png)

## Features

- **Menu bar**: CPU, GPU and RAM usage, disk read/write and network down/up per second. Pick which ones to show under *Show in Menu Bar*. Values turn orange above 70% and red above 90% (RAM follows memory pressure).
- **Panel**
  - CPU history graph (system red, user blue, like Activity Monitor) with system / user / idle
  - GPU history graph and GPU memory in use
  - RAM breakdown: app, wired, compressed, swap and memory pressure
  - Disk throughput and free space
  - Network throughput
  - Top 5 processes by CPU and by memory
- Update interval of 1, 2 or 5 seconds, and Launch at Login.
- Click the panel to open Activity Monitor.

## Build

Requires macOS 14 or later and the Xcode command line tools (`xcode-select --install`).

```sh
./build.sh
```

This compiles `main.swift`, ad-hoc signs the app, installs it to `/Applications/Cockpit.app` and launches it. Enable *Launch at Login* from the menu to start it automatically.

## How it reads the numbers

| Metric | Source |
|---|---|
| CPU | `host_statistics` (`HOST_CPU_LOAD_INFO`) tick deltas |
| GPU | IOKit `IOAccelerator` → `PerformanceStatistics` |
| RAM | `host_statistics64` (`HOST_VM_INFO64`), `vm.swapusage`, `kern.memorystatus_vm_pressure_level` |
| Disk | IOKit `IOBlockStorageDriver` statistics, volume capacity of `/` |
| Network | `getifaddrs` byte counters of Wi-Fi/Ethernet/cellular interfaces (VPN tunnels skipped to avoid double counting) |
| Processes | `ps`, only while the panel is open |

## License

MIT, see [LICENSE](LICENSE).
