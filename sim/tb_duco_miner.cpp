#include <verilated.h>
#include "Vduco_miner.h"

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>

static void set_base_hash(Vduco_miner* dut, const std::string& ascii40) {
    // base_hash[319:0]: byte 0 at MSB [319:312], byte 39 at LSB [7:0]
    // VlWide<10>: word 0 is [31:0], word 9 is [319:288]
    for (int w = 0; w < 10; ++w) {
        uint32_t val = 0;
        for (int b = 0; b < 4; ++b) {
            int byte_idx = (9 - w) * 4 + b;
            val = (val << 8) | static_cast<uint8_t>(ascii40[byte_idx]);
        }
        dut->base_hash[w] = val;
    }
}

static uint32_t hex_to_u32(const std::string& s, size_t offset) {
    return static_cast<uint32_t>(std::stoul(s.substr(offset, 8), nullptr, 16));
}

static void set_target_hash(Vduco_miner* dut, const std::string& hex40) {
    // target_hash[159:0]: MSB [159:128] is hex[0..7], LSB [31:0] is hex[32..39]
    for (int w = 0; w < 5; ++w) {
        dut->target_hash[w] = hex_to_u32(hex40, (4 - w) * 8);
    }
}

static void tick(Vduco_miner* dut) {
    dut->clk = 0;
    dut->eval();
    dut->clk = 1;
    dut->eval();
}

static bool run_test(
    Vduco_miner* dut,
    const char* name,
    const std::string& base_hash,
    const std::string& target_hash,
    uint32_t max_nonce,
    bool expect_found,
    uint32_t expected_nonce
) {
    set_base_hash(dut, base_hash);
    set_target_hash(dut, target_hash);
    dut->max_nonce = max_nonce;

    dut->start = 1;
    tick(dut);
    dut->start = 0;

    uint64_t cycles = 0;
    const uint64_t timeout = 2000000;
    while (!dut->done && cycles < timeout) {
        tick(dut);
        cycles++;
    }

    if (!dut->done) {
        std::printf("[FAIL] %s: timed out after %llu cycles\n", name, (unsigned long long)cycles);
        return false;
    }

    bool ok = (dut->found == expect_found) && (!expect_found || dut->found_nonce == expected_nonce);
    double hashrate_27mhz = (expect_found && cycles > 0)
        ? (static_cast<double>(expected_nonce + 1) * 27000000.0 / static_cast<double>(cycles))
        : 0.0;

    std::printf(
        "[%s] %s: found=%d nonce=%u cycles=%llu (est. %.2f kH/s @ 27 MHz)\n",
        ok ? "PASS" : "FAIL",
        name,
        dut->found,
        dut->found_nonce,
        (unsigned long long)cycles,
        hashrate_27mhz / 1000.0
    );
    return ok;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vduco_miner* dut = new Vduco_miner;

    // Reset
    dut->rst_n = 0;
    dut->start = 0;
    dut->max_nonce = 0;
    for (int i = 0; i < 4; ++i) tick(dut);
    dut->rst_n = 1;
    tick(dut);

    const std::string base = "a94a8fe5ccb19ba61c4c0873d391e987982fbbd3";
    bool all_ok = true;

    all_ok &= run_test(dut, "Nonce 0 (exact max=0)", base, "ca9440f75df039a5a9d2d47c79ed5846e55f1cd8", 0,      true,  0);
    all_ok &= run_test(dut, "Nonce 9",               base, "9c6b90a956946d1108aff6f83cecd5c46344c705", 9,      true,  9);
    all_ok &= run_test(dut, "Nonce 10",              base, "00b63e94fd0aee73a00b0ecd98b77add2a942fba", 10,     true,  10);
    all_ok &= run_test(dut, "Nonce 42",              base, "0a3c0241294f89ef0e76b1e8650a6d6d3f527040", 100,    true,  42);
    all_ok &= run_test(dut, "Nonce 49",              base, "fdf4044ac7ed488e5bfca57868af09626aeb6b61", 49,     true,  49);
    all_ok &= run_test(dut, "Nonce 50",              base, "450a79c7fb994fa93949abe743ab181ec2420c8e", 50,     true,  50);
    all_ok &= run_test(dut, "Nonce 99",              base, "b654526daee9558bd0aba4291ea1dd7eaadbf180", 99,     true,  99);
    all_ok &= run_test(dut, "Nonce 100",             base, "584a964af069a54ec57ac1f24daafd6f38b5e53f", 100,    true,  100);
    all_ok &= run_test(dut, "Nonce 149",             base, "6956b2c6e8d390d3e63082ebeca7cea5bab29b17", 199,    true,  149);
    all_ok &= run_test(dut, "Nonce 150",             base, "e295bc1957cb77a079fcd7674533749c2f6503f9", 200,    true,  150);
    all_ok &= run_test(dut, "Nonce 200",             base, "df0fa516e9130c148848d09c07adc5f46fa649a9", 200,    true,  200);
    all_ok &= run_test(dut, "Nonce 250",             base, "04ae95f91ae917546f000baf2c19f62b7ddb9eb4", 250,    true,  250);
    all_ok &= run_test(dut, "Nonce 307 (odd 100s)",  base, "fd8fe97c7136b269b0649657a2ef17305425238a", 307,    true,  307);
    all_ok &= run_test(dut, "Nonce 399 (grp3 max)",  base, "ff426ecd580aec5bc6e1d113908ad50351240a3e", 399,    true,  399);
    all_ok &= run_test(dut, "Nonce 400",             base, "0ecd54e219af3e09cc21ec21ba00d6631f0c2767", 400,    true,  400);
    all_ok &= run_test(dut, "Nonce 999",             base, "ff5198d4fa3f476bff565d327850917baa0f8ea8", 1049,   true,  999);
    all_ok &= run_test(dut, "Nonce 1000",            base, "0d2555eee5e08ae6f9bab75d2337912c34403cfa", 1050,   true,  1000);
    all_ok &= run_test(dut, "Nonce 1234",            base, "fccde712301b262a8e3a29f097aeda62c0570349", 2000,   true,  1234);
    all_ok &= run_test(dut, "Nonce 9999",            base, "e4fbcbfc01a5a4409a268c0ddfee2049cadae1c9", 10049,  true,  9999);
    all_ok &= run_test(dut, "Nonce 10000 (W10->11)", base, "327028a38532d46c3d61648142eee827ac360c1a", 10050,  true,  10000);
    all_ok &= run_test(dut, "Nonce 10049",           base, "648635f39515809c953b9b937bac33b6452a1f88", 10099,  true,  10049);
    all_ok &= run_test(dut, "Nonce 10050",           base, "baa1579c9a7bbe0177d5f25a5993af4e53b8b8e1", 10100,  true,  10050);
    all_ok &= run_test(dut, "Nonce 10117 (grp3 5d)", base, "9bc07c27469156ec415592e8302a1c1a1a16a14e", 10117,  true,  10117);
    all_ok &= run_test(dut, "Nonce 100007 (6-dig)",  base, "92a400e30feb9f1ae2af7897b6f6b305d36f24fa", 100057, true,  100007);
    all_ok &= run_test(dut, "Over max (307>250)",    base, "fd8fe97c7136b269b0649657a2ef17305425238a", 250,    false, 0);
    all_ok &= run_test(dut, "Just over max (42>41)", base, "0a3c0241294f89ef0e76b1e8650a6d6d3f527040", 41,     false, 0);
    all_ok &= run_test(dut, "Not found (max=50)",    base, "ffffffffffffffffffffffffffffffffffffffff", 50,     false, 0);
    all_ok &= run_test(dut, "Not found (max=0)",     base, "ffffffffffffffffffffffffffffffffffffffff", 0,      false, 0);

    delete dut;
    return all_ok ? 0 : 1;
}
