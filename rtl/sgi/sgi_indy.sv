//============================================================================
//  sgi_indy - the IP24 core: R4300i + address decode + on-chip devices.
//
//  Board-independent. `sgiindy.sv` wires it to MiSTer's SDRAM/HPS, and the
//  simulation harness wires it to C++ models instead. Main memory and the
//  boot PROM are external ports because on hardware they are external chips.
//
//  BUS CONVENTION (see rtl/cpu/r4300_bus.sv for the CPU-side conversion):
//  addresses are physical byte addresses, always 8-byte aligned; data is
//  big-endian, so `data[63-8*i -: 8]` is the byte at `addr + i` and
//  `be[7-i]` guards it. Every device below sees natural big-endian words:
//  the 32-bit register at `addr+0` is `data[63:32]`, the one at `addr+4` is
//  `data[31:0]`.
//
//  Physical map, as far as it is implemented (docs/reference/address-map.md has the
//  full IP22/IP24 map; cpu-tests/docs/memory-map.md explains the low alias):
//
//    0x00000000-0x0007FFFF  512 KB alias of the bottom of main memory
//    0x00080000-0x07FFFFFF  unmapped - reads 0, swallows writes
//    0x08000000-0x17FFFFFF  low local memory   } wherever MEMCFG0/1 place the
//    0x20000000-0x2FFFFFFF  high local memory  } banks inside these windows
//    0x1F000000-0x1F0FFFFF  Newport graphics - not fitted, reads 0
//    0x1F400000-0x1F5FFFFF  GIO64 expansion slot 0
//    0x1FA00000-0x1FA1FFFF  MC, the memory and GIO64 arbiter controller
//    0x1FB80000-0x1FBFFFFF  HPC3, as far as sgi_hpc3.sv claims it
//    0x1FBE0000-0x1FBE7FFF  DS1386 RTC and NVRAM (HPC3's bbram window)
//    0x1FBD9800-0x1FBD98FF  IOC2 and INT2, with the SCC at +0x30..+0x3F
//                           (inside HPC3's window: PBUS PIO channel 6,
//                           decoded ahead of it)
//    0x1FC00000-0x1FC7FFFF  boot PROM
//
//  Anything else answers as an unclaimed bus cycle and raises `bus_unclaimed`
//  for one cycle so the harness can log it. On real hardware an unclaimed
//  GIO cycle times out into a bus error; wiring that to the CPU is an
//  interrupt-era job, not a bring-up one.
//============================================================================

module sgi_indy #(
    // Power-on default only; the live size arrives on mem_mb below. Kept as a
    // parameter because MEMCFG0_POR has to be a constant.
    parameter int MEM_MB = 64,
    // System clocks per RTC centisecond. 500000 is real time at the 50 MHz
    // R4000 bus clock the MC's RPSS divider implies. Simulation overrides it
    // for the same reason it runs the SCC's serial clock fast: the PROM waits
    // for the seconds register to roll over during boot, and at the true ratio
    // that one wait is fifty million clocks of nothing happening.
    parameter int RTC_TICK_DIV = 500_000,
    // System clocks per count of IOC2's 8254 timer. 50 is the 1 MHz the PROM's
    // calibrate_delay assumes, so one count is one microsecond. Simulation
    // shortens it, which shortens every DELAY() proportionally - see sim_top.sv.
    parameter int PIT_TICK_DIV = 50,
    // The clock HAL2 divides its 48 kHz and 44.1 kHz masters out of. The core
    // clock on hardware; simulation shortens it with PIT_TICK_DIV, so a second
    // of audio costs the same fraction of a simulated second as a DELAY() does
    // and the PROM's wait for its startup tune still covers the tune.
    parameter int AUDIO_CLK_HZ = 50_000_000,
    // 1: the CPU runs on clk_cpu (66.667 MHz on the board, the same PLL as
    // clk, four CPU clocks to three bus clocks) and reaches r4300_bus through
    // rtl/cpu/cpu_xclk.sv. 0: one clock, clk_cpu unused, exactly as before.
    parameter int CPU_XCLK = 0
)(
    input  logic        clk,
    // The CPU's clock when CPU_XCLK = 1; see the parameter.
    input  logic        clk_cpu,
    input  logic        ce,
    input  logic        reset,
    // Serial-side clock for the SCC: 3.6864 MHz on a real machine, and the
    // only thing that sets the console's bit rate. The console tap does not
    // depend on it, so simulation is free to run it fast.
    input  logic        sclk,

    // Physical address the CPU starts fetching from. 0xBFC00000 on hardware;
    // the harness points it straight at an ELF entry for bare-metal tests.
    input  logic [31:0] boot_pc,

    // Primary caches. Sampled continuously, not only at reset - cpu.vhd
    // gates on them per access - so clearing one mid-run leaves whatever it
    // already holds valid but unread, which is exactly what is wanted for
    // bisecting a failure onto one of them. Both are on for a normal build.
    input  logic        icache_en,
    input  logic        dcache_en,

    // ---- SCSI block device ----------------------------------------------
    // One hps_io slot per target. On hardware these come from the HPS; in
    // simulation from sim_blkdevice. One transaction at a time across all of
    // them (sgi_scsi's block port); scsi_sd_blk_cnt = blocks - 1 is 0 since
    // the block cache went in build 52 (builds 26-51 streamed up to eight).
    input  logic  [6:0] scsi_img_mounted,
    input  logic [31:0] scsi_img_blocks,
    output logic [31:0] scsi_sd_lba [7],
    output logic  [5:0] scsi_sd_blk_cnt,
    output logic  [6:0] scsi_sd_rd,
    output logic  [6:0] scsi_sd_wr,
    input  logic  [6:0] scsi_sd_ack,
    input  logic [12:0] scsi_sd_buff_addr,
    input  logic [15:0] scsi_sd_buff_dout,
    output logic [15:0] scsi_sd_buff_din [7],
    // The WD33C93B's DATA IN look-ahead (rtl/scsi/wd33c93.sv): on normally;
    // off is an instrument for the CD-install corruption hunt.
    input  logic        scsi_din_lookahead,
    // The WD33C93B's DATA IN capture waits for the target's buffers to be
    // current (rtl/scsi/wd33c93.sv din_strict): on normally.
    input  logic        scsi_din_strict,
    // ram_arb's instruction prefetch buffer (build 46): on normally; off is
    // the A/B for measuring it.
    input  logic        ipf_enable,
    // ...and its data buffer, which bursts only on a stream (build 47).
    input  logic        dpf_enable,
    // The second-level cache (rtl/sgi/l2_cache.sv, build 56): on normally;
    // while it is on the two buffers above are off (it does their bursts).
    input  logic        l2_enable,

    // Megabytes of DRAM actually fitted. Drives the MC's bank decode; on
    // hardware this is a constant and folds away.
    input  logic [31:0] mem_mb,
    input  logic        scsi_sd_buff_wr,

    // ---- host input devices ---------------------------------------------
    // MiSTer's decoded PS/2 forms, straight from hps_io. Both are edge-coded
    // on their top bit; i8042.sv turns them back into what a PC keyboard and
    // mouse put on the wire.
    input  logic [10:0] ps2_key,
    input  logic [24:0] ps2_mouse,

    // ---- the machine's Ethernet address ---------------------------------
    // Not a parameter, because it has to differ per board. sgiindy.sv latches
    // it from the file MiSTer uploads at ioctl index 0x40; sgi_ds1386.sv
    // seeds it into the NVRAM at reset, which is where the PROM reads it to
    // build `eaddr`. See eeprom_93c56.sv for why a machine without one
    // panics the IRIX installer.
    input  logic [47:0] mac_addr,

    // ---- the MiSTer's clock -----------------------------------------------
    // hps_io's RTC, straight through to sgi_ds1386.sv, which loads its time
    // registers from it (docs/design/r4600-accuracy-clock-disk.md). Zero keeps the part's fixed power-on date.
    input  logic [64:0] host_rtc,

    // ---- main memory -----------------------------------------------------
    output logic        ram_req,
    output logic        ram_we,
    output logic [31:0] ram_addr,     // offset from the base of RAM
    output logic [63:0] ram_wdata,
    output logic  [7:0] ram_be,
    // A read may ask for 1..4 consecutive words - the CPU's line fills do -
    // and is then answered with one `ram_ack` per word, `ram_last` on the
    // final one. See rtl/cpu/r4300_bus.sv and rtl/mister/ddr3_mux.sv.
    output logic  [3:0] ram_burst,     // 1..4, or 12: ram_arb's prefetching fill
    // A line write's words 1..3 (build 38); see rtl/cpu/r4300_bus.sv.
    output logic [191:0] ram_wdata3,
    input  logic [63:0] ram_rdata,
    input  logic        ram_ack,
    input  logic        ram_last,

    // ---- boot PROM (read-only) ------------------------------------------
    output logic        prom_req,
    output logic [31:0] prom_addr,    // offset from the base of the PROM
    input  logic [63:0] prom_rdata,
    input  logic        prom_ack,

    // Whether a graphics board is fitted. A real Indy always has one, and on
    // hardware this is tied high; the harness can clear it because the PROM
    // moves its console to the graphics head the moment it finds Newport, and
    // every serial-console regression in tests/ would otherwise be testing a
    // machine that has stopped talking to it. A board-less Indy is a real
    // configuration, not a fiction - it is what every boot log in this
    // repository before now was showing.
    input  logic        gfx_present,

    // Takes CMAP out of the pixel path so the frame buffer's index shows
    // directly. A bring-up instrument; see rtl/newport/newport.sv.
    input  logic        dbg_raw_index,

    // ---- soft power --------------------------------------------------------
    // power_off is IOC PANEL bit 0 falling (sgi_ioc.sv): IRIX 6's
    // cpu_powerdown switching the supply off, after which it loops forever.
    // cpu_hold is the top level's answer: the CPU alone back in reset, every
    // device left running so the display timing stays up (VC2 loses its
    // tables in reset). On the board the CPU is released again at once and
    // the PROM, finding PANEL bit 0 clear, shows "Okay to power off the
    // system now" - see sgiindy.sv for what is and is not understood there.
    input  logic        cpu_hold,
    output logic        power_off,

    // ---- audio -----------------------------------------------------------
    // The OSD's audio switch: low, HAL2 reports itself absent and the machine
    // is what it was before it had a sample path (rtl/sgi/hal2.sv). The DAC
    // is signed 16-bit in the clk domain, changing at the sample rate.
    input  logic        audio_en,
    output logic [15:0] audio_l,
    output logic [15:0] audio_r,

    // ---- Ethernet: Main's port into the window (docs/design/ethernet-plan.md)
    // From sgiindy.sv's UIO decoder; see sgi_hpc3.sv. ex_inval empties
    // ram_arb's prefetch buffers after Main has written guest RAM.
    input  logic        ex_rd,
    input  logic        ex_wr,
    input  logic  [8:0] ex_idx,
    input  logic [15:0] ex_seq,
    input  logic [31:0] ex_wdata,
    output logic [31:0] ex_rdata,
    output logic        ex_done,
    input  logic        ex_inval,

    // ---- Newport's frame buffer -----------------------------------------
    // Two ports, because the frame buffer is VRAM: the rasteriser owns the
    // random port and the display owns the serial one, and they run at the
    // same time. See rtl/newport/newport.sv.
    output logic        fbw_req,
    output logic        fbw_we,
    output logic [31:0] fbw_addr,
    output logic [63:0] fbw_wdata,
    output logic  [7:0] fbw_be,
    input  logic [63:0] fbw_rdata,
    input  logic        fbw_ack,
    output logic        fbr_req,
    output logic [31:0] fbr_addr,
    input  logic [63:0] fbr_rdata,
    input  logic        fbr_ack,
    // The display's second serial port (auxiliary planes) and the line mark
    // that feeds the flag table in front of it. See newport.sv.
    output logic        fba_req,
    output logic [31:0] fba_addr,
    input  logic [63:0] fba_rdata,
    input  logic        fba_ack,
    output logic        aux_mark,
    output logic [10:0] aux_mark_line,

    // ---- video out -------------------------------------------------------
    output logic        vid_ce_pix,
    output logic        vid_hsync,
    output logic        vid_vsync,
    output logic        vid_de,
    output logic  [7:0] vid_r,
    output logic  [7:0] vid_g,
    output logic  [7:0] vid_b,

    // ---- GIO64 expansion slot 0 -----------------------------------------
    output logic        gio_req,
    output logic        gio_we,
    output logic [31:0] gio_addr,     // offset from the base of the window
    output logic [63:0] gio_wdata,
    output logic  [7:0] gio_be,
    input  logic [63:0] gio_rdata,
    input  logic        gio_ack,
    input  logic        gio_present,  // 0 = empty slot, answer without a device

    // ---- serial console --------------------------------------------------
    input  logic        rxda,        // channel A / tty2 receive
    output logic        txda,
    input  logic        rxdb,        // channel B / tty1 receive - the console
    output logic        txdb,
    output logic        scc_int_n,
    // Byte-level tap on the transmitter, for a harness that would rather read
    // what the machine printed than decode a waveform.
    output logic        tx_valid,
    output logic  [7:0] tx_data,
    output logic        tx_chan,

    // ---- observability ---------------------------------------------------
    output logic        bus_req_o,
    output logic        bus_we_o,
    output logic [31:0] bus_addr_o,
    output logic [63:0] bus_wdata_o,
    output logic  [7:0] bus_be_o,
    output logic [63:0] bus_rdata_o,
    output logic        bus_ack_o,
    output logic        bus_unclaimed,
    // WHO ANSWERED. A write main memory took and a write that was dropped
    // because MEMCFG has no bank covering it are the same three signals on
    // the tap above - same address, same data, same ack - and only the second
    // one is a lost store. `bus_mem_o` says the RAM model took the cycle;
    // `bus_hole_o` says sgi_memmap declined it and it was retired here with
    // zeros. Observability only; nothing on hardware reads either.
    output logic        bus_mem_o,
    output logic        bus_hole_o,
    output logic  [5:0] cpu_error,
    output logic  [4:0] irq_lines_o,   // Cause.IP[6:2], as INT2 drives them
    output logic [39:0] int2_state_o,  // see sgi_ioc.sv
    // The CPU's decode-stage PC and a strobe. See rtl/cpu/r4300/cpu.vhd's
    // dbg_pc: it is the only view of what the CPU is doing when the failure
    // stops producing bus cycles, which is what an IRIX kernel wedged in a
    // cached loop looks like.
    output logic [31:0] dbg_pc,
    output logic        dbg_pc_valid,
    output logic  [3:0] dbg_mode,
    output logic        dbg_exc,
    output logic  [4:0] dbg_exc_code,
    output logic [31:0] dbg_exc_epc,
    output logic [31:0] dbg_cop0,
    output logic [31:0] dbg_exc_bad,
    output logic [31:0] dbg_rpc,
    output logic        dbg_retire,
    // The CPU performance counters (docs/design/cpu-speed-tlb-icache.md), nine beacon words. See the
    // block that builds them for the layout.
    output logic [63:0] dbg_perf_bcn [13],
    // The instruction cache's access stream (simulator --itrace; the board
    // leaves it unconnected). See cpu.vhd's dbg_ifetch.
    output logic [32:0] dbg_ifetch,
    // And the data cache's (--dtrace); see cpu.vhd's dbg_dfetch.
    output logic [33:0] dbg_dfetch,

    // SGI: DDR3 debug beacon words from the SCSI subsystem (docs/28), on to
    // the top's beacon writer. Pure observation.
    output logic [63:0] dbg_scsi_bcn [7],
    // SGI: the disk-time counters (docs/design/scsi-block-cache.md), five words from sgi_scsi.
    output logic [63:0] dbg_scsi_stat [8],
    // The HPC3 SCSI0 DMA channel's live state (docs/29), a separate beacon
    // word - the engine lives in sgi_hpc3, not sgi_scsi.
    output logic [63:0] dbg_hpc3_dma,
    // Interrupt-delivery diagnostics (docs/29): whether the SCSI interrupt
    // reaches the CPU, and what the CPU is doing. Word 0 = INT2 state + the
    // raw SCSI IRQ lines + IP2..6; word 1 = the CPU decode PC and cop0 state.
    output logic [63:0] dbg_int_bcn [2],
    // VDMA / Newport pixel-DMA diagnostics (docs/design/newport-vdma.md). Word 0 = the MC DMA
    // engine's mode/cause/state/beat count; word 1 = the live descriptor
    // addresses {memadr, gio_adr}; word 2 = REX3's beat counters; word 3 =
    // the display-interpretation word (DID + mode entry in use).
    output logic [63:0] dbg_vdma_bcn [4],
    // Audio beacon words: HAL2's frames/ops and under/overruns/peak, and the
    // PBUS DMA engine's channels, descriptors and words (rtl/sgi/sgi_hpc3.sv).
    output logic [63:0] dbg_audio_bcn [3]
);

    localparam logic [31:0] RAM_BASE   = 32'h0800_0000;   // low local memory
    localparam logic [31:0] RAM_SIZE   = MEM_MB * 32'h0010_0000;
    localparam logic [31:0] LOMEM_END  = 32'h1800_0000;   // 256 MB of it
    localparam logic [31:0] HIMEM_BASE = 32'h2000_0000;
    localparam logic [31:0] HIMEM_END  = 32'h3000_0000;
    localparam logic [31:0] ALIAS_SIZE = 32'h0008_0000;   // 512 KB

    // Power-on MEMCFG0: bank 0 valid, single subbank, MEM_MB of SIMMs based at
    // 0x08000000 (base field 0x20 = address bits [29:22]). The real MC comes
    // out of reset with every bank invalid and the PROM's POST fills them in -
    // and it still does here, because init_memconfig zeroes both registers
    // before it starts probing. This value exists for the other way the core
    // is used: a bare-metal image loaded straight into RAM with no PROM, which
    // has to find memory already mapped or its first instruction fetch lands
    // in a hole. IRIS solves the same problem with MemoryController::
    // post_map_banks(), just later.
    localparam logic [15:0] MEMCFG0_BANK0 =
        16'h2000 | (16'((MEM_MB / 4) - 1) << 8) | 16'h0020;
    localparam logic [31:0] MEMCFG0_POR = {MEMCFG0_BANK0, 16'h0000};
    localparam logic [31:0] GFX_BASE   = 32'h1F00_0000;
    localparam logic [31:0] GFX_SIZE   = 32'h0010_0000;   // VC2/XMAP/DAC + REX3
    localparam logic [31:0] GIO0_BASE  = 32'h1F40_0000;
    localparam logic [31:0] GIO0_SIZE  = 32'h0020_0000;
    localparam logic [31:0] MC_BASE    = 32'h1FA0_0000;
    localparam logic [31:0] MC_SIZE    = 32'h0002_0000;   // 128 KB
    localparam logic [31:0] HPC3_BASE  = 32'h1FB8_0000;
    localparam logic [31:0] HPC3_SIZE  = 32'h0008_0000;   // 512 KB
    localparam logic [31:0] RTC_BASE   = 32'h1FBE_0000;
    localparam logic [31:0] RTC_SIZE   = 32'h0000_8000;   // 8 KB at stride 4
    localparam logic [31:0] IOC_BASE   = 32'h1FBD_9800;
    // WD33C93B controller 0. The PROM's descriptor table at 0xBFC7B410 puts
    // the address port at 0x1FBC0003 and the data port at 0x1FBC0007, i.e.
    // the low bytes of the two words at the base. Controller 1 lives at
    // 0x1FBC8000 and is not fitted.
    localparam logic [31:0] SCSI0_BASE = 32'h1FBC_0000;
    localparam logic [31:0] SCSI0_SIZE = 32'h0000_0008;
    localparam logic [31:0] IOC_SIZE   = 32'h0000_0100;
    localparam logic [31:0] PROM_BASE  = 32'h1FC0_0000;
    localparam logic [31:0] PROM_SIZE  = 32'h0008_0000;   // 512 KB

    //------------------------------------------------------------------
    // CPU
    //------------------------------------------------------------------
    // Cause.IP[6:2], from INT2 inside the IOC. Declared here because the CPU
    // is instantiated first and the IOC is most of the way down the file.
    logic  [4:0] irq_lines;

    logic        mem_request, mem_rnw, mem_req64, mem_done;
    logic [31:0] mem_address;
    logic  [7:0] mem_writeMask;
    logic [63:0] mem_dataWrite, mem_dataRead;
    logic [191:0] mem_dataWrite3;       // a line write's words 1..3 (build 38)
    logic  [2:0] mem_size;
    logic        fill_grant, fill_data_ready;
    logic [63:0] fill_data;
    logic  [9:0] cpu_perf;      // the CPU's fill/bus events, for the counters

    // Register 31 at retirement, for the profiler's caller view (w10 below).
    logic [31:0] dbg_ra;

    // The CPU's clock, and every level it takes from the bus side registered
    // into it. With CPU_XCLK = 1 the two clocks are synchronous (one PLL), so
    // a plain register is a complete crossing for a level: Quartus times the
    // path, there is nothing to resolve. See rtl/cpu/cpu_xclk.sv.
    logic        cpu_clk;
    logic        cpu_reset;
    logic        cpu_ce;
    logic [31:0] cpu_boot_pc;
    logic        cpu_icache_en, cpu_dcache_en;
    logic  [4:0] cpu_irq_lines;

    // The CPU side of the memory port; the bus side keeps the mem_* names.
    logic        cm_request, cm_rnw, cm_req64, cm_done;
    logic [31:0] cm_address;
    logic  [7:0] cm_writeMask;
    logic [63:0] cm_dataWrite, cm_dataRead;
    logic [191:0] cm_dataWrite3;
    logic  [2:0] cm_size;
    logic        cm_fill_grant, cm_fill_data_ready;
    logic [63:0] cm_fill_data;

    generate if (CPU_XCLK != 0) begin : g_xclk
        assign cpu_clk = clk_cpu;

        // Registered on the bus side first: the tightest bus-to-CPU edge pair
        // is 5 ns apart, enough for a register-to-register hop and not for
        // INT2's gating in front of it (the first fit missed by 1.4 ns on
        // irq_lines). One bus clock of interrupt latency.
        logic        bus_cpu_reset;
        logic  [4:0] bus_irq_lines;
        always_ff @(posedge clk) begin
            bus_cpu_reset <= reset | cpu_hold;
            bus_irq_lines <= irq_lines;
        end

        always_ff @(posedge clk_cpu) begin
            cpu_reset     <= bus_cpu_reset;
            cpu_ce        <= ce;
            cpu_boot_pc   <= boot_pc;
            cpu_icache_en <= icache_en;
            cpu_dcache_en <= dcache_en;
            cpu_irq_lines <= bus_irq_lines;
        end

        cpu_xclk u_xclk (
            .clk               (clk),
            .clk_cpu           (clk_cpu),
            .c_request         (cm_request),
            .c_rnw             (cm_rnw),
            .c_address         (cm_address),
            .c_req64           (cm_req64),
            .c_size            (cm_size),
            .c_writeMask       (cm_writeMask),
            .c_dataWrite       (cm_dataWrite),
            .c_dataWrite3      (cm_dataWrite3),
            .c_dataRead        (cm_dataRead),
            .c_done            (cm_done),
            .c_fill_grant      (cm_fill_grant),
            .c_fill_data       (cm_fill_data),
            .c_fill_data_ready (cm_fill_data_ready),
            .b_request         (mem_request),
            .b_rnw             (mem_rnw),
            .b_address         (mem_address),
            .b_req64           (mem_req64),
            .b_size            (mem_size),
            .b_writeMask       (mem_writeMask),
            .b_dataWrite       (mem_dataWrite),
            .b_dataWrite3      (mem_dataWrite3),
            .b_dataRead        (mem_dataRead),
            .b_done            (mem_done),
            .b_fill_grant      (fill_grant),
            .b_fill_data       (fill_data),
            .b_fill_data_ready (fill_data_ready)
        );
    end else begin : g_oneclk
        assign cpu_clk       = clk;
        assign cpu_reset     = reset | cpu_hold;
        assign cpu_ce        = ce;
        assign cpu_boot_pc   = boot_pc;
        assign cpu_icache_en = icache_en;
        assign cpu_dcache_en = dcache_en;
        assign cpu_irq_lines = irq_lines;

        assign mem_request        = cm_request;
        assign mem_rnw            = cm_rnw;
        assign mem_address        = cm_address;
        assign mem_req64          = cm_req64;
        assign mem_size           = cm_size;
        assign mem_writeMask      = cm_writeMask;
        assign mem_dataWrite      = cm_dataWrite;
        assign mem_dataWrite3     = cm_dataWrite3;
        assign cm_dataRead        = mem_dataRead;
        assign cm_done            = mem_done;
        assign cm_fill_grant      = fill_grant;
        assign cm_fill_data       = fill_data;
        assign cm_fill_data_ready = fill_data_ready;
    end endgenerate

    r4300_wrap u_cpu (
        .clk              (cpu_clk),
        .ce               (cpu_ce),
        .reset            (cpu_reset),
        .boot_pc          (cpu_boot_pc),
        // Count's rate is 33 MHz either way (cpu_cop0.vhd); this says which
        // clock it is divided from.
        .clk_cpu_66       (CPU_XCLK != 0),

        .INSTRCACHEON     (cpu_icache_en),
        .DATACACHEON      (cpu_dcache_en),
        .irq_lines        (cpu_irq_lines),

        .error_instr      (cpu_error[0]),
        .error_stall      (cpu_error[1]),
        .error_FPU        (cpu_error[2]),
        .error_exception  (cpu_error[3]),
        .error_fifo       (cpu_error[4]),
        .error_TLB        (cpu_error[5]),
        .dbg_pc           (dbg_pc),
        .dbg_pc_valid     (dbg_pc_valid),
        .dbg_mode         (dbg_mode),
        .dbg_exc          (dbg_exc),
        .dbg_exc_code     (dbg_exc_code),
        .dbg_exc_epc      (dbg_exc_epc),
        .dbg_cop0         (dbg_cop0),
        .dbg_exc_bad      (dbg_exc_bad),
        .dbg_rpc          (dbg_rpc),
        .dbg_retire       (dbg_retire),
        .dbg_ra           (dbg_ra),
        .dbg_perf         (cpu_perf),
        .dbg_ifetch       (dbg_ifetch),
        .dbg_dfetch       (dbg_dfetch),

        .mem_request      (cm_request),
        .mem_rnw          (cm_rnw),
        .mem_address      (cm_address),
        .mem_req64        (cm_req64),
        .mem_size         (cm_size),
        .mem_writeMask    (cm_writeMask),
        .mem_dataWrite    (cm_dataWrite),
        .mem_dataWrite3   (cm_dataWrite3),
        .mem_dataRead     (cm_dataRead),
        .mem_done         (cm_done),

        .fill_grant       (cm_fill_grant),
        .fill_data        (cm_fill_data),
        .fill_data_ready  (cm_fill_data_ready)
    );

    logic        bus_req, bus_we, bus_ack;
    logic [31:0] bus_addr;
    logic [63:0] bus_wdata, bus_rdata;
    logic [191:0] bus_wdata3;
    logic  [7:0] bus_be;
    logic  [2:0] bus_aoff;
    logic  [2:0] bus_burst;
    logic        bus_ifill;
    logic        bus_dfill;
    logic        bus_last;

    r4300_bus #(.XCLK(CPU_XCLK)) u_bus (
        .clk           (clk),
        .reset         (reset),
        .mem_request   (mem_request),
        .mem_rnw       (mem_rnw),
        .mem_address   (mem_address),
        .mem_req64     (mem_req64),
        .mem_size      (mem_size),
        .mem_writeMask (mem_writeMask),
        .mem_dataWrite (mem_dataWrite),
        .mem_dataWrite3(mem_dataWrite3),
        .mem_dataRead  (mem_dataRead),
        .mem_done      (mem_done),
        .fill_grant      (fill_grant),
        .fill_data       (fill_data),
        .fill_data_ready (fill_data_ready),
        .bus_req       (bus_req),
        .bus_we        (bus_we),
        .bus_addr      (bus_addr),
        .bus_wdata     (bus_wdata),
        .bus_be        (bus_be),
        .bus_aoff      (bus_aoff),
        .bus_burst     (bus_burst),
        .bus_ifill     (bus_ifill),
        .bus_dfill     (bus_dfill),
        .bus_wdata3    (bus_wdata3),
        .bus_rdata     (bus_rdata),
        .bus_ack       (bus_ack),
        .bus_last      (bus_last)
    );

    //------------------------------------------------------------------
    // Address decode
    //------------------------------------------------------------------
    logic sel_ram, sel_alias, sel_gio, sel_gfx, sel_mc, sel_hpc3, sel_ioc, sel_rtc, sel_scsi0,
          sel_prom, sel_none;
    logic hpc3_claimed;

    // The bottom 512 KB is an alias of the bottom of low local memory, so it
    // is decoded by adding the base rather than by a rule of its own: whatever
    // MEMCFG has placed at 0x08000000 is what shows through it, and when POST
    // has moved bank 0 out to high memory the alias is a hole, exactly as on
    // hardware.
    logic [31:0] mem_addr;
    logic        mem_hit;
    logic [31:0] mem_off;
    logic [31:0] mc_memcfg0, mc_memcfg1;   // driven by the MC, below

    // HPC3's SCSI DMA channel, as a master on the memory port and as a
    // consumer of the WD33C93B's data phases. Declared here because both ends
    // are instantiated further down and the arbiter sits between them.
    logic        sdma_req, sdma_we, sdma_ack;
    logic [31:0] sdma_addr;
    logic [63:0] sdma_wdata;
    logic  [7:0] sdma_be;
    logic [63:0] dma_rdata;

    // The MC's GIO64 DMA engine is the second master on this port. It fills
    // memory - the PROM's boot memory clear runs through it - and now also
    // reads it: the copy modes fetch pixel data and page-table entries. Bulk
    // work either way, with nothing waiting on the other end of a bus phase.
    logic        mcd_req, mcd_we, mcd_ack;
    logic [31:0] mcd_addr;
    logic [63:0] mcd_wdata;
    logic  [7:0] mcd_be;
    // The engine's own request, before the register below: its address is a
    // µTLB compare and an add away from mc_gio_dma's state, and that path into
    // ddr3_mux's request registers was the core clock's worst in every fit
    // since build 44 - 286 of the 300 worst endpoints of build 45's (-0.927
    // ns, TNS -102 once audio's PBUS master was on the port).
    logic        mce_req, mce_we;
    logic [31:0] mce_addr;
    logic [63:0] mce_wdata;
    logic  [7:0] mce_be;

    // ONE REGISTER BETWEEN THE MC ENGINE AND THE PORT (build 45b). The engine
    // holds a request, unchanged, until its acknowledge, and only moves on
    // after it - so the copy here is that same request one clock later, and
    // it must drop in the clock after the acknowledge, when the engine's
    // registers first show it: the acknowledge gates the copy, or the held
    // request would go out twice. A beat costs one clock of latency and one
    // bubble; nothing waits on this engine but itself (memory clears, VDMA).
    always_ff @(posedge clk) begin
        if (reset) mcd_req <= 1'b0;
        else       mcd_req <= mce_req && !mcd_ack;
        mcd_we    <= mce_we;
        mcd_addr  <= mce_addr;
        mcd_wdata <= mce_wdata;
        mcd_be    <= mce_be;
    end

    // The engine's GIO-side master: one 64-bit beat per transaction, routed
    // to the Newport's DMA port. IRIX's ng1 always aims it at REX3's HOSTRW
    // register; anything outside the graphics window is answered with zeros
    // below so a misprogrammed descriptor cannot wedge the engine.
    logic        mcg_req, mcg_we, mcg_ack;
    logic [31:0] mcg_addr;
    logic [63:0] mcg_wdata, mcg_rdata;
    logic        mc_dma_int;
    logic [63:0] mc_dma_dbg, mc_dma_addrs;

    // TWO MASTERS, ONE PORT, AND SCSI WINS EVERY TIE. The SCSI channel is
    // servicing a live bus phase with a target waiting on it; the MC's fill
    // can be held off for any number of cycles and only takes longer. Written
    // this way round for a second reason as well: when the MC engine is idle -
    // which is every cycle of every SCSI transfer - `mc_owns` is 0 and every
    // signal below is exactly the SCSI channel's, unchanged. That property is
    // what makes this safe to add without being able to run tests/run-dma.sh,
    // whose 31 checks cover this port and need a Verilator that can build the
    // whole design.
    wire        mc_owns   = mcd_req && !sdma_req;
    wire        dma_req   = sdma_req | mcd_req;
    wire        dma_we    = mc_owns ? mcd_we    : sdma_we;
    wire [31:0] dma_addr  = mc_owns ? mcd_addr  : sdma_addr;
    wire [63:0] dma_wdata = mc_owns ? mcd_wdata : sdma_wdata;
    wire  [7:0] dma_be    = mc_owns ? mcd_be    : sdma_be;
    logic        scsi_dev_req, scsi_dev_dir_in, scsi_dev_eop, scsi_dev_ack;
    logic        scsi_dev_reset;
    logic  [7:0] scsi_dev_wdata, scsi_dev_rdata;
    logic        scsi_dma_irq;

    assign sel_alias = (bus_addr < ALIAS_SIZE);
    // An OR, not an add: an aliased address is below 512 KB, so RAM_BASE's one
    // bit is always clear in it and the two are the same - without a carry
    // chain on the CPU's path into the memory port (build 45b).
    assign mem_addr  = sel_alias ? (bus_addr | RAM_BASE) : bus_addr;
    assign sel_ram   = sel_alias
                     || ((bus_addr >= RAM_BASE)   && (bus_addr < LOMEM_END))
                     || ((bus_addr >= HIMEM_BASE) && (bus_addr < HIMEM_END));

    sgi_memmap u_memmap (
        .clk     (clk),
        .mem_mb (mem_mb),
        .memcfg0 (mc_memcfg0),
        .memcfg1 (mc_memcfg1),
        .addr    (mem_addr),
        .hit     (mem_hit),
        .offset  (mem_off)
    );
    assign sel_scsi0 = (bus_addr >= SCSI0_BASE) && (bus_addr < SCSI0_BASE + SCSI0_SIZE);
    assign sel_gio   = (bus_addr >= GIO0_BASE) && (bus_addr < GIO0_BASE + GIO0_SIZE);
    assign sel_mc    = (bus_addr >= MC_BASE)   && (bus_addr < MC_BASE + MC_SIZE);
    assign sel_ioc   = (bus_addr >= IOC_BASE)  && (bus_addr < IOC_BASE + IOC_SIZE);
    assign sel_prom  = (bus_addr >= PROM_BASE) && (bus_addr < PROM_BASE + PROM_SIZE);
    // IOC2 sits inside HPC3's window - it is PBUS PIO channel 6 - so it has to
    // be taken out of HPC3's range rather than sitting beside it. `claimed`
    // then subtracts the parts of HPC3 that are not modelled yet, so they keep
    // showing up as unclaimed cycles instead of quietly reading back zero.
    // Newport claims the whole 1 MB window. Only REX3 at 0x1F0F0000 is real;
    // the rest of it answers zero from inside newport.sv rather than being
    // left unclaimed, because an unclaimed read answers all ones and REX3's
    // STATUS at 0x1F0F1338 would then read busy forever - the PROM polls it
    // 100000 times before giving up. See docs/16-newport-plan.md.
    assign sel_gfx   = (bus_addr >= GFX_BASE)  && (bus_addr < GFX_BASE + GFX_SIZE);
    assign sel_rtc   = (bus_addr >= RTC_BASE)  && (bus_addr < RTC_BASE + RTC_SIZE);
    assign sel_hpc3  = (bus_addr >= HPC3_BASE) && (bus_addr < HPC3_BASE + HPC3_SIZE)
                       && !sel_ioc && !sel_rtc && hpc3_claimed;
    assign sel_none  = !(sel_ram | sel_gio | sel_gfx | sel_mc | sel_hpc3
                       | sel_ioc | sel_rtc | sel_prom | sel_scsi0);

    //------------------------------------------------------------------
    // The main memory port, and the two masters on it
    //------------------------------------------------------------------
    // THE ONE ARBITER IN THE CORE IS rtl/sgi/ram_arb.sv, and it is its own
    // file rather than twenty lines here because the twenty lines had a bug
    // that no simulation in this repository could reach: the window it opens
    // is exactly as wide as memory is slow, and verilator/sim_ram.v answers in
    // one cycle where DDR3 takes tens. A module can be driven against a slow
    // memory on its own; an inline `always_ff` cannot. Read that file before
    // touching this instantiation - it has the whole diagnosis, including the
    // three different hardware symptoms that came out of the one line.
    //
    // A memory cycle only reaches the RAM model when MEMCFG has a valid bank
    // covering it. Everything else in the two memory windows is answered here
    // as zero - see sgi_memmap.sv on why that matters to POST.
    wire cpu_ram_req = bus_req && sel_ram && mem_hit;
    wire arb_cpu_wait, arb_dma_go;     // observation only: the counters below
    wire cpu_ram_ack;
    wire [63:0] cpu_ram_rdata;   // the port's word, or ram_arb's prefetch buffer's
    wire arb_pf_hit, arb_pf_fill, arb_dpf_hit, arb_dpf_fill;
    wire cpu_ram_last;
    wire dma_port_ack;
    wire dma_grant;

    // ram_arb's port side goes through the second-level cache (build 56) on
    // its way to the real port; a hit never reaches ram_req.
    wire        arb_ram_req, arb_ram_we, arb_ram_ifill, arb_ram_dfill;
    wire [31:0] arb_ram_addr;
    wire [63:0] arb_ram_wdata, arb_ram_rdata;
    wire  [7:0] arb_ram_be;
    wire  [3:0] arb_ram_burst;
    wire [191:0] arb_ram_wdata3;
    wire        arb_ram_ack, arb_ram_last;
    wire l2_hit_i, l2_hit_d, l2_fill_i, l2_fill_d;

    ram_arb u_ram_arb (
        .clk        (clk),
        .reset      (reset),

        .cpu_req    (cpu_ram_req),
        .cpu_we     (bus_we),
        .cpu_addr   (mem_off),
        .cpu_wdata  (bus_wdata),
        .cpu_be     (bus_be),
        .cpu_burst  (bus_burst),
        .cpu_wdata3 (bus_wdata3),
        .cpu_ifill  (bus_ifill),
        .pf_enable  (ipf_enable && !l2_enable),
        .cpu_dfill  (bus_dfill),
        .dpf_enable (dpf_enable && !l2_enable),
        .ext_inval  (ex_inval),
        .cpu_ack    (cpu_ram_ack),
        .cpu_last   (cpu_ram_last),
        .cpu_rdata  (cpu_ram_rdata),

        .dma_req    (dma_req && dma_hit),
        .dma_we     (dma_we),
        .dma_addr   (dma_off),
        .dma_wdata  (dma_wdata),
        .dma_be     (dma_be),
        .dma_ack    (dma_port_ack),
        .dma_granted(dma_grant),

        .ram_req    (arb_ram_req),
        .ram_we     (arb_ram_we),
        .ram_addr   (arb_ram_addr),
        .ram_wdata  (arb_ram_wdata),
        .ram_be     (arb_ram_be),
        .ram_burst  (arb_ram_burst),
        .ram_wdata3 (arb_ram_wdata3),
        .ram_ifill  (arb_ram_ifill),
        .ram_dfill  (arb_ram_dfill),
        .ram_rdata  (arb_ram_rdata),
        .ram_ack    (arb_ram_ack),
        .ram_last   (arb_ram_last),

        .dbg_cpu_wait(arb_cpu_wait),
        .dbg_dma_go  (arb_dma_go),
        .dbg_pf_hit  (arb_pf_hit),
        .dbg_pf_fill (arb_pf_fill),
        .dbg_dpf_hit (arb_dpf_hit),
        .dbg_dpf_fill(arb_dpf_fill)
    );

    l2_cache u_l2 (
        .clk        (clk),
        .reset      (reset),
        .enable     (l2_enable),
        .ext_inval  (ex_inval),

        .up_req     (arb_ram_req),
        .up_we      (arb_ram_we),
        .up_addr    (arb_ram_addr),
        .up_wdata   (arb_ram_wdata),
        .up_be      (arb_ram_be),
        .up_burst   (arb_ram_burst),
        .up_wdata3  (arb_ram_wdata3),
        .up_ifill   (arb_ram_ifill),
        .up_dfill   (arb_ram_dfill),
        .up_rdata   (arb_ram_rdata),
        .up_ack     (arb_ram_ack),
        .up_last    (arb_ram_last),

        .dn_req     (ram_req),
        .dn_we      (ram_we),
        .dn_addr    (ram_addr),
        .dn_wdata   (ram_wdata),
        .dn_be      (ram_be),
        .dn_burst   (ram_burst),
        .dn_wdata3  (ram_wdata3),
        .dn_rdata   (ram_rdata),
        .dn_ack     (ram_ack),
        .dn_last    (ram_last),

        .dbg_hit_i  (l2_hit_i),
        .dbg_hit_d  (l2_hit_d),
        .dbg_fill_i (l2_fill_i),
        .dbg_fill_d (l2_fill_d)
    );

    // The engine's addresses are physical, so they go through the same MEMCFG
    // decode the CPU's do. A second instance rather than a mux on one: the
    // CPU's `mem_hit` feeds the grant, so feeding the grant back into the
    // address would close a combinational loop.
    logic        dma_hit;
    logic [31:0] dma_off;

    sgi_memmap u_memmap_dma (
        .clk     (clk),
        .mem_mb (mem_mb),
        .memcfg0 (mc_memcfg0),
        .memcfg1 (mc_memcfg1),
        .addr    (dma_addr),
        .hit     (dma_hit),
        .offset  (dma_off)
    );

    // A DMA address outside any valid bank is a descriptor chain pointing at
    // nothing. It is answered here with zeros - the same thing sgi_memmap does
    // for a CPU access outside a valid bank - so that the engine keeps walking
    // instead of wedging on an ack that never comes. A real HPC3 would take a
    // GIO64 timeout; what must not happen is a hang three layers from its
    // cause, and `tests/run-dma.sh` points a chain at 0x40000000 to check it.
    //
    // One shot: the engine holds `dma_req` until it is answered, so without
    // the self-clear this would ack the same request on every cycle until the
    // engine noticed the first one.
    logic dma_miss_ack;
    always_ff @(posedge clk)
        dma_miss_ack <= !reset && dma_req && !dma_hit && !dma_miss_ack;

    // `ram_owner_dma` says a DMA owns the answer; this says which one. Without
    // it the MC's fill acks would land on the SCSI channel as completed
    // descriptor cycles.
    logic dma_owner_mc;
    always_ff @(posedge clk) begin
        if (reset)        dma_owner_mc <= 1'b0;
        else if (ram_req) dma_owner_mc <= dma_grant && mc_owns;
    end

    wire dma_ack_any = dma_port_ack | dma_miss_ack;
    wire dma_ack_mc  = dma_miss_ack ? mc_owns : dma_owner_mc;

    assign sdma_ack  = dma_ack_any && !dma_ack_mc;
    assign mcd_ack   = dma_ack_any &&  dma_ack_mc;
    assign dma_rdata = dma_miss_ack ? 64'h0 : ram_rdata;

    assign prom_req  = bus_req && sel_prom;
    assign prom_addr = bus_addr - PROM_BASE;

    assign gio_req   = bus_req && sel_gio && gio_present;
    assign gio_we    = bus_we;
    assign gio_addr  = bus_addr - GIO0_BASE;
    assign gio_wdata = bus_wdata;
    assign gio_be    = bus_be;

    //------------------------------------------------------------------
    // MC - memory controller
    //------------------------------------------------------------------
    // Its registers are 64-bit and only the low half exists, so the module
    // takes the whole doubleword and picks the half itself; see sgi_mc.sv on
    // why the low half is the only one a big-endian CPU may use.
    logic [63:0] mc_rdata;
    logic        mc_ack;
    logic        ee_cs, ee_sk, ee_di, ee_do;

    sgi_mc #(.MEMCFG0_RESET(MEMCFG0_POR)) u_mc (
        .clk     (clk),
        .reset   (reset),
        .ce      (ce),
        .sel     (bus_req && sel_mc),
        .we      (bus_we),
        .addr    (bus_addr[16:0]),
        .be      (bus_be),
        .wdata   (bus_wdata),
        .rdata   (mc_rdata),
        .ack     (mc_ack),
        .ee_cs   (ee_cs),
        .ee_sk   (ee_sk),
        .ee_di   (ee_di),
        .ee_do   (ee_do),
        .memcfg0 (mc_memcfg0),
        .memcfg1 (mc_memcfg1),

        .dma_m_req   (mce_req),
        .dma_m_we    (mce_we),
        .dma_m_addr  (mce_addr),
        .dma_m_wdata (mce_wdata),
        .dma_m_be    (mce_be),
        .dma_m_rdata (dma_rdata),
        .dma_m_ack   (mcd_ack),

        .dma_g_req   (mcg_req),
        .dma_g_we    (mcg_we),
        .dma_g_addr  (mcg_addr),
        .dma_g_wdata (mcg_wdata),
        .dma_g_rdata (mcg_rdata),
        .dma_g_ack   (mcg_ack),

        .dma_int     (mc_dma_int),
        .dma_dbg     (mc_dma_dbg),
        .dma_addrs   (mc_dma_addrs)
    );

    // The engine's GIO beats. IRIX aims every one of them at REX3's HOSTRW
    // register inside the graphics window; a beat anywhere else answers
    // zero one cycle later, exactly like the DMA memory port's hole answer,
    // so a bad descriptor cannot hang the engine three layers from its cause.
    wire mcg_gfx = (mcg_addr >= GFX_BASE) && (mcg_addr < GFX_BASE + GFX_SIZE)
                 && gfx_present;

    logic        mcg_miss_ack;
    always_ff @(posedge clk)
        mcg_miss_ack <= !reset && mcg_req && !mcg_gfx && !mcg_miss_ack;

    logic        npd_ack;
    logic [63:0] npd_rdata;
    assign mcg_ack   = npd_ack | mcg_miss_ack;
    assign mcg_rdata = npd_ack ? npd_rdata : 64'h0;

    // The R4000 configuration EEPROM. On hardware this is a real chip on the
    // CPU daughtercard; here it is volatile, which costs nothing yet because
    // the PROM rewrites the one word it cares about on every boot.
    eeprom_93c56 u_eeprom (
        .clk    (clk),
        .reset  (reset),
        .mac_addr(mac_addr),
        .cs     (ee_cs),
        .sk     (ee_sk),
        .di     (ee_di),
        .do_out (ee_do)
    );

    //------------------------------------------------------------------
    // HPC3
    //------------------------------------------------------------------
    logic [63:0] hpc3_rdata;
    logic        hpc3_ack;

    wire enet_irq;

    sgi_hpc3 #(.AUDIO_CLK_HZ(AUDIO_CLK_HZ)) u_hpc3 (
        .clk     (clk),
        .reset   (reset),
        .sel     (bus_req && (bus_addr >= HPC3_BASE)
                           && (bus_addr < HPC3_BASE + HPC3_SIZE)
                           && !sel_ioc && !sel_rtc),
        .we      (bus_we),
        .addr    (bus_addr[18:0]),
        .aoff    (bus_aoff),
        .be      (bus_be),
        .wdata   (bus_wdata),
        .rdata   (hpc3_rdata),
        .ack     (hpc3_ack),
        .claimed (hpc3_claimed),

        .dma_req   (sdma_req),
        .dma_we    (sdma_we),
        .dma_addr  (sdma_addr),
        .dma_wdata (sdma_wdata),
        .dma_be    (sdma_be),
        .dma_rdata (dma_rdata),
        .dma_ack   (sdma_ack),

        .scsi_dev_req    (scsi_dev_req),
        .scsi_dev_dir_in (scsi_dev_dir_in),
        .scsi_dev_wdata  (scsi_dev_wdata),
        .scsi_dev_eop    (scsi_dev_eop),
        .scsi_dev_ack    (scsi_dev_ack),
        .scsi_dev_rdata  (scsi_dev_rdata),
        .scsi_dev_reset  (scsi_dev_reset),

        .scsi_dma_irq    (scsi_dma_irq),
        .dbg_scsi0_dma   (dbg_hpc3_dma),

        .audio_en        (audio_en),
        .audio_l         (audio_l),
        .audio_r         (audio_r),
        .dbg_audio       (dbg_audio_bcn),

        .ex_rd           (ex_rd),
        .ex_wr           (ex_wr),
        .ex_idx          (ex_idx),
        .ex_seq          (ex_seq),
        .ex_wdata        (ex_wdata),
        .ex_rdata        (ex_rdata),
        .ex_done         (ex_done),
        .enet_irq        (enet_irq)
    );

    //------------------------------------------------------------------
    // IOC2 / SCC
    //------------------------------------------------------------------
    // The SCC's four ports sit at IOC +0x30..+0x3F on a stride of 4. A
    // doubleword cycle therefore covers two of them at once, so the enabled
    // byte lanes pick which one is actually being addressed - the CPU never
    // touches both halves in one access.
    logic        scc_sel;
    logic  [1:0] scc_reg;
    logic  [3:0] scc_be;
    logic [31:0] scc_wdata, scc_rdata;
    logic        scc_ack;
    logic        hi_word;     // the access is in the upper word of the pair

    assign scc_sel = bus_req && sel_ioc
                     && (bus_addr[7:0] >= 8'h30) && (bus_addr[7:0] < 8'h40);
    assign hi_word = bus_aoff[2];
    assign scc_reg = {bus_addr[3], hi_word};
    assign scc_be    = hi_word ? bus_be[3:0]         : bus_be[7:4];
    assign scc_wdata = hi_word ? bus_wdata[31:0]     : bus_wdata[63:32];

    sgi_scc u_scc (
        .clk      (clk),
        .reset    (reset),
        .sclk     (sclk),
        .sel      (scc_sel),
        .port     (scc_reg),
        .we       (bus_we),
        .be       (scc_be),
        .wdata    (scc_wdata),
        .rdata    (scc_rdata),
        .ack      (scc_ack),
        .rxda     (rxda),
        .txda     (txda),
        .rxdb     (rxdb),
        .txdb     (txdb),
        .int_n    (scc_int_n),
        .tx_valid (tx_valid),
        .tx_data  (tx_data),
        .tx_chan  (tx_chan)
    );

    // ---- the PC keyboard/mouse controller, at +0x40/+0x44 ---------------
    // Carved out of the IOC window for the same reason the SCC is: reading
    // its data port pops a byte, so it needs the access decoded down to one
    // word rather than sgi_ioc's read-both-halves-and-let-the-CPU-choose.
    // +0x40 is the data port and +0x44 the command/status port, so the word
    // within the doubleword is which of the two - and on a big-endian bus
    // the word at +0 is the high half.
    logic       kbd_sel;
    logic       kbd_is_cmd;
    logic [7:0] kbd_din, kbd_dout;
    logic       kbd_irq, mouse_irq;

    assign kbd_sel    = bus_req && sel_ioc
                        && (bus_addr[7:0] >= 8'h40) && (bus_addr[7:0] < 8'h48);
    assign kbd_is_cmd = bus_aoff[2];
    assign kbd_din    = kbd_is_cmd ? bus_wdata[7:0] : bus_wdata[39:32];

    i8042 u_kbd (
        .clk       (clk),
        .reset     (reset),
        .ce        (ce),
        .sel       (kbd_sel),
        .we        (bus_we),
        .is_cmd    (kbd_is_cmd),
        .din       (kbd_din),
        .dout      (kbd_dout),
        .ps2_key   (ps2_key),
        .ps2_mouse (ps2_mouse),
        .irq_kbd   (kbd_irq),
        .irq_mouse (mouse_irq)
    );

    // One cycle of latency, to match every other device's registered ack.
    logic kbd_ack;
    always_ff @(posedge clk) kbd_ack <= reset ? 1'b0 : kbd_sel;

    // ---- SCSI controller 0 ----------------------------------------------
    logic [63:0] scsi_rdata;
    logic        scsi_ack, scsi_irq;

    sgi_scsi u_scsi0 (
        .clk          (clk),
        .reset        (reset),
        .ce           (ce),
        .sel          (bus_req && sel_scsi0),
        .we           (bus_we),
        .aoff         (bus_aoff),
        .wdata        (bus_wdata),
        .rdata        (scsi_rdata),
        .ack          (scsi_ack),
        .irq          (scsi_irq),
        .chip_reset   (scsi_dev_reset),
        .dma_req      (scsi_dev_req),
        .dma_dir_in   (scsi_dev_dir_in),
        .dma_wdata    (scsi_dev_wdata),
        .dma_eop      (scsi_dev_eop),
        .dma_ack      (scsi_dev_ack),
        .dma_rdata    (scsi_dev_rdata),
        .img_mounted  (scsi_img_mounted),
        .img_blocks   (scsi_img_blocks),
        .sd_lba       (scsi_sd_lba),
        .sd_blk_cnt   (scsi_sd_blk_cnt),
        .sd_rd        (scsi_sd_rd),
        .sd_wr        (scsi_sd_wr),
        .sd_ack       (scsi_sd_ack),
        .sd_buff_addr (scsi_sd_buff_addr),
        .sd_buff_dout (scsi_sd_buff_dout),
        .sd_buff_din  (scsi_sd_buff_din),
        .sd_buff_wr   (scsi_sd_buff_wr),
        .din_lookahead_en (scsi_din_lookahead),
        .din_strict   (scsi_din_strict),
        .dbg_bcn      (dbg_scsi_bcn),
        .dbg_stat     (dbg_scsi_stat)
    );

    // The rest of the IOC window: panel, SYS_ID, reset/LED, and the INT2
    // interrupt controller at +0x80.
    logic [63:0] ioc_rdata;
    logic        ioc_ack;

    sgi_ioc #(.PIT_TICK_DIV(PIT_TICK_DIV)) u_ioc (
        .clk       (clk),
        .reset     (reset),
        .ce        (ce),
        .sel       (bus_req && sel_ioc && !scc_sel && !kbd_sel),
        .we        (bus_we),
        .addr      (bus_addr[7:0]),
        .aoff      (bus_aoff),
        .be        (bus_be),
        .wdata     (bus_wdata),
        .rdata     (ioc_rdata),
        .ack       (ioc_ack),
        // INT2's sources. Everything not listed is a device this core does
        // not have yet, and reads as an interrupt that never fires:
        //   L0  0 FIFO full, 2 SCSI1, 3 Ethernet, 4 MC DMA, 5 parallel,
        //       6 graphics
        //   L1  0/2 general purpose, 1 panel, 4 HPC DMA, 5 AC fail,
        //       6 video vsync, 7 vertical retrace
        //   MAP 6/7 the two GIO expansion slots
        // Bit 7 of L0 and bit 3 of L1 are the mappable summaries and are
        // generated inside the IOC, so what is passed there does not matter.
        // SCSI0's INT2 line is the OR of the controller's own interrupt and
        // the HPC3 channel's DMA interrupt, which is what IRIS's callback
        // does: `Scsi0 => intstat & (SCSI0_DEV | SCSI0_DMA) != 0`. Nothing has
        // exercised the DMA half - the PROM polls and its descriptors do not
        // set XIE - so this is wiring, not a tested path.
        //
        // L0 bit 4 is the MC's DMA-done level: IRIX's ng1 driver installs
        // ng1_dma_intr on local vector 4 and SLEEPS on it for every pixel
        // DMA X issues - `ng1 pixel dma write timeout` was this bit being
        // hardwired zero as much as it was the engine moving no data.
        // L1 bit 7 is the graphics board's vertical retrace: REX3's VRINT
        // latch, set per retrace and cleared by the CPU's STATUS read -
        // which is what retires the interrupt. Wiring the raw vblank level
        // here instead starved the machine (docs/design/newport-vdma.md, build 12).
        // L0 bit 3 is the Ethernet: the SEEQ's status and HPC3's XIE, from
        // sgi_hpc3's window.
        .l0_source ({3'b000, mc_dma_int, enet_irq, 1'b0,
                     scsi_irq | scsi_dma_irq, 1'b0}),
        .l1_source ({np_vblank, 7'h00}),
        // The SCC and the keyboard controller are mappable sources, not local
        // ones: they arrive through MAP_STAT and reach the CPU only if
        // software has pointed MAP_MASK0 or MAP_MASK1 at them. `int_n` is
        // active low, as the Z8530's INT pin is.
        .map_source ({2'b00, ~scc_int_n, kbd_irq | mouse_irq, 4'h0}),
        .irq_lines (irq_lines),
        .int2_state (int2_state_o),
        .power_off  (power_off)
    );

    assign irq_lines_o = irq_lines;

    // SGI: interrupt-delivery beacon words (docs/29). scsi_irq/scsi_dma_irq
    // are the two sources ORed onto INT2 L0 bit 1; irq_lines[0] is IP2, the
    // level INT2 drives to the CPU for LOCAL0. int2_state is
    // {map_stat, L1_MASK, l1_stat, L0_MASK, l0_stat} (sgi_ioc.sv), so
    // int2_state[1] is the SCSI source and int2_state[9] its L0 mask bit.
    assign dbg_int_bcn[0] = { 8'hE2, scsi_irq, scsi_dma_irq, irq_lines[4:0],
                              9'b0, int2_state_o };
    assign dbg_int_bcn[1] = { dbg_pc, dbg_cop0 };

    // ---- CPU performance counters (docs/design/cpu-speed-tlb-icache.md) ------------------------------
    // WHERE THE CLOCKS GO, COUNTED RATHER THAN SAMPLED. tools/misterdeploy/
    // prof.py samples word 10 and says which code is running and whether the
    // pipeline was held; these count every clock and every event, which is
    // what a miss RATE and a cost PER MISS come from. Two readings a workload
    // apart are the workload (bcnread.py --perf).
    //
    //   w0 {instructions retired /64,    clocks with no stall /64}
    //   w1 {clocks the fetch stage held /64, clocks execute held /64}
    //   w2 {clocks writeback held /64,   clocks in a TLB walk /64}
    //   w3 {clocks an I-cache fill was on the bus /64, a D-cache fill /64}
    //   w4 {I-cache fills,               D-cache fills}
    //   w5 {D-cache writeback beats,     uncached fetches}
    //   w6 {instruction TLB walks,       data TLB walks}
    //   w7 {bus transactions issued,     clocks a transaction was on the bus /64}
    //   w8 {I-cache fills requested after an instruction TLB walk,
    //       fill requests the I-cache answered from a line it held}
    //   w9 {clocks a CPU access waited behind a DMA transaction /64,
    //       DMA transactions issued}                              (build 37)
    //
    // "/64" counters are 38 bits wide and report the top 32 (46 minutes at
    // 50 MHz before they wrap); event counters are plain 32 bits. The stall
    // vector and the TLB walk states come off dbg_cop0 (cpu_cop0.vhd), the
    // fill and bus events off the CPU's dbg_perf port.
    wire        pf_run   = (dbg_cop0[17:13] == 5'd0);
    wire        pf_st1   = dbg_cop0[13];
    wire        pf_st3   = dbg_cop0[15];
    wire        pf_st4   = dbg_cop0[16];
    wire        pf_tlbd  = dbg_cop0[10];
    wire        pf_tlbi  = dbg_cop0[11];
    logic       pf_tlbd_q, pf_tlbi_q;
    logic [37:0] pc_retired, pc_run, pc_st1, pc_st3, pc_st4, pc_tlb,
                 pc_ifill_bus, pc_dfill_bus, pc_bus, pc_arb_wait;
    logic [31:0] pc_ifills, pc_dfills, pc_wbbeats, pc_ufetch, pc_tlbi_walks,
                 pc_tlbd_walks, pc_memreq, pc_irefills, pc_icached, pc_dma_n,
                 pc_pf_hits, pc_pf_fills, pc_dpf_hits, pc_dpf_fills;

    // The CPU's events are counted in the CPU's clock (cpu_clk: with
    // CPU_XCLK they are one-CPU-clock pulses the bus clock could miss, and
    // "clocks" means CPU clocks); the arbiter's and the second level's in
    // the bus clock, below.
    // reset is combinational at the top level: one bus-clock register before
    // the CPU-clock one, for the same 5 ns reason as bus_cpu_reset above.
    logic bus_ctr_reset, cpu_ctr_reset;
    always_ff @(posedge clk)     bus_ctr_reset <= reset;
    always_ff @(posedge cpu_clk) cpu_ctr_reset <= bus_ctr_reset;

    always_ff @(posedge cpu_clk) begin
        if (cpu_ctr_reset) begin
            pf_tlbd_q     <= 1'b0;
            pf_tlbi_q     <= 1'b0;
            pc_retired    <= '0;
            pc_run        <= '0;
            pc_st1        <= '0;
            pc_st3        <= '0;
            pc_st4        <= '0;
            pc_tlb        <= '0;
            pc_ifill_bus  <= '0;
            pc_dfill_bus  <= '0;
            pc_bus        <= '0;
            pc_ifills     <= '0;
            pc_dfills     <= '0;
            pc_wbbeats    <= '0;
            pc_ufetch     <= '0;
            pc_tlbi_walks <= '0;
            pc_tlbd_walks <= '0;
            pc_memreq     <= '0;
            pc_irefills   <= '0;
            pc_icached    <= '0;
        end else begin
            pf_tlbd_q <= pf_tlbd;
            pf_tlbi_q <= pf_tlbi;
            if (dbg_retire)             pc_retired    <= pc_retired + 38'd1;
            if (pf_run)                 pc_run        <= pc_run + 38'd1;
            if (pf_st1)                 pc_st1        <= pc_st1 + 38'd1;
            if (pf_st3)                 pc_st3        <= pc_st3 + 38'd1;
            if (pf_st4)                 pc_st4        <= pc_st4 + 38'd1;
            if (pf_tlbd | pf_tlbi)      pc_tlb        <= pc_tlb + 38'd1;
            if (cpu_perf[6])            pc_ifill_bus  <= pc_ifill_bus + 38'd1;
            if (cpu_perf[7])            pc_dfill_bus  <= pc_dfill_bus + 38'd1;
            if (cpu_perf[5])            pc_bus        <= pc_bus + 38'd1;
            if (cpu_perf[0])            pc_ifills     <= pc_ifills + 32'd1;
            if (cpu_perf[1])            pc_dfills     <= pc_dfills + 32'd1;
            if (cpu_perf[2])            pc_wbbeats    <= pc_wbbeats + 32'd1;
            if (cpu_perf[3])            pc_ufetch     <= pc_ufetch + 32'd1;
            if (pf_tlbi && !pf_tlbi_q)  pc_tlbi_walks <= pc_tlbi_walks + 32'd1;
            if (pf_tlbd && !pf_tlbd_q)  pc_tlbd_walks <= pc_tlbd_walks + 32'd1;
            if (cpu_perf[4])            pc_memreq     <= pc_memreq + 32'd1;
            if (cpu_perf[8])            pc_irefills   <= pc_irefills + 32'd1;
            if (cpu_perf[9])            pc_icached    <= pc_icached + 32'd1;
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            pc_arb_wait   <= '0;
            pc_dma_n      <= '0;
            pc_pf_hits    <= '0;
            pc_pf_fills   <= '0;
            pc_dpf_hits   <= '0;
            pc_dpf_fills  <= '0;
        end else begin
            if (arb_cpu_wait)           pc_arb_wait   <= pc_arb_wait + 38'd1;
            if (arb_dma_go)             pc_dma_n      <= pc_dma_n + 32'd1;
            // With the second level on (build 56) these count its hits and
            // its fetches instead: the buffers are off, the words keep their
            // meaning of "fills answered on chip / fills that went to DDR3".
            if (arb_pf_hit  | l2_hit_i)  pc_pf_hits    <= pc_pf_hits + 32'd1;
            if (arb_pf_fill | l2_fill_i) pc_pf_fills   <= pc_pf_fills + 32'd1;
            if (arb_dpf_hit | l2_hit_d)  pc_dpf_hits   <= pc_dpf_hits + 32'd1;
            if (arb_dpf_fill | l2_fill_d) pc_dpf_fills <= pc_dpf_fills + 32'd1;
        end
    end

    assign dbg_perf_bcn[0] = { pc_retired[37:6],   pc_run[37:6] };
    assign dbg_perf_bcn[1] = { pc_st1[37:6],       pc_st3[37:6] };
    assign dbg_perf_bcn[2] = { pc_st4[37:6],       pc_tlb[37:6] };
    assign dbg_perf_bcn[3] = { pc_ifill_bus[37:6], pc_dfill_bus[37:6] };
    assign dbg_perf_bcn[4] = { pc_ifills,          pc_dfills };
    assign dbg_perf_bcn[5] = { pc_wbbeats,         pc_ufetch };
    assign dbg_perf_bcn[6] = { pc_tlbi_walks,      pc_tlbd_walks };
    assign dbg_perf_bcn[7] = { pc_memreq,          pc_bus[37:6] };
    assign dbg_perf_bcn[8] = { pc_irefills,        pc_icached };
    assign dbg_perf_bcn[9] = { pc_arb_wait[37:6],  pc_dma_n };
    // w10 {register 31 at retirement, the PC last retired}: sampled beside
    // word 10's PC, the caller of a leaf routine (prof.py, profan.py). Not a
    // counter; beacon ver 13.
    assign dbg_perf_bcn[10] = { dbg_ra, dbg_rpc };
    // w11 {instruction fills answered from ram_arb's prefetch buffer, fills
    // that fetched the two lines after their own} (build 46, beacon ver 16).
    assign dbg_perf_bcn[11] = { pc_pf_hits, pc_pf_fills };
    // w12 {data fills answered from ram_arb's data buffer, data fills that
    // fetched two lines on a stream} (build 47, beacon ver 17).
    assign dbg_perf_bcn[12] = { pc_dpf_hits, pc_dpf_fills };

    // VDMA beacon words (docs/design/newport-vdma.md): the MC engine, the descriptor, and the
    // Newport's view of what arrived - enough to say from the board which
    // link of CPU -> MC engine -> REX3 -> interrupt a wedged X is stuck on.
    assign dbg_vdma_bcn[0] = mc_dma_dbg;
    assign dbg_vdma_bcn[1] = mc_dma_addrs;
    assign dbg_vdma_bcn[2] = { 16'h4E44, 14'b0, np_vblank, mc_dma_int,
                               np_nd_dbg };
    assign dbg_vdma_bcn[3] = np_disp_dbg;

    // The Dallas RTC and the NVRAM the PROM keeps its environment in. Also
    // inside HPC3's window - it is the battery-backed-RAM chip select.
    logic [63:0] rtc_rdata;
    logic        rtc_ack;

    sgi_ds1386 #(.TICK_DIV(RTC_TICK_DIV)) u_rtc (
        .clk   (clk),
        .reset (reset),
        .mac_addr(mac_addr),
        .ce    (ce),
        .host_rtc(host_rtc),
        .sel   (bus_req && sel_rtc),
        .we    (bus_we),
        .addr  (bus_addr[14:0]),
        .be    (bus_be),
        .wdata (bus_wdata),
        .rdata (rtc_rdata),
        .ack   (rtc_ack)
    );

    //------------------------------------------------------------------
    // Newport graphics
    //------------------------------------------------------------------
    logic [63:0] gfx_rdata;
    logic        gfx_ack;
    logic        gfx_absent_ack;
    logic        np_vblank;
    logic [31:0] np_nd_dbg;
    logic [63:0] np_disp_dbg;

    // With no board fitted the window still answers zero rather than being
    // left unclaimed: REX3's STATUS reads busy forever if an unclaimed cycle
    // answers all ones, and the PROM polls it 100000 times before giving up.
    always_ff @(posedge clk)
        gfx_absent_ack <= !reset && bus_req && sel_gfx && !gfx_present;

    newport #(.FB_BASE(32'h0000_0000)) u_newport (
        .clk       (clk),
        .reset     (reset),
        .sel       (bus_req && sel_gfx && gfx_present),
        .we        (bus_we),
        .addr      (bus_addr[19:0]),
        .aoff      (bus_aoff),
        .be        (bus_be),
        .wdata     (bus_wdata),
        .rdata     (gfx_rdata),
        .ack       (gfx_ack),
        .nd_req    (mcg_req && mcg_gfx),
        .nd_we     (mcg_we),
        .nd_addr   (mcg_addr[19:0]),
        .nd_wdata  (mcg_wdata),
        .nd_rdata  (npd_rdata),
        .nd_ack    (npd_ack),
        .fbw_req   (fbw_req),
        .fbw_we    (fbw_we),
        .fbw_addr  (fbw_addr),
        .fbw_wdata (fbw_wdata),
        .fbw_be    (fbw_be),
        .fbw_rdata (fbw_rdata),
        .fbw_ack   (fbw_ack),
        .fbr_req   (fbr_req),
        .fbr_addr  (fbr_addr),
        .fbr_rdata (fbr_rdata),
        .fbr_ack   (fbr_ack),
        .fba_req   (fba_req),
        .fba_addr  (fba_addr),
        .fba_rdata (fba_rdata),
        .fba_ack   (fba_ack),
        .aux_mark      (aux_mark),
        .aux_mark_line (aux_mark_line),
        .ce_pix    (vid_ce_pix),
        .hsync     (vid_hsync),
        .vsync     (vid_vsync),
        .de        (vid_de),
        .vid_r     (vid_r),
        .vid_g     (vid_g),
        .vid_b     (vid_b),
        .gfx_irq   (),
        .vblank_irq (np_vblank),
        .dbg_nd    (np_nd_dbg),
        .dbg_disp  (np_disp_dbg),
        .dbg_raw_index (dbg_raw_index)
    );

    //------------------------------------------------------------------
    // Response mux
    //------------------------------------------------------------------
    // Devices that answer combinationally get their ack generated here, one
    // cycle after the request, which keeps the CPU's mem_done edge clean.
    logic        none_ack;
    logic        gio_absent_ack;
    logic        mem_hole_ack;

    always_ff @(posedge clk) begin
        none_ack       <= 1'b0;
        gio_absent_ack <= 1'b0;
        mem_hole_ack   <= 1'b0;
        bus_unclaimed  <= 1'b0;

        if (!reset && bus_req) begin
            if (sel_ram && !mem_hit) mem_hole_ack <= 1'b1;
            if (sel_gio && !gio_present) gio_absent_ack <= 1'b1;
            if (sel_none) begin
                none_ack      <= 1'b1;
                bus_unclaimed <= 1'b1;
            end
        end
    end

    // `cpu_ram_ack` comes from ram_arb, which is the only thing that knows
    // whose answer `ram_ack` is. Letting a DMA cycle's ack through here would
    // finish a CPU cycle that is still waiting, with the DMA's data on it.
    assign bus_ack   = cpu_ram_ack | prom_ack | gio_ack | mc_ack | hpc3_ack
                     | ioc_ack | rtc_ack | scc_ack | kbd_ack | scsi_ack | none_ack | gio_absent_ack
                     | mem_hole_ack | gfx_ack | gfx_absent_ack;

    // Only main memory streams a burst. Every other responder answers a
    // burst request with its one word and says so, and r4300_bus fetches the
    // rest of the line one word at a time - the PROM included, which is why
    // a fill that lands there still works, only slowly.
    assign bus_last  = cpu_ram_ack ? cpu_ram_last : 1'b1;

    // Mirror the SCC's 32-bit answer into both halves of the doubleword so the
    // read shift in r4300_bus lands on it whichever word was addressed.
    assign bus_rdata = (mem_hole_ack | gfx_absent_ack) ? 64'h0
                     : gfx_ack  ? gfx_rdata
                     : cpu_ram_ack ? cpu_ram_rdata
                     : prom_ack ? prom_rdata
                     : gio_ack  ? gio_rdata
                     : mc_ack   ? mc_rdata
                     : hpc3_ack ? hpc3_rdata
                     : scsi_ack ? scsi_rdata
                     : kbd_ack  ? {24'h0, kbd_dout, 24'h0, kbd_dout}
                     : scc_ack  ? {scc_rdata, scc_rdata}
                     : ioc_ack  ? ioc_rdata
                     : rtc_ack  ? rtc_rdata
                     :            64'hFFFF_FFFF_FFFF_FFFF;

    // ---- observability ----
    assign bus_req_o   = bus_req;
    assign bus_we_o    = bus_we;
    assign bus_addr_o  = bus_addr;
    assign bus_wdata_o = bus_wdata;
    assign bus_be_o    = bus_be;
    assign bus_rdata_o = bus_rdata;
    assign bus_ack_o   = bus_ack;
    assign bus_mem_o   = cpu_ram_ack;
    assign bus_hole_o  = mem_hole_ack;

endmodule
