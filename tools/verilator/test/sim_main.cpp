#include "Vcounter.h"
#include "verilated.h"
#include <cstdio>

// Required by the Verilated runtime when SystemC is not used.
double sc_time_stamp() { return 0; }

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    Vcounter* dut = new Vcounter;
    dut->rst = 1;
    for (int c = 0; c < 3; ++c) { dut->clk = 0; dut->eval(); dut->clk = 1; dut->eval(); }
    dut->rst = 0;
    for (int c = 0; c < 8; ++c) {
        dut->clk = 0; dut->eval();
        dut->clk = 1; dut->eval();
        std::printf("cycle %2d  cnt = %3u\n", c, (unsigned)dut->cnt);
    }
    dut->final();
    delete dut;
    std::puts("SIM_OK");
    return 0;
}
