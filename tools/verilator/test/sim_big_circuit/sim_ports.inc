// 由 tools/verilator/build_model.ps1 自动生成，不要手改
#define SWSIM_IN_COUNT 3
#define SWSIM_OUT_COUNT 2

static const char *const SW_IN_NAMES[] = {
    "clk",
    "a",
    "b",
};

static const char *const SW_OUT_NAMES[] = {
    "y",
    "q",
};


#define _SWSIM_APPLY_IN(idx, v) do { \
    switch (idx) { \
    case 0: break; /* clk 由 tick 驱动，忽略外部写 */ \
    case 1: dut->a = v; break; \
    case 2: dut->b = v; break; \
    default: break; \
    } \
} while (0)

#define _SWSIM_CAPTURE_OUT() do { \
    out_vals[0] = (dut->y) ? 1 : 0; \
    out_vals[1] = (dut->q) ? 1 : 0; \
} while (0)

