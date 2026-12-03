#!/usr/bin/env python3
"""
Host miner for DUCO-FPGA.
Connects to a Duino-Coin pool over TCP, dispatches jobs to either the Verilator
simulation server (--backend sim) or a Tang Nano 20K over UART (--backend serial),
and submits found nonces back to the pool.
"""

import argparse
import json
import os
import random
import socket
import subprocess
import sys
import time
import urllib.request


class Colors:
    def __init__(self, enabled: bool):
        if enabled and os.name == "nt":
            os.system("")  # Enable ANSI escape sequences on Windows 10+
        self.RESET = "\033[0m" if enabled else ""
        self.DIM = "\033[90m" if enabled else ""
        self.BOLD = "\033[1m" if enabled else ""
        self.GREEN = "\033[92m" if enabled else ""
        self.RED = "\033[91m" if enabled else ""
        self.YELLOW = "\033[93m" if enabled else ""
        self.CYAN = "\033[96m" if enabled else ""


def fmt_hashrate(hs: float) -> str:
    if hs >= 1_000_000:
        return f"{hs / 1_000_000:.2f} MH/s"
    if hs >= 1_000:
        return f"{hs / 1_000:.2f} kH/s"
    return f"{hs:.0f} H/s"


def ts() -> str:
    return time.strftime("%H:%M:%S")


def get_pool(timeout: float = 10.0) -> tuple[str, int]:
    req = urllib.request.Request(
        "https://server.duinocoin.com/getPool",
        headers={"User-Agent": "DUCO-FPGA/0.1"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8"))
        return data["ip"], int(data["port"])


class SimBackend:
    def __init__(self, bin_path: str):
        self.proc = subprocess.Popen(
            [bin_path],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            bufsize=1,
        )

    def solve(self, base_hash: str, target_hash: str, max_nonce: int) -> tuple[bool, int, int]:
        assert self.proc.stdin is not None and self.proc.stdout is not None
        self.proc.stdin.write(f"{base_hash},{target_hash},{max_nonce}\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline().strip()
        if not line or line.startswith("ERR"):
            raise RuntimeError(f"Sim error: {line}")
        found_s, nonce_s, cycles_s = line.split(",")
        return found_s == "1", int(nonce_s), int(cycles_s)

    def close(self) -> None:
        self.proc.terminate()
        self.proc.wait(timeout=3)


class SerialBackend:
    def __init__(self, port: str, baud: int):
        self._use_pyserial = False
        self._rx_buf = b""
        try:
            import serial  # type: ignore
            self.ser = serial.Serial(port, baudrate=baud, timeout=60)
            self._use_pyserial = True
        except ImportError:
            import os
            import select
            import termios

            self._os = os
            self._select = select
            self._termios = termios
            baud_map = {
                9600: termios.B9600,
                19200: termios.B19200,
                38400: termios.B38400,
                57600: termios.B57600,
                115200: termios.B115200,
                230400: termios.B230400,
                460800: termios.B460800,
                921600: termios.B921600,
                1000000: termios.B1000000,
            }
            if baud not in baud_map:
                raise RuntimeError(f"Unsupported baud rate {baud} without pyserial")
            self.fd = os.open(port, os.O_RDWR | os.O_NOCTTY)
            attrs = termios.tcgetattr(self.fd)
            attrs[0] = 0
            attrs[1] = 0
            attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
            attrs[3] = 0
            attrs[4] = baud_map[baud]
            attrs[5] = baud_map[baud]
            termios.tcsetattr(self.fd, termios.TCSANOW, attrs)
        self.resync()

    def resync(self) -> None:
        self._rx_buf = b""
        if self._use_pyserial:
            self.ser.reset_input_buffer()
            self.ser.reset_output_buffer()
            self.ser.write(b"\n")
            self.ser.flush()
            time.sleep(0.02)
            self.ser.reset_input_buffer()
        else:
            self._termios.tcflush(self.fd, self._termios.TCIOFLUSH)
            self._os.write(self.fd, b"\n")
            time.sleep(0.02)
            self._termios.tcflush(self.fd, self._termios.TCIOFLUSH)

    def solve(self, base_hash: str, target_hash: str, max_nonce: int) -> tuple[bool, int, int]:
        payload = f"{base_hash},{target_hash},{max_nonce}\n".encode("ascii")
        try:
            if self._use_pyserial:
                self.ser.write(payload)
                self.ser.flush()
                line = self.ser.readline().decode("ascii", errors="replace").strip()
            else:
                self._os.write(self.fd, payload)
                while b"\n" not in self._rx_buf:
                    r, _, _ = self._select.select([self.fd], [], [], 60.0)
                    if not r:
                        raise RuntimeError("FPGA serial timeout")
                    chunk = self._os.read(self.fd, 128)
                    if not chunk:
                        raise RuntimeError("FPGA serial EOF")
                    self._rx_buf += chunk
                raw_line, self._rx_buf = self._rx_buf.split(b"\n", 1)
                line = raw_line.decode("ascii", errors="replace").strip()
            if not line or line.startswith("ERR"):
                raise RuntimeError(f"FPGA serial error: {line}")
            found_s, nonce_s, cycles_s = line.split(",")
            return found_s == "1", int(nonce_s), int(cycles_s)
        except Exception:
            self.resync()
            raise

    def close(self) -> None:
        if self._use_pyserial:
            self.ser.close()
        else:
            self._os.close(self.fd)


def mine_loop(args: argparse.Namespace) -> None:
    c = Colors(not args.no_color and sys.stdout.isatty())
    if args.backend == "sim":
        backend = SimBackend(args.sim_bin)
    else:
        backend = SerialBackend(args.port, args.baud)

    good_shares = 0
    bad_shares = 0
    total_hashes = 0
    total_time = 0.0

    try:
        while True:
            try:
                host, port = (args.host, args.port_num) if args.host else get_pool()
                print(f"{c.DIM}{ts()}{c.RESET} {c.CYAN}[INFO]{c.RESET} Connecting to {host}:{port} ...")
                with socket.create_connection((host, port), timeout=15) as sock:
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    f = sock.makefile("rw", encoding="utf-8", newline="\n")
                    version = f.readline().strip()
                    print(f"{c.DIM}{ts()}{c.RESET} {c.CYAN}[INFO]{c.RESET} Connected (server v{version})")

                    while True:
                        # Pool protocol: JOB,username,difficulty,mining_key,extra
                        f.write(f"JOB,{args.username},{args.diff},{args.miner_key},\n")
                        f.flush()

                        job_line = f.readline().strip()
                        if not job_line:
                            print(f"{c.DIM}{ts()}{c.RESET} {c.YELLOW}[WARN]{c.RESET} Empty response from server, reconnecting...")
                            break

                        parts = job_line.split(",")
                        if len(parts) < 3:
                            print(f"{c.DIM}{ts()}{c.RESET} {c.YELLOW}[WARN]{c.RESET} Unexpected server message: {job_line}")
                            break

                        base_hash, target_hash, difficulty_s = parts[0], parts[1], parts[2]
                        max_nonce = 100 * int(difficulty_s)

                        t0 = time.perf_counter()
                        found, nonce, cycles = backend.solve(base_hash, target_hash, max_nonce)
                        dt = max(time.perf_counter() - t0, 1e-9)

                        if not found:
                            print(f"{c.DIM}{ts()}{c.RESET} {c.YELLOW}[WARN]{c.RESET} Nonce not found within {max_nonce}")
                            continue

                        hashrate = (nonce + 1) / dt
                        total_hashes += nonce + 1
                        total_time += dt
                        avg_hr = total_hashes / total_time

                        # Share submission: nonce,hashrate,software,rigid,chip_id,wallet_id
                        f.write(
                            f"{nonce},{hashrate:.2f},{args.software},"
                            f"{args.rig_id},{args.chip_id},{args.wallet_id}\n"
                        )
                        f.flush()

                        feedback = f.readline().strip()
                        is_good = "GOOD" in feedback
                        if is_good:
                            good_shares += 1
                            tag = f"{c.GREEN}[GOOD]{c.RESET}"
                        else:
                            bad_shares += 1
                            tag = f"{c.RED}[{feedback or 'BAD'}]{c.RESET}"

                        total_shares = good_shares + bad_shares
                        cyc_str = f" cycles={cycles}" if cycles > 0 else ""
                        print(
                            f"{c.DIM}{ts()}{c.RESET} {tag} #{total_shares:<3} "
                            f"{c.BOLD}{fmt_hashrate(hashrate):>10}{c.RESET} "
                            f"{c.DIM}({dt:5.2f}s){c.RESET} "
                            f"diff={difficulty_s:<7} nonce={nonce}{cyc_str} "
                            f"{c.DIM}[avg {fmt_hashrate(avg_hr)}, {good_shares}/{total_shares}]{c.RESET}"
                        )
            except (OSError, ValueError, RuntimeError) as exc:
                print(f"{c.DIM}{ts()}{c.RESET} {c.RED}[ERROR]{c.RESET} {exc} — retrying in 5s...")
                time.sleep(5)
    finally:
        backend.close()


def main() -> None:
    parser = argparse.ArgumentParser(description="DUCO-FPGA Host Miner")
    parser.add_argument("--username", required=True, help="Duino-Coin username")
    parser.add_argument("--miner-key", default="", help="Duino-Coin mining key (required if enabled on account)")
    parser.add_argument("--rig-id", default="DUCO-FPGA", help="Rig identifier")
    parser.add_argument("--diff", default="LOW", help="Job difficulty (LOW, MEDIUM, NET, etc.)")
    parser.add_argument("--software", default="FPGA Miner 1.0", help="Software version string")
    parser.add_argument("--chip-id", default=f"DUCOID{random.randint(10000000, 99999999)}", help="Chip ID (random by default)")
    parser.add_argument("--wallet-id", default=str(random.randint(100000, 9999999)), help="Wallet ID (random by default)")
    parser.add_argument("--backend", choices=["sim", "serial"], default="sim")
    parser.add_argument("--sim-bin", default="./obj_dir/server/Vduco_sim_server")
    parser.add_argument("--port", default="/dev/ttyUSB1", help="Serial port for FPGA")
    parser.add_argument("--baud", type=int, default=921600, help="Serial baud rate")
    parser.add_argument("--host", default=None, help="Optional pool IP/hostname")
    parser.add_argument("--port-num", type=int, default=2813, help="Optional pool port")
    parser.add_argument("--no-color", action="store_true", help="Disable ANSI colors")
    args = parser.parse_args()

    try:
        mine_loop(args)
    except KeyboardInterrupt:
        print("\n[INFO] Stopped by user.")
        sys.exit(0)


if __name__ == "__main__":
    main()
