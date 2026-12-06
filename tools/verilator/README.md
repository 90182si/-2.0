# Verilator 工具链（项目内置）

Verilator 不是单个 C++ 库，而是**两件东西**，现在都已经落在 `tools/verilator/`：

| 部分 | 位置 | 说明 |
|---|---|---|
| 编译器主程序 | `bin/verilator_bin.exe` | 读 `.v/.sv`，语法检查 + 优化，输出 C++ 模型（`V<top>.h/.cpp`） |
| 运行时源码库 | `include/` | `verilated.h/.cpp`、`verilated_threads.cpp` 等 65 个文件，编译仿真程序时一起链进去 |

- 版本：**Verilator 5.054**（`verilator.cmd --version` 可查）
- 来源：MSYS2 **ucrt64** 仓库，包名 `mingw-w64-ucrt-x86_64-verilator`
  （注意：Verilator **只发布在 ucrt64 / clang64 仓库**，`mingw64` 仓库里没有这个包）
- 依赖极简：`verilator_bin.exe` 只需要同目录的 `libwinpthread-1.dll`，已一起拷入，
  **脱离 MSYS2 也能跑**
- 整套约 49 MB（含 28 MB 的 `verilator_bin_dbg.exe` 调试版）

## 三个入口

| 脚本 | 用途 |
|---|---|
| `verilator.cmd` | 手动 verilate，等价于 `verilator <args>`：`verilator.cmd --cc --top-module x x.v` |
| `build_sim.cmd` | Verilog → 生成 C++ → g++ 编译成**独立仿真 exe**（静态链接，不依赖 DLL） |
| `build_dll.cmd` | Verilog → 生成 C++ → MSVC 编译成**带 C ABI 的 DLL**，驱动 `build_model.ps1`（给 GDScript 加载用） |

```cmd
rem 例子：独立仿真程序
tools\verilator\build_sim.cmd test\counter.v counter test\sim_main.cpp test\sim.exe

rem 例子：电路 DLL（默认就是 test\big_circuit.v -> test\sim_big_circuit\big_circuit.dll）
tools\verilator\build_dll.cmd
```

## 两个必须知道的坑

1. **`sc_time_stamp()` 必须由使用者定义**
   没接 SystemC 时，Verilated 运行时引用 `double sc_time_stamp()`。
   - 自己写 sim_main：加 `double sc_time_stamp() { return 0; }`
   - `sim_shell.cpp`：已补上（原来缺，链接报 LNK2019）

2. **中文路径不能进 cmd 生成的 .bat**
   `build_model.ps1` 会把所有路径写进一个临时 `_cl.bat`，cmd 读这种长行时遇到本项目
   的非 ASCII 路径会在 token 中间断掉（报 `'soft' is not recognized` 之类）。
   所以 `build_dll.cmd` 先用 `subst` 映射一个空闲盘符（Z:/Y:/...），全程用 ASCII 路径，
   结束后自动 `subst /d`。**直接手跑 `build_model.ps1` 时也要自己先 subst。**

## 编译器（不在此目录）

- 独立仿真 exe：MSYS2 ucrt64 的 **g++**，`C:\msys64\ucrt64\bin\g++.exe`（GCC 16.2）
  可用 `set VERILATOR_GXX=...` 覆盖
- DLL：**MSVC cl**，需要 `vcvars64.bat`（本机：`I:\Program Files\Microsoft Visual Studio\18\Community\...`）

## 环境变量

- `VERILATOR_ROOT`（用户级）已设为 `C:\msys64\ucrt64\share\verilator`。
  必须设：MSYS2 版 `verilator --getenv VERILATOR_ROOT` 返回的是 `/ucrt64/share/verilator`
  这种 MSYS 风格路径，Windows 下不可用。
  `build_dll.cmd` 运行时会覆盖成映射盘符下的项目副本，保证路径全 ASCII。
- `C:\msys64\ucrt64\bin\verilator.exe` 是 `verilator_bin.exe` 的副本，
  因为 `build_model.ps1` 找的就是这个名字（MSYS2 包只提供无扩展名的 perl 包装器）。

## 对现有脚本做的 4 处修复

`sim_shell.cpp`（模板本身编译不过）：

1. `Verilated::commandArgs(0, nullptr)` → `(const char **)nullptr`（无匹配重载）
2. `swsim_set_in` 里补 `Vbig_circuit *dut = im->dut;`（端口宏用的是裸名 `dut`）
3. `swsim_tick` 里补 `dut` 与 `out_vals` 两个函数内别名（同上）
4. 补 `double sc_time_stamp() { return 0; }`

`build_model.ps1`：`sim_ports.inc` 里的端口名数组由 `extern` 改 `static`
（该 .inc 被 `/FI` 注入每个 TU，`extern ... = {...}` 是定义 → LNK2005 多重定义）。

## 已验证

- `counter.v` 独立仿真：`cnt` 逐拍 +1，输出 `SIM_OK`，exe 在干净 PATH 下可直接运行
- `big_circuit.v`（clk/a/b → y/q）：DLL 365 KB，`swsim_get_api` 返回 0，端口表 `in=3 / out=2`，
  `a=1,b=1 → y=1,q=0`；下一拍 `a=1,b=0 → y=0,q=1`，组合逻辑与上升沿采样都对

## MSYS2 侧的环境改动（备查）

- MSYS2 装于 `C:\msys64`（winget `MSYS2.MSYS2`）
- 镜像改为南京大学 / 清华（`C:\msys64\etc\pacman.d\mirrorlist.mingw`、`mirrorlist.msys`）
- `pacman.conf` 只保留 `[ucrt64]`、`[msys]` 仓库，并设 `SigLevel = Never`
  —— 基础包的签名密钥环已过期，pacman 会卡在交互式导入公钥的提示上。
  原文件备份为 `C:\msys64\etc\pacman.conf.orig`。要恢复严格校验需先
  `pacman-key --init && pacman-key --populate msys2 && pacman-key --refresh-keys`。
- 升级 Verilator：
  `C:\msys64\usr\bin\pacman.exe -S --needed mingw-w64-ucrt-x86_64-verilator`
  升级后需要重新把 `ucrt64\bin\verilator_bin.exe`、`libwinpthread-1.dll` 与
  `ucrt64\share\verilator\include\*` 拷回本目录。

## Git 建议

`bin/` 里的二进制约 46 MB（尤其 `verilator_bin_dbg.exe` 28 MB），建议在 `.gitignore` 里忽略
`tools/verilator/bin/`、`tools/verilator/include/` 与 `tools/verilator/test/obj_dir`，
只提交脚本和文档；新机器上按上面的 pacman 命令重装后，用「升级后拷回」的步骤还原。
