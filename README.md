# Vulkan RustingStrata engine for Raspberry Pi 5

This repo is part of the [MI50 on Raspberry Pi 5](https://github.com/kotowski-app/rpi5-mi50) project — it requires that prepared box and won't run on a regular system.

Purpose: build an optimized package whenever a new stable [RustingStrata](https://github.com/RustingStudio/RustingStrata) release lands.

The `LICENSE` in this repo (GPLv3) covers only the packaging scripts here; the upstream engine is under the license in the upstream repo.
`build.sh` fetches the latest stable upstream tag and cross-builds
`rustingstrata-vulkan_<ver>_arm64.deb` with tuned `models.toml` and a systemd unit.

The deb ships `rustingstrata.service`, not auto-enabled on install; settings are optimized
for the MI50 32 GB. The service runs as a dedicated `rustingstrata` system user
(created via `sysusers.d`); `models.toml` points at `/var/lib/rustingstrata/models/`
— edit it (or symlink that path) to wherever your models live.

> [!IMPORTANT]
> The server serves plain HTTP on port 8089 on all interfaces — unsafe outside a
> trusted LAN. For production, bind it to localhost and put a reverse proxy with
> proper SSL in front.

to install, take the .deb from the [latest release](https://github.com/kotowski-app/rustingstrata-vulkan-rpi5-mi50/releases/latest) and run on the Pi:

    sudo apt install ./rustingstrata-vulkan_<version>_arm64.deb

(apt, not `dpkg -i`, so deps get resolved.)

The build targets **Raspberry Pi OS (Trixie)** — Debian 13.

`sudo apt remove` keeps your edits to `/etc/rustingstrata/models.toml` (it's a conffile —
your changes always survive); `sudo apt purge` removes the config too.

## Optimizations

What differs from a default RustingStrata build:

- **Vulkan backend on** — no flag needed; `ash` loads the driver at runtime and the
  SPIR-V is committed upstream (no glslang tooling).
- **CPU-tuned flags** — `-C target-cpu=cortex-a76` when cross-building (the Pi 5's ARMv8.2-A +
  dotprod + fp16), `-C target-cpu=native` on native builds.
- **Release** profile (`--release`); upstream already sets `opt-level=3`, `codegen-units=1`,
  `lto="thin"`.

## Build manually

Tested on Ubuntu 24.04 amd64 — cross-builds the arm64 .deb:

    sudo apt install git file dpkg-dev gcc-aarch64-linux-gnu libc6-dev-arm64-cross \
        mmdebstrap qemu-user-static
    rustup target add aarch64-unknown-linux-gnu
    ./build.sh --print-latest    # is there a new stable tag?
    make deb                     # artifact: build/out/rustingstrata-vulkan_<version>_arm64.deb

First run creates the arm64 sysroot (~1 GB download, uses sudo), reused afterwards.

## CI/CD

Releases build automatically when a new stable RustingStrata version appears (checked daily).
Seeing no recent releases? GitHub disables scheduled workflows after 60 days of repo
inactivity — the check resumes after the next push.