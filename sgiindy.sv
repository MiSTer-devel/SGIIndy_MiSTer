//============================================================================
//  sgiindy - the MiSTer top level for the SGI Indy (IP24) core.
//
//  This program is free software; you can redistribute it and/or modify it
//  under the terms of the GNU General Public License as published by the Free
//  Software Foundation; either version 3 of the License, or (at your option)
//  any later version. See NOTICE.md - the licence is GPL-3.0 because the
//  vendored CPU (the Killer Instinct core's R4600, from N64's R4300i) is.
//
//  WHAT THIS IS. The MiSTer wiring around the machine in rtl/sgi/sgi_indy.sv:
//  its memory, its PROM, its disks, its keyboard and mouse, its clock and its
//  screen, on a DE10-Nano. docs/reference/mister-integration.md describes it
//  in full; reports/summary.md has the current fit (tools/fit_report.py,
//  written by scripts/build.sh after every compile).
//
//  THE FOUR THINGS WORTH KNOWING BEFORE READING THE CODE:
//
//  1. EVERYTHING IS IN DDR3. Up to 128 MB of Indy memory and 16 MB of Newport
//     frame buffer, against 688 KB of M10K that the CPU's caches and the
//     graphics already use most of. ddr3_mux.sv carves the 256 MB window
//     MiSTer gives a core. The SDRAM pins are not used.
//  2. THE PROM COMES OFF THE SD CARD. It is SGI firmware; it is not in the
//     bitstream. The framework loads `boot.rom` out of the core's directory
//     by itself at startup; the OSD's "Load ROM" does the same job by hand.
//     Either way ioctl writes it into DDR3 and the core is held in reset
//     until the download finishes.
//  3. THE VIDEO IS CORRECT AND THE REFRESH IS LOW. VC2 runs the timing table
//     the PROM and IRIX program; the display enable is its visible window
//     cropped to the desktop's 1280 columns, 1280 x 1065 at the pins
//     (tests/run-newport.sh). VC2 derives its pixel clock by dividing the core
//     clock, so a table written for 107.5 MHz comes out at 50 and the frame
//     rate is about 28 Hz; the MiSTer scaler converts it to the HDMI mode.
//     60 Hz needs a second clock domain, not a faster core.
//  4. WITH NO GRAPHICS BOARD THE CONSOLE IS SERIAL. OSD "Display: Serial console"
//     makes the PROM and IRIX use the SCC's serial port, which is wired to the
//     MiSTer's UART pins.
//============================================================================

module emu
(
	`include "sys/emu_ports.vh"
);

///////// Ports this core does not use /////////

assign ADC_BUS  = 'Z;
assign USER_OUT = '1;
assign {UART_RTS, UART_DTR} = 0;
assign {SD_SCK, SD_MOSI, SD_CS} = 'Z;
// No SDRAM module is required: everything lives in the HPS's DDR3.
assign {SDRAM_DQ, SDRAM_A, SDRAM_BA, SDRAM_CLK, SDRAM_CKE, SDRAM_DQML, SDRAM_DQMH, SDRAM_nWE, SDRAM_nCAS, SDRAM_nRAS, SDRAM_nCS} = 'Z;

assign VGA_SL = 0;
assign VGA_F1 = 0;
assign VGA_SCALER  = 0;
assign VGA_DISABLE = 0;
assign HDMI_FREEZE = 0;
assign HDMI_BLACKOUT = 0;
assign HDMI_BOB_DEINT = 0;

// HAL2's DAC (rtl/sgi/hal2.sv): signed 16-bit, changing at the sample rate
// in clk_sys. audio_out.sv samples it in the audio clock domain and only takes
// a value that has held for two of its clocks, which is what makes driving it
// from another clock safe for a signal this slow.
wire [15:0] hal2_l, hal2_r;
assign AUDIO_S = 1;
assign AUDIO_L = hal2_l;
assign AUDIO_R = hal2_r;
assign AUDIO_MIX = 0;

assign BUTTONS = 0;

//////////////////////////////////////////////////////////////////

`include "build_id.v"
// THE MENU FOLLOWS THE COMPUTER-CORE OSD STANDARD (danifunker/hp9000-715_MiSTer,
// docs/osd-standard.md): media, Memory, then the submenus at fixed page numbers
// - P1 Machine, P2 Video, P3 Input, P4 Audio, P9 Debug - and
// "Apply and reset". Every setting is latched into `cfg` at reset (below); only
// the media and the Input page act at once.
//
// THE STATUS BITS DID NOT MOVE when the rows did, so scripts/setopt.sh still
// names the same bits. The Memory list did change order (32 MB first, as the
// standard asks: the smallest size that runs the usual OS), so the config
// version is 1 and Main keeps the settings in SGIINDY_v1.CFG, dropping the old
// SGIINDY.CFG instead of reading 48 MB as 32.
//
// P9 EXISTS ONLY IN A DEBUG BUILD (`define SGIINDY_DEBUG, e.g. a
// VERILOG_MACRO assignment in the .qsf). Its rows are the bring-up instruments;
// the logic behind them stays in every build, so setopt.sh can still use them
// on a release bitstream.
//
// P5 ADVANCED IS GONE since build 52: its one row, "SCSI cache" (status[17]),
// went with the FPGA block cache, whose job Main's write buffer took over. Bit
// 17 is reserved; a saved CFG may still hold it set, so nothing reads it and
// "Changes pending" ignores it.
localparam CONF_STR = {
	"SGIIndy;;",
	"-;",
	// `SC` RATHER THAN `S`, AND THE C IS THE WHOLE POINT: it makes the mount
	// SURVIVE A CORE RELOAD. The framework parses this string on the ARM side;
	// `S` mounts an image and forgets it, `SC` also writes the path to
	// /media/fat/config/SGIIndy.s<n> when it is selected (Main_MiSTer
	// menu.cpp:2782) and mounts it again from there at every core start
	// (user_io.cpp:977-1006), with no OSD interaction at all - the same shape
	// as boot.rom arriving at index 0.
	//
	// That matters here more than on most cores because this machine takes
	// thirty seconds to draw its boot screen and is relaunched constantly
	// during bring-up, and because the screenshot API does not capture the OSD,
	// so blind menu navigation cannot be verified.
	//
	// The saved path is written when an image is chosen in the OSD.
	// scripts/mount.sh writes it directly instead, because the screenshot API
	// does not capture the OSD and a blind menu walk cannot be verified. The
	// format is not a text file: FileSaveConfig writes the whole of menu.cpp's
	// `char selPath[1024]`, so the path goes in NUL-terminated and zero-padded.
	//
	// The PROM boots from SCSI ID 1 by default, so that slot is the `Pri.` one.
	"SC1,IMGISOCHD,Pri. disk (ID 1);",
	"SC2,IMGISOCHD,Disk (ID 2);",
	"SC3,IMGISOCHD,CD-ROM (ID 6);",
	// Index 0, NOT remembered (`F`, not `FC`): every start loads boot.rom, and
	// this picks another PROM for one session only. See PROM DOWNLOAD below.
	"F0,ROMBIN,Load ROM;",
	"-;",
	"O[14:12],Memory,32MB,48MB,64MB,128MB,192MB;",
	// THE NETWORK INTERFACE (docs/design/ethernet-plan.md) - which of the
	// MiSTer's interfaces the Indy's ec0 is wired to. Main_MiSTer's sgi_enet
	// reads these bits itself and reopens the link at once, so the row acts
	// without a reset and stays out of "Changes pending"; None is a pulled
	// cable. eth0 first and default, the standard's order (Dani 2026-10-23).
	"O[26:24],Network interface,eth0,None,eth1,macvlan,tap0;",
	"-;",
	"P1,Machine;",
	"P2,Video;",
	"P3,Input;",
	"P4,Audio;",
`ifdef SGIINDY_DEBUG
	"P9,Debug;",
`endif
	"-;",
	"h0-,Changes pending;",
	"R[0],Apply and reset;",

	"P1O[11],Primary caches,On,Off;",

	// FITTING THE GRAPHICS BOARD MOVES THE CONSOLE OFF THE SERIAL PORT (see
	// gfx_present below), so this is the standard's "display source".
	"P2O[10],Display,Graphics,Serial console;",
	"P2O[122:121],Aspect ratio,Original,Full Screen,[ARC1],[ARC2];",
	// Read from `status`, not `cfg`: it only changes the scaler's output size,
	// so it acts at once and is never pending (see VIDEO below).
	"P2O[124:123],Scale,Normal,V-Integer,Narrower HV-Integer,Wider HV-Integer;",

	"P3O[23],Swap Alt/Win keys,No,Yes;",

	// THE AUDIO SWITCH (rtl/sgi/hal2.sv). Off makes HAL2 report itself absent,
	// so the PROM plays no tune and IRIX never loads its audio driver - the
	// machine as it was before there was a sample path.
	"P4O[18],Audio,On,Off;",

`ifdef SGIINDY_DEBUG
	// A BRING-UP INSTRUMENT, NOT A FEATURE. The first hardware run drew a
	// perfect 1318x1024 raster and a black screen, and black has two causes
	// that look the same from outside: the frame buffer read returning
	// nothing, or the palette answering black for every index. This shows the
	// frame buffer's own colour index as grey with CMAP taken out of the path,
	// and serves index 0x80 for a line-cache miss instead of black - so the
	// three cases finally look different from each other.
	"P9O[28],Video debug,Off,Raw index;",
	// THE OTHER BRING-UP INSTRUMENT. With the graphics board unfitted the
	// machine demonstrably runs - main memory carries szmem's walking-bit
	// patterns - and the ARM's /dev/ttyS1 has counted rx:0 bytes, ever. So the
	// console is absent, and two very different things would look identical
	// from outside: the SCC not transmitting, or nothing between UART_TXD and
	// the HPS UART working at all. This puts a transmitter of the core's own
	// on the pin, in one clock domain or the other.
	"P9O[16:15],UART debug,Off,0x55 clk_sys,0x55 sclk;",
	// The A/B switches setopt.sh calls lookahead, dinstrict, ipf and dpf.
	"P9O[19],DATA IN look-ahead,On,Off;",
	"P9O[20],DATA IN guard,On,Off;",
	"P9O[21],I-fetch prefetch,On,Off;",
	"P9O[22],D-fetch prefetch,On,Off;",
	"P9O[27],L2 cache,On,Off;",
`endif
	"v,1;",
	"V,v",`BUILD_DATE
};

///////////////////////////   HPS   //////////////////////////////

// Four virtual drives: 0 is unused by the block interface (the PROM arrives
// through ioctl, not through sd_*), and 1..3 are SCSI. They are deliberately
// NOT one slot per SCSI ID: sgi_scsi.sv's TARGET_EN builds IDs 1, 2 and 6
// only, so three slots is the whole machine and seven would be four menu
// entries that can never be filled.
localparam int VDNUM = 4;

wire        forced_scandoubler;
wire  [1:0] buttons;
wire [127:0] status;
wire [10:0] ps2_key;
wire [24:0] ps2_mouse;
wire [64:0] host_rtc;

// THE SETTINGS THE MACHINE RUNS WITH, taken from the OSD at every reset (Apply
// and reset, the board's reset button, a core reload, a PROM download) - see
// RESET below for the latch. Everything that is a setting reads `cfg`, never
// `status`, so a row changed in the OSD does nothing until the reset. Before
// this, Primary caches switched under a running guest, and Memory reset the
// machine the moment the row changed.
reg [127:0] cfg;

// "Changes pending": an OSD value differs from the running one. Every setting
// field, and nothing else: not bit 0 (reset), not the Input page (bit 23 acts
// at once and is never pending).
wire osd_pending = {status[22:18], status[16:10], status[122:121]}
                != {cfg[22:18],    cfg[16:10],    cfg[122:121]};

// 1280x1024 is 5:4. The Indy's own monitor was 5:4 and the PROM's boot screen
// is drawn for it, so that is what "Original" means here.
wire [1:0] ar = cfg[122:121];

wire        ioctl_download;
wire [15:0] ioctl_index;
wire        ioctl_wr;
wire [26:0] ioctl_addr;
wire [15:0] ioctl_dout;

wire  [3:0] img_mounted;
wire        img_readonly;
wire [63:0] img_size;

wire [31:0] sd_lba[VDNUM];
wire  [5:0] sd_blk_cnt[VDNUM];
wire  [3:0] sd_rd, sd_wr, sd_ack;
wire [12:0] sd_buff_addr;
wire [15:0] sd_buff_dout;
wire [15:0] sd_buff_din[VDNUM];
wire        sd_buff_wr;

// The chipset presents a PER-TARGET lba and read-back word, and each menu
// slot takes its own target's pair - hps_io reads sd_lba[slot] for the slot
// it is servicing, so this is what keeps a disk request and a CD request that
// overlap from serving each other's addresses (docs/29's last-match-wins
// mux, retired 2026-09-02).
wire [31:0] scsi_sd_lba      [7];
wire [15:0] scsi_sd_buff_din [7];
wire  [6:0] scsi_sd_rd, scsi_sd_wr, scsi_sd_ack, scsi_img_mounted;
wire  [5:0] scsi_sd_blk_cnt;

assign sd_lba[0] = 0;
assign sd_lba[1] = scsi_sd_lba[1];
assign sd_lba[2] = scsi_sd_lba[2];
assign sd_lba[3] = scsi_sd_lba[6];
// Blocks per transaction, minus one. sgi_scsi issues one transaction at a
// time and says how long it is; hps_io reads the entry for the slot it is
// servicing, so every slot carries the same value. Always 0 (one sector)
// since the block cache went in build 52; builds 26-51 asked for up to 8.
assign sd_blk_cnt[0] = 6'd0;
assign sd_blk_cnt[1] = scsi_sd_blk_cnt;
assign sd_blk_cnt[2] = scsi_sd_blk_cnt;
assign sd_blk_cnt[3] = scsi_sd_blk_cnt;
assign sd_buff_din[0] = 0;
assign sd_buff_din[1] = scsi_sd_buff_din[1];
assign sd_buff_din[2] = scsi_sd_buff_din[2];
assign sd_buff_din[3] = scsi_sd_buff_din[6];

// Menu slot -> SCSI ID. Slot 1 is ID 1, slot 2 is ID 2, slot 3 is ID 6, which
// is where SGI put the internal CD-ROM and where CDROM_IDS elaborates one.
assign sd_rd = {scsi_sd_rd[6], scsi_sd_rd[2], scsi_sd_rd[1], 1'b0};
assign sd_wr = {scsi_sd_wr[6], scsi_sd_wr[2], scsi_sd_wr[1], 1'b0};
assign scsi_sd_ack       = {sd_ack[3], 3'b000, sd_ack[2], sd_ack[1], 1'b0};
assign scsi_img_mounted  = {img_mounted[3], 3'b000, img_mounted[2], img_mounted[1], 1'b0};

// Main's port into the Ethernet window (rtl/mister/sgi_enet_uio.sv).
wire [35:0] EXT_BUS;
wire        ex_rd, ex_wr, ex_done, ex_inval;
wire  [8:0] ex_idx;
wire [15:0] ex_seq;
wire [31:0] ex_wdata, ex_rdata;

sgi_enet_uio u_enet_uio
(
	.clk      (clk_sys),
	.EXT_BUS  (EXT_BUS),
	.ex_rd    (ex_rd),
	.ex_wr    (ex_wr),
	.ex_idx   (ex_idx),
	.ex_seq   (ex_seq),
	.ex_wdata (ex_wdata),
	.ex_rdata (ex_rdata),
	.ex_done  (ex_done),
	.ex_inval (ex_inval)
);

hps_io #(.CONF_STR(CONF_STR), .WIDE(1), .VDNUM(VDNUM)) hps_io
(
	.clk_sys(clk_sys),
	.HPS_BUS(HPS_BUS),
	.EXT_BUS(EXT_BUS),
	.gamma_bus(),

	.forced_scandoubler(forced_scandoubler),
	.buttons(buttons),
	.status(status),
	// bit 0: "h0-,Changes pending;"
	.status_menumask({15'd0, osd_pending}),

	.ps2_key(ps2_key),
	.ps2_mouse(ps2_mouse),

	// The MiSTer's clock, for the DS1386 (sgi_ds1386.sv, docs/design/r4600-accuracy-clock-disk.md).
	.RTC(host_rtc),

	.ioctl_download(ioctl_download),
	.ioctl_index(ioctl_index),
	.ioctl_wr(ioctl_wr),
	.ioctl_addr(ioctl_addr),
	.ioctl_dout(ioctl_dout),

	.img_mounted(img_mounted),
	.img_readonly(img_readonly),
	.img_size(img_size),

	.sd_lba(sd_lba),
	.sd_blk_cnt(sd_blk_cnt),
	.sd_rd(sd_rd),
	.sd_wr(sd_wr),
	.sd_ack(sd_ack),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din(sd_buff_din),
	.sd_buff_wr(sd_buff_wr)
);

///////////////////////////   CLOCKS   ///////////////////////////

// clk_cpu is the CPU's own clock, 66.667 MHz off the same 400 MHz VCO as
// clk_sys (/6 against /8): four CPU clocks to three system clocks, edges
// aligned every 60 ns, every path between the two timed by Quartus as one
// synchronous design. rtl/cpu/cpu_xclk.sv is the CPU's port across.
wire clk_sys, clk_cpu, pll_locked;
pll pll
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_sys),
	.outclk_1(clk_cpu),
	.locked(pll_locked)
);

localparam int CLK_SYS_HZ = 50_000_000;

// THE SCC'S SERIAL CLOCK IS 3.6864 MHz ON A REAL MACHINE and it is the only
// thing that sets the console's bit rate, so it cannot be approximated by a
// convenient integer divide: 50 MHz over 3.6864 MHz is 13.56. This is a
// numerically controlled oscillator instead - add a constant every clock and
// toggle on the carry - which lands within a fraction of a percent, and a
// UART does not care about a fraction of a percent.
//
//   INC = 2 * 3.6864e6 / 50e6 * 2^32   (twice, because it toggles)
localparam [31:0] SCLK_INC = 32'd633_187_924;
reg [31:0] sclk_acc;
reg        sclk;
always @(posedge clk_sys) begin
	reg carry;
	{carry, sclk_acc} <= {1'b0, sclk_acc} + {1'b0, SCLK_INC};
	if (carry) sclk <= ~sclk;
end

/////////////////////////   MEMORY SIZE   ///////////////////////

// EVERY ONE OF THESE IS A SIZE THE MC CAN ACTUALLY EXPRESS, which is not the
// same as any number of megabytes. A bank is four SIMMs and the parts that do
// not need the BNK bit give banks of 64, 16 and 4 MB, so an installable size
// is a sum of those across at most four banks - 32 is 16+16, 48 is 16+16+16,
// 64 is one bank. rtl/sgi/sgi_memmap.sv has the derivation, and asking for 32
// as one 32 MB bank is what made `--ram-mb 32` fail once: the PROM probed a
// bank that could not answer and its own diagnostic said so. All three boot in
// simulation and the PROM reports each one back.
//
// 128 MB IS 64 + 64, two banks of 16Mx36 SIMMs, and it is the largest size
// that needs no two-subbank SIMMs (sgi_memmap.sv does not model them; a real
// Indy reaches 256 MB only with those). ddr3_mux.sv puts the upper 64 MB
// above the frame buffer and the PROM, so neither moved.
//
// 32 MB IS FIRST, SO IT IS THE DEFAULT: the OSD standard lists the smallest
// size that runs the usual OS first. IRIX 5.3 runs in 32; IRIX 6.5 wants more.
// 192 MB IS 64 + 64 + 64 (build 67), three banks the way 48 is three banks of
// 16. Main memory's DDR3 region is 128 MB at window offset 0x08000000, and
// ddr3_mux's address is the window offset modulo 256 MB, so the third bank,
// offsets 128-192 MB, lands at 0x00000000-0x03FFFFFF - the 64 MB below the
// frame buffer that nothing used. Nothing moved and no mux logic changed.
// Main's sgi_enet, which reads and writes guest RAM for the Ethernet DMA,
// maps the whole window and wraps the same way (Main_MiSTer sgi-indy).
// THE FIELD GREW INTO BIT 14 so saved settings keep their meaning: 0-3 are
// 32/48/64/128 as before, and bit 14 was the debug build's "Video debug",
// which moved to bit 28.
wire [2:0] mem_sel = cfg[14:12];
wire [31:0] mem_mb = (mem_sel == 3'd1) ? 32'd48
                   : (mem_sel == 3'd2) ? 32'd64
                   : (mem_sel == 3'd3) ? 32'd128
                   : (mem_sel == 3'd4) ? 32'd192
                   :                     32'd32;

//////////////////////////   RESET   /////////////////////////////

// The core stays in reset while the PROM is being written into DDR3, and for
// a while afterwards. The tail matters: r4300_wrap.vhd's SETTLE_CLOCKS is
// 1024 because each cache answers reset by walking 512 tag entries one per
// clock and neither of them looks at the CPU's own reset - a first cached
// access landing inside that walk is not latched, and the pipeline wedges
// 4096 clocks later (found during bring-up; docs/history.md, note 08). This
// counter is the top level's half of the same rule.
// INDEX 0 IS BOTH WAYS IN. The CONF_STR entry above is `F0`, so a hand-picked
// file arrives as index 0 - and MiSTer's framework loads `boot.rom` from the
// core's own directory at startup with the same index 0, with no CONF_STR
// entry required and the `.rom` name hardcoded. One decode covers both, which
// is why there is no second download path for the automatic one.
//
// THE FRAMEWORK RELEASES RESET BEFORE IT SENDS boot.rom. It clears status[0]
// and only then starts the transfer, so between those two moments the CPU is
// fetching from a PROM region that holds whatever DDR3 came up with. That is
// survivable and not ignorable: the line below re-asserts reset the instant
// the download begins, and the counter holds it for 65,535 clocks after the
// end. Nothing the machine did in that window outlives the reset - the PROM
// region is read-only to the core, so garbage cannot have damaged the image
// that is about to be executed.
// THE WHOLE LOW BYTE, NOT JUST THE SLOT NUMBER. `ioctl_index` carries the slot
// in [5:0] and an EXTENSION INDEX in [7:6], and the framework uses that upper
// field for its own automatic uploads: at every core start it sends
// games/<core>/boot0.rom .. boot3.rom at index `i << 6` (Main_MiSTer
// user_io.cpp:1629), with no CONF_STR entry and no OSD. Matching on [5:0]
// alone therefore accepts boot1.rom, boot2.rom and boot3.rom AS THE BOOT PROM
// and writes them over it. Nothing does that today because those files do not
// exist, which is exactly what makes it worth fixing before one of them does -
// the symptom would be a machine that executes garbage from its first fetch,
// three layers from a file somebody dropped in the games directory.
wire prom_download = ioctl_download && (ioctl_index[7:0] == 8'd0);

reg [15:0] rst_cnt = 16'hFFFF;
always @(posedge clk_sys) begin
	if (RESET | status[0] | buttons[1] | prom_download | ~pll_locked)
		rst_cnt <= 16'hFFFF;
	else if (rst_cnt != 0)
		rst_cnt <= rst_cnt - 1'd1;
end
wire reset = (rst_cnt != 0);

// SOFT POWER-OFF. An Indy's power supply is under software control: IRIX 6's
// shutdown ends in cpu_powerdown, which clears IOC PANEL bit 0 and loops
// forever waiting for the lights to go out (it never prints "Okay to power
// off" - that is IRIX 5's path). Without this the guest sat behind "The
// system is shutting down" for ever (shutdown-hang-todo in the board tools).
// sgi_ioc.sv reports the falling edge, and the latch below answers it by
// resetting the CPU alone (not the machine: VC2 would lose its timing tables
// and the scaler its signal).
//
// WHAT THE BOARD DOES WITH THIS (build 60, 2026-10-29): the CPU comes back
// out of reset within a second and starts the PROM, which reads PANEL bit 0
// as 0 - the IOC was not reset - and shows its own "Okay to power off the
// system now. Press any key to restart." dialog; any key restarts the PROM
// and IRIX autoboots. That is the end point Dani wanted and the one shipped.
// It is NOT what the code below says: as written, powered_off should stay set
// (only a user reset clears it), the CPU should stay held and the screen
// should be the dark purple of the VGA mux. On the board BOTH outcomes occur:
// Dani saw the purple screen, my two runs saw the PROM dialog - so the latch
// sometimes releases within a second and sometimes holds; why is OPEN (sgi-board-tools/
// shutdown-hang-todo.md has a timeline of the releasing case).
// Left as is on Dani's call. A deliberate one-shot CPU reset pulse on the
// edge would be the honest form of the same behaviour.
wire power_off;
reg  powered_off = 1'b0;
always @(posedge clk_sys) begin
	if (RESET | status[0] | buttons[1] | prom_download | ~pll_locked)
		powered_off <= 1'b0;
	else if (power_off)
		powered_off <= 1'b1;
end

// THE SETTINGS ARE TAKEN FOR THE WHOLE RESET, not on one edge of it. At a core
// load the framework sends the saved status and then boot.rom, and the tail of
// 65,535 clocks after the download covers a status word that arrives late. The
// memory size in particular can only change here: the PROM sizes memory once
// (`szmem` writes the MC's config registers at boot) and nothing re-reads it.
always @(posedge clk_sys) if (reset) cfg <= status;

/////////////////////   PROM DOWNLOAD   //////////////////////////

// ioctl hands over two bytes at a time; DDR3 takes eight. Four halfwords are
// assembled and written as one doubleword.
//
// THE BYTE ORDER IS THE ONE THING HERE THAT CANNOT BE CHECKED WITHOUT
// HARDWARE. This core's memory convention is that `data[63-8*i -: 8]` is the
// byte at `addr + i`, so the FIRST byte of the file belongs in the MOST
// significant lane - the PROM is a big-endian MIPS image and the CPU fetches
// it as one. hps_io's WIDE mode presents the earlier of the two bytes in the
// LOW half of ioctl_dout, so each halfword is swapped end for end on the way
// in. If the machine comes up executing garbage from the very first fetch,
// this swap is the first thing to try inverting.
reg [63:0] dl_word;
reg [31:0] dl_addr;
reg        dl_req;
wire       dl_ack;

always @(posedge clk_sys) begin
	if (dl_req && dl_ack) dl_req <= 0;

	if (ioctl_wr && prom_download) begin
		case (ioctl_addr[2:1])
			2'd0: dl_word[63:48] <= {ioctl_dout[7:0], ioctl_dout[15:8]};
			2'd1: dl_word[47:32] <= {ioctl_dout[7:0], ioctl_dout[15:8]};
			2'd2: dl_word[31:16] <= {ioctl_dout[7:0], ioctl_dout[15:8]};
			2'd3: begin
				dl_word[15:0] <= {ioctl_dout[7:0], ioctl_dout[15:8]};
				dl_addr <= {5'b0, ioctl_addr[26:3], 3'b000};
				dl_req  <= 1;
			end
		endcase
	end

	if (reset && !prom_download) dl_req <= 0;
end

// THE MACHINE'S ETHERNET ADDRESS, AT RUN TIME.
//
// It cannot be compiled in: two boards on one network must not share it. The
// framework uploads games/<core>/boot0.rom .. boot3.rom at ioctl index `i << 6`
// at every core start, with no CONF_STR entry and no OSD (Main_MiSTer
// user_io.cpp:1629) - the same silent channel boot.rom arrives on at index 0.
// scripts/deploy.sh writes boot1.rom on the device, six bytes, with the
// MiSTer's own last octet in it, so index 0x40 is this machine's MAC.
//
// THE ORDER IS WHAT MAKES THIS WORK. The framework sends boot1.rom BEFORE
// boot.rom, and boot.rom's download re-asserts reset and holds it for 65,535
// clocks - so the address is latched well before the guest can read it, and
// sgi_ds1386.sv seeds it into the NVRAM three clocks after reset releases.
//
// Not reset: the PROM download's own reset would otherwise wipe it. The
// declared value is the fallback for a card with no boot1.rom on it, and it is
// a valid address rather than zeros, because a machine with no eaddr panics the
// IRIX installer - see rtl/sgi/eeprom_93c56.sv.
//
// hps_io's WIDE mode puts the earlier of each pair of bytes in the LOW half of
// ioctl_dout, the same swap the PROM download does above.
wire mac_download = ioctl_download && (ioctl_index[7:0] == 8'h40);
reg [47:0] mac_addr = 48'h08_00_69_12_34_56;

always @(posedge clk_sys) begin
	if (ioctl_wr && mac_download) begin
		case (ioctl_addr[2:1])
			2'd0: mac_addr[47:32] <= {ioctl_dout[7:0], ioctl_dout[15:8]};
			2'd1: mac_addr[31:16] <= {ioctl_dout[7:0], ioctl_dout[15:8]};
			2'd2: mac_addr[15:0]  <= {ioctl_dout[7:0], ioctl_dout[15:8]};
		endcase
	end
end

////////////////////////   KEYBOARD   ///////////////////////////

// SWAP ALT/WIN KEYS (P3 Input) acts at once, so it reads `status`, not `cfg`.
// i8042.sv hands the guest set 2 as it comes, so the swap is on set 2 codes,
// {extended, code}: left Alt 11, right Alt E0 11, left Win E0 1F, right Win
// E0 27. A key held down across the change is released as the other key.
wire [8:0] key_ec = ps2_key[8:0];
wire [8:0] key_sw = !status[23]        ? key_ec
                  : (key_ec == 9'h011) ? 9'h11F
                  : (key_ec == 9'h11F) ? 9'h011
                  : (key_ec == 9'h111) ? 9'h127
                  : (key_ec == 9'h127) ? 9'h111
                  :                      key_ec;
wire [10:0] ps2_key_sw = {ps2_key[10:9], key_sw};

////////////////////////   THE MACHINE   /////////////////////////

wire        ram_req, ram_we, ram_ack, ram_last;
wire [31:0] ram_addr;
wire [63:0] ram_wdata, ram_rdata;
wire  [7:0] ram_be;
wire  [3:0] ram_burst;
wire [191:0] ram_wdata3;    // a line write's words 1..3 (build 38)

wire        prom_req, prom_ack;
wire [31:0] prom_addr;
wire [63:0] prom_rdata;

wire        fbw_req, fbw_we, fbw_ack;
wire [31:0] fbw_addr;
wire [63:0] fbw_wdata, fbw_rdata;
wire  [7:0] fbw_be;

// Newport's display port, and the scanline cache that stands between it and
// DDR3. Newport does not wait for this read - there is no handshake on the
// display side of a VRAM - so something has to make the answer always be
// there. See rtl/mister/fb_linecache.sv.
wire        fbr_req, fbr_ack;
wire [31:0] fbr_addr;
wire [63:0] fbr_rdata;
// The second serial port: the auxiliary planes, and the rasteriser's mark
// that keeps its line cache's flag table honest.
wire        fba_req, fba_ack;
wire [31:0] fba_addr;
wire [63:0] fba_rdata;
wire        aux_mark;
wire [10:0] aux_mark_line;

// One burst port on the mux, two line caches behind fb_fetch_arb.
wire        lc_req, lc_taken, lc_valid;
wire [31:0] lc_addr;
wire  [7:0] lc_burst;
wire [63:0] lc_dout;
wire        lc_miss, la_miss;
wire        lr_req, lr_taken, lr_valid, la_req, la_taken, la_valid;
wire [31:0] lr_addr, la_addr;
wire  [7:0] lr_burst, la_burst;
wire [63:0] lr_dout, la_dout;
wire [31:0] la_skips;

wire        vid_ce_pix, vid_hsync, vid_vsync, vid_de;
wire  [7:0] vid_r, vid_g, vid_b;

wire        txda, txdb;

// SCSI debug beacon words out of the core (docs/28), to the writer below.
wire [63:0] scsi_bcn [7];
wire [63:0] scsi_stat [8];  // the disk-time counters (docs/design/scsi-block-cache.md; 5-6 ver 14, docs/design/scsi-sync-negotiation.md)
wire [63:0] hpc3_dma_bcn;   // HPC3 SCSI0 DMA channel state (docs/29)
wire [63:0] int_bcn [2];    // interrupt-delivery diagnostics (docs/29)
wire [63:0] vdma_bcn [4];   // VDMA / Newport pixel-DMA diagnostics (docs/design/newport-vdma.md)
wire [63:0] perf_bcn [13];  // CPU performance counters (docs/design/cpu-speed-tlb-icache.md; w9 build 37; w10 ver 13; w11 ver 16)
wire [63:0] audio_bcn [3];  // HAL2 and the PBUS DMA engine (docs/design/audio.md; ver 15)

sgi_indy #(.CPU_XCLK(1)) u_core
(
	.clk              (clk_sys),
	.clk_cpu          (clk_cpu),
	.ce               (1'b1),
	.reset            (reset),
	.sclk             (sclk),

	// The PROM's reset vector. KSEG1, uncached, as an R4000 starts.
	.boot_pc          (32'hBFC00000),
	.cpu_hold         (powered_off),
	.power_off        (power_off),
	.icache_en        (~cfg[11]),
	.dcache_en        (~cfg[11]),

	.mem_mb           (mem_mb),
	.dbg_raw_index    (cfg[28]),

	.audio_en         (~cfg[18]),
	.audio_l          (hal2_l),
	.audio_r          (hal2_r),

	.ex_rd            (ex_rd),
	.ex_wr            (ex_wr),
	.ex_idx           (ex_idx),
	.ex_seq           (ex_seq),
	.ex_wdata         (ex_wdata),
	.ex_rdata         (ex_rdata),
	.ex_done          (ex_done),
	.ex_inval         (ex_inval),

	.ram_req          (ram_req),
	.ram_we           (ram_we),
	.ram_addr         (ram_addr),
	.ram_wdata        (ram_wdata),
	.ram_be           (ram_be),
	.ram_burst        (ram_burst),
	.ram_wdata3       (ram_wdata3),
	.ram_rdata        (ram_rdata),
	.ram_ack          (ram_ack),
	.ram_last         (ram_last),

	.prom_req         (prom_req),
	.prom_addr        (prom_addr),
	.prom_rdata       (prom_rdata),
	.prom_ack         (prom_ack),

	// No GIO64 expansion card. The test device is a simulation fixture.
	.gio_req          (),
	.gio_we           (),
	.gio_addr         (),
	.gio_wdata        (),
	.gio_be           (),
	.gio_rdata        (64'h0),
	.gio_ack          (1'b0),
	.gio_present      (1'b0),

	// FITTING THE GRAPHICS BOARD MOVES THE CONSOLE OFF THE SERIAL PORT. ARCS
	// installs a DisplayController with ConsoleOut|Output and the PROM stops
	// printing to the SCC entirely, so "Display: Serial console" is not a
	// degraded mode - it is how you get a terminal.
	.gfx_present      (~cfg[10]),

	.fbw_req          (fbw_req),
	.fbw_we           (fbw_we),
	.fbw_addr         (fbw_addr),
	.fbw_wdata        (fbw_wdata),
	.fbw_be           (fbw_be),
	.fbw_rdata        (fbw_rdata),
	.fbw_ack          (fbw_ack),

	.fbr_req          (fbr_req),
	.fbr_addr         (fbr_addr),
	.fbr_rdata        (fbr_rdata),
	.fbr_ack          (fbr_ack),
	.fba_req          (fba_req),
	.fba_addr         (fba_addr),
	.fba_rdata        (fba_rdata),
	.fba_ack          (fba_ack),
	.aux_mark         (aux_mark),
	.aux_mark_line    (aux_mark_line),

	.vid_ce_pix       (vid_ce_pix),
	.vid_hsync        (vid_hsync),
	.vid_vsync        (vid_vsync),
	.vid_de           (vid_de),
	.vid_r            (vid_r),
	.vid_g            (vid_g),
	.vid_b            (vid_b),

	// SCC channel B is tty1, the SGI console, and it goes to the board's UART.
	// Channel A has nothing plugged into it, and an idle line is a mark.
	.rxda             (1'b1),
	.txda             (txda),
	.rxdb             (UART_RXD),
	.txdb             (txdb),
	.scc_int_n        (),

	.ps2_key          (ps2_key_sw),
	.ps2_mouse        (ps2_mouse),

	.mac_addr        (mac_addr),
	.host_rtc         (host_rtc),

	.scsi_img_mounted (scsi_img_mounted),
	.scsi_img_blocks  (img_size[40:9]),
	.scsi_sd_lba      (scsi_sd_lba),
	.scsi_sd_blk_cnt  (scsi_sd_blk_cnt),
	.scsi_sd_rd       (scsi_sd_rd),
	.scsi_sd_wr       (scsi_sd_wr),
	.scsi_sd_ack      (scsi_sd_ack),
	.scsi_sd_buff_addr(sd_buff_addr),
	.scsi_sd_buff_dout(sd_buff_dout),
	.scsi_sd_buff_din (scsi_sd_buff_din),
	.scsi_sd_buff_wr  (sd_buff_wr),
	// Bits 19-22 are rows only on a debug build's P9; on a release build
	// scripts/setopt.sh sets them.
	// status[19], setopt.sh lookahead=off: the WD33C93B's DATA IN look-ahead,
	// as an instrument (rtl/scsi/wd33c93.sv).
	.scsi_din_lookahead(~cfg[19]),
	// status[20], setopt.sh dinstrict=off: build 44's DATA IN capture timing,
	// for the A/B (docs/design/scsi-read-ready.md).
	.scsi_din_strict  (~cfg[20]),
	// status[21], setopt.sh ipf=off turns ram_arb's instruction prefetch
	// buffer off, for measuring it (build 46).
	.ipf_enable       (~cfg[21]),
	// status[22], setopt.sh dpf=off, the data buffer (build 47).
	.dpf_enable       (~cfg[22]),
	// status[27], setopt.sh l2=off: the second-level cache (build 56,
	// rtl/sgi/l2_cache.sv), for the A/B.
	.l2_enable        (~cfg[27]),

	.dbg_scsi_bcn     (scsi_bcn),
	.dbg_scsi_stat    (scsi_stat),
	.dbg_hpc3_dma     (hpc3_dma_bcn),
	.dbg_int_bcn      (int_bcn),
	.dbg_vdma_bcn     (vdma_bcn),
	.dbg_perf_bcn     (perf_bcn),
	.dbg_audio_bcn    (audio_bcn),

	// Debug taps: the console byte tap and the bus mirror. They exist for the
	// simulation harness and nothing on hardware reads them. (Do not start a
	// line comment with the word V-e-r-i-l-a-t-o-r - it is taken as a pragma
	// and the next word has to be one it knows.)
	.tx_valid         (),
	.tx_data          (),
	.tx_chan          (),
	.bus_req_o        (),
	.bus_we_o         (),
	.bus_addr_o       (),
	.bus_wdata_o      (),
	.bus_be_o         (),
	.bus_rdata_o      (),
	.bus_ack_o        (),
	.bus_unclaimed    (),
	.cpu_error        (),
	.irq_lines_o      (),
	.int2_state_o     ()
);

// ---- the UART bring-up probe ------------------------------------------
// Two 8N1 transmitters sending 0x55 forever at 9600 baud, one in each clock
// domain, because which of the two arrives is the whole question. 0x55 is one
// transition per bit time, so a rate that is merely wrong shows up as framing
// errors and a climbing rx count rather than as more silence - and silence is
// the thing that has to be told apart from silence here.
//
//   status[16:15] = 0   the SCC, as normal
//                 = 1   the pattern, timed from clk_sys
//                 = 2   the pattern, timed from sclk
//
// If 1 arrives and 2 does not, `sclk` is dead and the SCC was never at fault.
// If neither arrives, the fault is between this pin and /dev/ttyS1 and nothing
// inside the machine is worth looking at yet.
localparam int DBG_DIV_SYS = CLK_SYS_HZ / 9600;      // 50 MHz  -> 5208
localparam int DBG_DIV_SER = 3686400 / 9600;         // 3.6864 MHz -> 384

reg [12:0] dbg_div_a; reg [3:0] dbg_bit_a;
always @(posedge clk_sys) begin
	if (dbg_div_a >= 13'(DBG_DIV_SYS - 1)) begin
		dbg_div_a <= 13'd0;
		dbg_bit_a <= (dbg_bit_a == 4'd9) ? 4'd0 : dbg_bit_a + 4'd1;
	end else dbg_div_a <= dbg_div_a + 13'd1;
end

reg [8:0] dbg_div_b; reg [3:0] dbg_bit_b;
always @(posedge sclk) begin
	if (dbg_div_b >= 9'(DBG_DIV_SER - 1)) begin
		dbg_div_b <= 9'd0;
		dbg_bit_b <= (dbg_bit_b == 4'd9) ? 4'd0 : dbg_bit_b + 4'd1;
	end else dbg_div_b <= dbg_div_b + 9'd1;
end

// Bit 0 is the start bit, 9 is the stop bit, and 1..8 carry 0x55 least
// significant bit first - which is exactly the low bit of the counter.
function automatic logic dbg_serial(input logic [3:0] b);
	if (b == 4'd0)      dbg_serial = 1'b0;
	else if (b == 4'd9) dbg_serial = 1'b1;
	else                dbg_serial = b[0];
endfunction

assign UART_TXD = (cfg[16:15] == 2'd1) ? dbg_serial(dbg_bit_a)
                : (cfg[16:15] == 2'd2) ? dbg_serial(dbg_bit_b)
                :                           txdb;

////////////////////////////   MEMORY   //////////////////////////

assign DDRAM_CLK = clk_sys;

// The drawing planes: every line, every frame.
fb_linecache #(.TRACK_ZERO(1'b0)) u_linecache
(
	.clk       (clk_sys),
	.reset     (reset),

	.px_req    (fbr_req),
	.px_addr   (fbr_addr),
	.px_rdata  (fbr_rdata),
	.px_ack    (fbr_ack),
	.vs        (vid_vsync),
	.mark      (1'b0),
	.mark_line (11'd0),

	.fbr_req       (lr_req),
	.fbr_addr      (lr_addr),
	.fbr_burst     (lr_burst),
	.fbr_taken     (lr_taken),
	.fbr_dout      (lr_dout),
	.fbr_dout_valid(lr_valid),

	.miss      (lc_miss),
	.fetching (),
	.urgent   (lc_urgent),
	.dbg_skips (),
	.dbg_miss_mark (cfg[28])
);

// While it fetches a line the display needs both plane sets, and ddr3_mux
// lets it have more reads in flight (`fbr_deep`); either cache about to run
// dry puts the display ahead of main memory (`fbr_urgent`).
wire la_fetching, lc_urgent, la_urgent;

// The auxiliary planes: only the lines the rasteriser has put something
// visible on, which on a desktop is almost none of them (fb_linecache.sv,
// TRACK_ZERO). The rest are published as zeros without a fetch.
fb_linecache #(.TRACK_ZERO(1'b1), .REGION_BASE(32'h0080_0000)) u_auxcache
(
	.clk       (clk_sys),
	.reset     (reset),

	.px_req    (fba_req),
	.px_addr   (fba_addr),
	.px_rdata  (fba_rdata),
	.px_ack    (fba_ack),
	.vs        (vid_vsync),
	.mark      (aux_mark),
	.mark_line (aux_mark_line),

	.fbr_req       (la_req),
	.fbr_addr      (la_addr),
	.fbr_burst     (la_burst),
	.fbr_taken     (la_taken),
	.fbr_dout      (la_dout),
	.fbr_dout_valid(la_valid),

	.miss      (la_miss),
	.fetching (la_fetching),
	.urgent   (la_urgent),
	.dbg_skips (la_skips),
	.dbg_miss_mark (1'b0)
);

fb_fetch_arb u_fetch_arb
(
	.clk       (clk_sys),
	.reset     (reset),

	.a_req        (lr_req),
	.a_urgent     (lc_urgent),
	.a_addr       (lr_addr),
	.a_burst      (lr_burst),
	.a_taken      (lr_taken),
	.a_dout       (lr_dout),
	.a_dout_valid (lr_valid),

	.b_req        (la_req),
	.b_urgent     (la_urgent),
	.b_addr       (la_addr),
	.b_burst      (la_burst),
	.b_taken      (la_taken),
	.b_dout       (la_dout),
	.b_dout_valid (la_valid),

	.fbr_req       (lc_req),
	.fbr_addr      (lc_addr),
	.fbr_burst     (lc_burst),
	.fbr_taken     (lc_taken),
	.fbr_dout      (lc_dout),
	.fbr_dout_valid(lc_valid)
);

// What the DDR3 port is doing, for the performance counters below (docs/design/cpu-speed-tlb-icache.md).
wire [5:0] mx_busy, mx_pend;
wire       mx_take, mx_take_rd, mx_gap, mx_cmdwait;
wire [63:0] mx_rdlat [3];   // a RAM read's latency, split (build 37)
wire [2:0] mx_take_m;

ddr3_mux u_mem
(
	.clk       (clk_sys),
	.reset     (~pll_locked),

	.fbr_req       (lc_req),
	.fbr_addr      (lc_addr),
	.fbr_burst     (lc_burst),
	.fbr_taken     (lc_taken),
	.fbr_dout      (lc_dout),
	.fbr_dout_valid(lc_valid),
	.fbr_deep      (la_fetching),
	.fbr_urgent    (lc_urgent | la_urgent),

	.dl_req    (dl_req),
	.dl_addr   (dl_addr),
	.dl_wdata  (dl_word),
	.dl_be     (8'hFF),
	.dl_ack    (dl_ack),

	.ram_req   (ram_req),
	.ram_we    (ram_we),
	.ram_addr  (ram_addr),
	.ram_wdata (ram_wdata),
	.ram_be    (ram_be),
	.ram_burst (ram_burst),
	.ram_wdata3(ram_wdata3),
	.ram_rdata (ram_rdata),
	.ram_ack   (ram_ack),
	.ram_last  (ram_last),

	.prom_req  (prom_req),
	.prom_addr (prom_addr),
	.prom_rdata(prom_rdata),
	.prom_ack  (prom_ack),

	.fbw_req   (fbw_req),
	.fbw_we    (fbw_we),
	.fbw_addr  (fbw_addr),
	.fbw_wdata (fbw_wdata),
	.fbw_be    (fbw_be),
	.fbw_rdata (fbw_rdata),
	.fbw_ack   (fbw_ack),

	.bcn_req   (bcn_req),
	.bcn_addr  (bcn_addr),
	.bcn_wdata (bcn_wdata),

	.dbg_busy    (mx_busy),
	.dbg_pend    (mx_pend),
	.dbg_take    (mx_take),
	.dbg_take_m  (mx_take_m),
	.dbg_take_rd (mx_take_rd),
	.dbg_gap     (mx_gap),
	.dbg_cmdwait (mx_cmdwait),
	.dbg_rdlat   (mx_rdlat),

	.DDRAM_BUSY      (DDRAM_BUSY),
	.DDRAM_BURSTCNT  (DDRAM_BURSTCNT),
	.DDRAM_ADDR      (DDRAM_ADDR),
	.DDRAM_DOUT      (DDRAM_DOUT),
	.DDRAM_DOUT_READY(DDRAM_DOUT_READY),
	.DDRAM_RD        (DDRAM_RD),
	.DDRAM_DIN       (DDRAM_DIN),
	.DDRAM_BE        (DDRAM_BE),
	.DDRAM_WE        (DDRAM_WE)
);

// ---- SCSI debug beacon writer (docs/28, docs/29) ---------------------------
// Streams nine 64-bit SCSI status words into the otherwise-unused DDR3
// window at byte offset 0x05800000 (ARM physical 0x35800000), one word every
// 64 cycles, so tools/misterdeploy/ddr3_peek.py can watch the SCSI subsystem
// live while the guest is wedged. Lowest-priority master in ddr3_mux, so
// observation cannot perturb the guest. Word 0 is {BEC0, version, 00,
// heartbeat}; words 1..7 are sgi_scsi's dbg_bcn[0..6] (bus/HPS, wd33c93,
// target 1 A/B, target 6 A/B, target 1 sticky); word 8 is the HPC3 SCSI0 DMA
// channel state; words 9-10 are the interrupt-delivery diagnostics (docs/29).
// Runs on pll_locked alone - a guest reset must not stop the reporting.
// Build 12 (ver=6) added words 11-13: the MC VDMA engine, its descriptor
// addresses, and REX3's beat counters. Build 14 (ver=7) adds word 14: the
// display-interpretation word - DID and mode entry in use (docs/design/newport-vdma.md). ver=8
// adds word 15: the two display line caches - drawing-plane misses, auxiliary
// misses, and lines the auxiliary cache published as zeros without a fetch
// (docs/design/scsi-fit-and-framebuffer-layout.md) - which is how the PIX_DIV=1 bandwidth budget is checked live.
// ver=9 (build 26) adds words 16-20: the SCSI disk-time counters - HPS
// transactions by direction, HPS-busy and target-wait time, the block
// cache's hits/misses/writes, bytes across the bus in DATA phases and bus
// busy time, and DATA-phase time (docs/design/scsi-block-cache.md). bcnread.py --stats turns two
// readings into the boot's disk seconds.
// ver=10 (docs/design/cpu-speed-tlb-icache.md) adds words 21-34, the performance counters: 21-28 the
// CPU's (sgi_indy.sv - instructions, stall clocks by stage, TLB walks, cache
// fills and the clocks they spent on the bus), 29-34 the DDR3 port's (below -
// clocks each master held the port, clocks the CPU and the rasteriser waited
// for it, transactions, the bridge's latency to a read's first word).
// bcnread.py --perf turns two readings into a workload's breakdown.
// ver=11 adds word 35: instruction cache fills requested after an instruction
// TLB walk, and fill requests the cache answered from a line it already held.
// ver=12 (build 37) adds words 36-39: a main-memory read's latency split into
// the bridge's and the queue's (ddr3_mux dbg_rdlat - clocks from take to first
// word, words owed ahead at take, gaps inside a burst, and the bridge alone on
// reads taken with nothing owed), and the clocks a CPU access waited behind a
// DMA transaction with the DMA transaction count (sgi_indy w9).
// ver=13 (build 39) adds word 40: {the CPU's register 31 at retirement, the
// PC last retired} (sgi_indy perf w10). prof.py samples it beside word 10, and
// a sample in a leaf routine - us_delay, bcopy - names its caller (docs/design/scsi-sync-negotiation.md).
// ver=14 (build 40) adds words 41-42: DATA-phase clocks split by whose turn it
// is - {DATA IN waiting on the initiator /64, DATA IN waiting on the target /64}
// and the same for DATA OUT (sgi_scsi dbg_stat 5-6, docs/design/scsi-sync-negotiation.md).
// ver=15 (audio) adds words 43-45: HAL2's {codec A frames played, DMA ops},
// {underruns, overruns, peak |sample|, last left sample}, and the PBUS DMA
// engine's {running channels, interrupts, descriptors fetched, words moved}
// (rtl/sgi/hal2.sv, rtl/sgi/sgi_hpc3.sv; bcnread.py --audio).
// Word 46 (ver 15 too): the WD33C93B's DATA IN capture guard - {clocks
// captures waited for the target's buffers, captures made while they were not
// ready, captures forced after the wait's limit} (wd33c93.sv dbg_din).
// Word 47 (ver 16, build 46): {instruction fills answered from ram_arb's
// prefetch buffer, fills that fetched the two lines after their own}.
// Word 48 (ver 17, build 47): {data fills answered from ram_arb's data buffer,
// data fills that fetched two lines on a stream}.
localparam int BCN_WORDS = 49;

// ---- DDR3 port performance counters (docs/design/cpu-speed-tlb-icache.md) ------------------------------
// WHO HAS THE ONE PORT, AND WHO IS WAITING FOR IT. Everything the machine
// stores goes through ddr3_mux: the display's line fetches, the CPU's cache
// fills and uncached accesses together with the SCSI and MC DMA engines (the
// RAM master), and the rasteriser's one-pixel transactions. The mux is
// pipelined, so "outstanding" clocks of different masters overlap; "waiting"
// is a request latched and not yet presented to the bridge. "/64" counters
// are 38 bits reporting the top 32.
//   w29 {clocks the display had a transaction outstanding /64, clocks RAM did /64}
//   w30 {clocks the rasteriser did /64,              clocks anyone else did /64}
//   w31 {clocks a RAM request waited unpresented /64, a rasteriser request /64}
//   w32 {RAM transactions taken,                      rasteriser transactions taken}
//   w33 {clocks reads were owed and no word came /64, reads taken}
//   w34 {clocks a command waited on DDRAM_BUSY /64,   display bursts taken}
localparam int MX_FBR = 0, MX_RAM = 2, MX_FBW = 4;
reg [37:0] mx_c_fbr, mx_c_ram, mx_c_fbw, mx_c_oth, mx_q_ram, mx_q_fbw, mx_c_lat, mx_c_bsy;
reg [31:0] mx_n_ram, mx_n_fbw, mx_n_rd, mx_n_fbr;
always @(posedge clk_sys) begin
	if (~pll_locked) begin
		mx_c_fbr <= 38'd0; mx_c_ram <= 38'd0; mx_c_fbw <= 38'd0; mx_c_oth <= 38'd0;
		mx_q_ram <= 38'd0; mx_q_fbw <= 38'd0; mx_c_lat <= 38'd0; mx_c_bsy <= 38'd0;
		mx_n_ram <= 32'd0; mx_n_fbw <= 32'd0; mx_n_rd  <= 32'd0; mx_n_fbr <= 32'd0;
	end else begin
		if (mx_busy[MX_FBR]) mx_c_fbr <= mx_c_fbr + 38'd1;
		if (mx_busy[MX_RAM]) mx_c_ram <= mx_c_ram + 38'd1;
		if (mx_busy[MX_FBW]) mx_c_fbw <= mx_c_fbw + 38'd1;
		if (mx_busy[1] | mx_busy[3] | mx_busy[5]) mx_c_oth <= mx_c_oth + 38'd1;
		if (mx_pend[MX_RAM]) mx_q_ram <= mx_q_ram + 38'd1;
		if (mx_pend[MX_FBW]) mx_q_fbw <= mx_q_fbw + 38'd1;
		if (mx_gap)          mx_c_lat <= mx_c_lat + 38'd1;
		if (mx_cmdwait)      mx_c_bsy <= mx_c_bsy + 38'd1;
		if (mx_take) begin
			if      (mx_take_m == 3'(MX_RAM)) mx_n_ram <= mx_n_ram + 32'd1;
			else if (mx_take_m == 3'(MX_FBW)) mx_n_fbw <= mx_n_fbw + 32'd1;
			else if (mx_take_m == 3'(MX_FBR)) mx_n_fbr <= mx_n_fbr + 32'd1;
			if (mx_take_rd)                   mx_n_rd  <= mx_n_rd  + 32'd1;
		end
	end
end

reg [15:0] lc_miss_cnt, la_miss_cnt;
always @(posedge clk_sys) begin
	if (~pll_locked) begin
		lc_miss_cnt <= 16'd0;
		la_miss_cnt <= 16'd0;
	end else begin
		if (lc_miss) lc_miss_cnt <= lc_miss_cnt + 16'd1;
		if (la_miss) la_miss_cnt <= la_miss_cnt + 16'd1;
	end
end
reg  [5:0]  bcn_div;
reg  [5:0]  bcn_idx;
reg  [31:0] bcn_beat;
reg         bcn_req;
reg  [31:0] bcn_addr;
reg  [63:0] bcn_wdata;

// THE CPU'S WORDS ARE PICKED IN THE CPU'S CLOCK. int_bcn[1] and perf_bcn
// 0-8 and 10 are registers on clk_cpu (sgi_indy CPU_XCLK), and the tightest
// clk_cpu -> clk_sys edge pair is 5 ns: enough for one register-to-register
// hop, not for the 49-way mux below (the first fit missed by 0.32 ns). So
// the CPU-side mux runs on clk_cpu off a copy of bcn_idx, and bcn_src takes
// its result through one clk_sys register. bcn_idx moves once per 64 clocks
// (bcn_div), so the copy has long settled when its word is written.
reg  [5:0]  bcn_idx_c;
reg  [63:0] bcn_cpu_c, bcn_cpu_s;
always @(posedge clk_cpu) begin
	bcn_idx_c <= bcn_idx;
	case (bcn_idx_c)
		6'd10:   bcn_cpu_c <= int_bcn[1];
		6'd21:   bcn_cpu_c <= perf_bcn[0];
		6'd22:   bcn_cpu_c <= perf_bcn[1];
		6'd23:   bcn_cpu_c <= perf_bcn[2];
		6'd24:   bcn_cpu_c <= perf_bcn[3];
		6'd25:   bcn_cpu_c <= perf_bcn[4];
		6'd26:   bcn_cpu_c <= perf_bcn[5];
		6'd27:   bcn_cpu_c <= perf_bcn[6];
		6'd28:   bcn_cpu_c <= perf_bcn[7];
		6'd35:   bcn_cpu_c <= perf_bcn[8];
		6'd40:   bcn_cpu_c <= perf_bcn[10];
		default: bcn_cpu_c <= 64'h0;
	endcase
end
always @(posedge clk_sys) bcn_cpu_s <= bcn_cpu_c;

wire [63:0] bcn_src [BCN_WORDS];
assign bcn_src[0] = { 16'hBEC0, 8'h11, 8'h00, bcn_beat };
assign bcn_src[1] = scsi_bcn[0];
assign bcn_src[2] = scsi_bcn[1];
assign bcn_src[3] = scsi_bcn[2];
assign bcn_src[4] = scsi_bcn[3];
assign bcn_src[5] = scsi_bcn[4];
assign bcn_src[6] = scsi_bcn[5];
assign bcn_src[7] = scsi_bcn[6];
assign bcn_src[8] = hpc3_dma_bcn;
assign bcn_src[9] = int_bcn[0];
assign bcn_src[10] = bcn_cpu_s;   // int_bcn[1], see bcn_cpu_c
assign bcn_src[11] = vdma_bcn[0];
assign bcn_src[12] = vdma_bcn[1];
assign bcn_src[13] = vdma_bcn[2];
assign bcn_src[14] = vdma_bcn[3];
assign bcn_src[15] = { lc_miss_cnt, la_miss_cnt, la_skips };
assign bcn_src[16] = scsi_stat[0];
assign bcn_src[17] = scsi_stat[1];
assign bcn_src[18] = scsi_stat[2];
assign bcn_src[19] = scsi_stat[3];
assign bcn_src[20] = scsi_stat[4];
assign bcn_src[21] = bcn_cpu_s;   // perf_bcn[0]
assign bcn_src[22] = bcn_cpu_s;   // perf_bcn[1]
assign bcn_src[23] = bcn_cpu_s;   // perf_bcn[2]
assign bcn_src[24] = bcn_cpu_s;   // perf_bcn[3]
assign bcn_src[25] = bcn_cpu_s;   // perf_bcn[4]
assign bcn_src[26] = bcn_cpu_s;   // perf_bcn[5]
assign bcn_src[27] = bcn_cpu_s;   // perf_bcn[6]
assign bcn_src[28] = bcn_cpu_s;   // perf_bcn[7]
assign bcn_src[29] = { mx_c_fbr[37:6], mx_c_ram[37:6] };
assign bcn_src[30] = { mx_c_fbw[37:6], mx_c_oth[37:6] };
assign bcn_src[31] = { mx_q_ram[37:6], mx_q_fbw[37:6] };
assign bcn_src[32] = { mx_n_ram,       mx_n_fbw };
assign bcn_src[33] = { mx_c_lat[37:6], mx_n_rd };
assign bcn_src[34] = { mx_c_bsy[37:6], mx_n_fbr };
assign bcn_src[35] = bcn_cpu_s;   // perf_bcn[8]
assign bcn_src[36] = mx_rdlat[0];
assign bcn_src[37] = mx_rdlat[1];
assign bcn_src[38] = mx_rdlat[2];
assign bcn_src[39] = perf_bcn[9];
assign bcn_src[40] = bcn_cpu_s;   // perf_bcn[10]
assign bcn_src[41] = scsi_stat[5];
assign bcn_src[42] = scsi_stat[6];
assign bcn_src[43] = audio_bcn[0];
assign bcn_src[44] = audio_bcn[1];
assign bcn_src[45] = audio_bcn[2];
assign bcn_src[46] = scsi_stat[7];
assign bcn_src[47] = perf_bcn[11];
assign bcn_src[48] = perf_bcn[12];

always @(posedge clk_sys) begin
	if (~pll_locked) begin
		bcn_div   <= 6'd0;
		bcn_idx   <= 6'd0;
		bcn_beat  <= 32'd0;
		bcn_req   <= 1'b0;
		bcn_addr  <= 32'h0;
		bcn_wdata <= 64'h0;
	end else begin
		bcn_req <= 1'b0;
		bcn_div <= bcn_div + 6'd1;
		if (bcn_div == 6'd63) begin
			bcn_req   <= 1'b1;
			bcn_addr  <= 32'h0580_0000 + {23'd0, bcn_idx, 3'b000};
			bcn_wdata <= bcn_src[bcn_idx];
			if (bcn_idx == 6'(BCN_WORDS-1)) begin
				bcn_idx  <= 6'd0;
				bcn_beat <= bcn_beat + 32'd1;
			end else begin
				bcn_idx  <= bcn_idx + 6'd1;
			end
		end
	end
end

/////////////////////////////   VIDEO   //////////////////////////

// Straight out of VC2's timing generator. There is no scandoubler and no line
// doubler: the raster is already 1318 x 1065 progressive, which is more than
// MiSTer's scaler needs to work with, and what it is short of is not lines but
// FRAME RATE. See the header, and docs/reference/mister-integration.md.
assign CLK_VIDEO = clk_sys;
assign CE_PIXEL  = vid_ce_pix;

// INTEGER SCALING is the framework's video_freak: it measures the visible
// window (1280 x 1024) from VGA_DE and turns the aspect ratio into an output
// size. 1024 lines go into 1080 once, so V-Integer at 1080p is the desktop
// pixel for pixel, centred, and 2160p gives exactly 2x. No crop: VGA_DE is
// vid_de unchanged.
video_freak video_freak
(
	.CLK_VIDEO, .CE_PIXEL, .VGA_VS, .HDMI_WIDTH, .HDMI_HEIGHT, .VGA_DE, .VIDEO_ARX, .VIDEO_ARY,
	.VGA_DE_IN(vid_de),
	.ARX((!ar) ? 12'd5 : 12'(ar - 1'd1)), .ARY((!ar) ? 12'd4 : 12'd0),
	.CROP_SIZE(12'd0), .CROP_OFF(5'd0), .SCALE({1'b0, status[124:123]})
);
assign VGA_HS = vid_hsync;
assign VGA_VS = vid_vsync;
// Dark purple while powered_off is set - which, on hardware, has never been
// observed (see the power-off note above): the PROM's dialog is what shows.
assign VGA_R  = powered_off ? 8'h38 : vid_r;
assign VGA_G  = powered_off ? 8'h00 : vid_g;
assign VGA_B  = powered_off ? 8'h58 : vid_b;

// The disk light follows the SCSI block interface, which is the only thing in
// this machine that touches the SD card while it runs.
assign LED_DISK  = |sd_rd | |sd_wr;
assign LED_POWER = 0;
assign LED_USER  = prom_download;

endmodule
