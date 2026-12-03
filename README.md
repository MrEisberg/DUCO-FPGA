# DUCO-FPGA (Tang Nano 20K + Verilator)

Hardware DUCO-S1 (Duino-Coin) SHA-1 miner in Verilog for the Sipeed Tang Nano 20K (`GW2AR-LV18QN88C8/I7`), with a Verilator C++ simulation backend and Python pool host.

## Project Structure

- `rtl/sha1_core.v` — Ultra-compact 3-stage pre-add SHA-1 core with shared linear message schedule (zero per-core message schedule FFs, single 2-input carry chain per stage, streaming 32-bit H4..H0 match).
- `rtl/duco_miner.v` — 25-core (`5×5` even-digit grid) lockstep DUCO-S1 miner with job-level rounds 0–9 midstate precomputation, single-port BSRAM impulse ROM, background `W_next[10..25]` pre-expansion, and pipelined round-76 early abort (74 cycles/batch, zero Kolka multi-miner penalty).
- `rtl/duco_top.v` — Tang Nano 20K top-level wrapper with 921600 8N1 UART, self-recovering RX parser, zero-stripped Double-Dabble BCD, hardware cycle counter, synchronized POR + S1 button reset, and onboard status LED (`led` on pin 15, blinks on each completed job).
- `rtl/uart_rx.v`, `rtl/uart_tx.v` — 8N1 UART transceiver.
- `rtl/pll_99m.v` — Gowin `rPLL` (`27 MHz -> 99.0 MHz`).
- `sim/tb_duco_miner.cpp` — Verilator unit testbench with 28 verified SHA-1 test vectors (0..100007, word-boundary crossings, and `max_nonce` boundaries).
- `sim/sim_server.cpp` — Persistent Verilator stdin/stdout job solver for live pool mining in simulation.
- `host/miner_host.py` — Python host miner supporting both `--backend sim` (Verilator) and `--backend serial` (Tang Nano 20K over USB-UART, default 921600 baud, `TCP_NODELAY`, auto-resync).
- `tangnano20k.cst` — Pin constraints for the Tang Nano 20K.
- `Makefile` — Simulation (`sim`, `sim-server`) and FPGA (`synth`, `pnr`, `pack`, `flash`, `flash-persist`) targets.

## Performance (Tang Nano 20K)

| Architecture | LUT4 | DFF | Clock | `Fmax` | Hashrate |
|---|---|---|---|---|---|
| Previous (`10-core` shift-reg + early abort) | 15,427 (74%) | 8,084 (51%) | 60.0 MHz | ~64.3 MHz | ~7.60 MH/s |
| **Current (`25-core` 5×5 shared-schedule + midstate + 3-stage pre-add)** | **11,439 (55%)** | **7,852 (50%)** | **99.0 MHz** | **102.64 MHz** | **~33.45 MH/s** |

## 1. Install Tools

Install **OSS CAD Suite** (includes Verilator, Yosys, `nextpnr-himbaechel`, `gowin_pack`, and `openFPGALoader`):
https://github.com/YosysHQ/oss-cad-suite-build/releases

Extract it and add its `bin/` directory to your `PATH`.

## 2. Run Verilator Simulation

Unit tests:
```bash
make sim
```

Live pool mining in Verilator simulation:
```bash
make sim-server
./host/miner_host.py --username YOUR_DUCO_USERNAME --miner-key YOUR_KEY --backend sim
```

## 3. Build & Flash to Tang Nano 20K

> **Cable note**: Use a **USB-A to USB-C data cable** (some Tang Nano 20K boards do not enumerate over USB-C to USB-C). On Linux, ensure your user is in the `uucp` (Arch) or `dialout` (Debian/Ubuntu) group to access `/dev/ttyUSB1`.

Flash to **SRAM** (temporary, lost on power cycle):
```bash
make flash
```

Or flash to **onboard SPI flash** (persistent across unplugging/reboots):
```bash
make flash-persist
```

Start mining (no `pyserial` required on Linux — built-in `termios` fallback is included):
```bash
./host/miner_host.py --username YOUR_DUCO_USERNAME --miner-key YOUR_KEY --backend serial --port /dev/ttyUSB1
```

Onboard controls:
- `led` (pin 15): blinks once on each completed job
- Button `S1` (pin 88): hardware reset (Power-On Reset runs automatically on boot)

### Windows Setup

1. **Toolchain**: Download the Windows build of **OSS CAD Suite** (`oss-cad-suite-windows-x64-...`) and run `environment.bat` in your terminal.
2. **USB Driver**: Use [Zadig](https://zadig.akeo.ie/) to install `WinUSB` on the Tang Nano 20K's JTAG interface (**Interface 0**) for `openFPGALoader`, leaving **Interface 1** as a standard `COMx` serial port.
3. **Flash & Mine**: Install `pyserial` (`pip install pyserial`), flash with `make flash-persist`, and run:
   ```cmd
   python host\miner_host.py --username YOUR_DUCO_USERNAME --miner-key YOUR_KEY --backend serial --port COM3
   ```
