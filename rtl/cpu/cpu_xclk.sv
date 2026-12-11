//============================================================================
//  cpu_xclk - the CPU's mem_* / fill_* port across from its own clock to the
//  bus clock.
//
//  The CPU (r4300_wrap, every process in it) runs on clk_cpu = 66.667 MHz;
//  r4300_bus and everything behind it on clk = 50 MHz. Both come out of one
//  PLL with a 400 MHz VCO (/6 and /8), so they are SYNCHRONOUS: four CPU
//  clocks are exactly three bus clocks, the edges line up every 60 ns, and
//  Quartus times every path between the two domains. Nothing here is a
//  synchroniser; it is ordinary register-to-register logic whose tightest
//  relationship is 5 ns (a bus edge 5 ns after a CPU edge, or the reverse),
//  which is why every crossing is a plain register on each side with no
//  logic in between.
//
//  The CPU keeps its single-clock contract with r4300_bus unchanged. Inside
//  cpu.vhd clk1x, clk93 and clk2x are all clk_cpu, so every one-clock
//  handshake it relies on (writefifo_rd_1x, mem_done_1, the caches' fill
//  windows) still sees one clock.
//
//  REQUEST (CPU -> bus). mem_request is a one-clock pulse, and the payload
//  registers beside it hold still from that edge until the CPU's next
//  request, which cannot come before this one's mem_done. The pulse flips
//  req_tog; the bus side samples req_tog and the payload together on its
//  own edge and turns the change into a one-bus-clock mem_request. A pulse
//  shorter than a bus clock cannot be lost: it is a level here.
//
//  RESPONSE (bus -> CPU). Each bus clock's mem_done / mem_dataRead /
//  fill_grant / fill_data / fill_data_ready is registered on the bus side
//  beside a toggle (rsp_ph) that flips every bus clock. The CPU side samples
//  all of it every CPU clock. A bus clock lasts 20 ns and a CPU clock 15, so
//  each bus clock is seen once or twice; the toggle says which sample is the
//  first, and only that one is replayed. The CPU therefore sees exactly the
//  bus's sequence of events, in order, each for exactly one of its clocks,
//  with one idle CPU clock inserted in every four. Gaps only ever stretch:
//  "the last beat is written before mem_done is seen" (r4300_bus.sv, CACHE
//  LINE FILLS) and every other at-least-N-clocks ordering survive, and both
//  caches' fill logic counts fill_data_ready rather than assuming beats on
//  consecutive clocks.
//
//  fill_data / fill_data_ready are combinational in r4300_bus (bus_rdata /
//  bus_ack, build 38), so the bus-side register is needed for timing on them
//  anyway; mem_done, mem_dataRead and fill_grant go through it too so that
//  all five keep the relative timing r4300_bus gives them. With r4300_bus's
//  XCLK = 1 mem_done and mem_dataRead are combinational too, and the
//  register here is their only one (r4300_bus.sv, BEHIND THE CLOCK
//  CROSSING).
//============================================================================

module cpu_xclk
(
    input  logic         clk,          // bus, 50 MHz
    input  logic         clk_cpu,      // CPU, 66.667 MHz, same PLL

    // CPU side (clk_cpu)
    input  logic         c_request,
    input  logic         c_rnw,
    input  logic [31:0]  c_address,
    input  logic         c_req64,
    input  logic  [2:0]  c_size,
    input  logic  [7:0]  c_writeMask,
    input  logic [63:0]  c_dataWrite,
    input  logic [191:0] c_dataWrite3,
    output logic [63:0]  c_dataRead,
    output logic         c_done,
    output logic         c_fill_grant,
    output logic [63:0]  c_fill_data,
    output logic         c_fill_data_ready,

    // Bus side (clk)
    output logic         b_request,
    output logic         b_rnw,
    output logic [31:0]  b_address,
    output logic         b_req64,
    output logic  [2:0]  b_size,
    output logic  [7:0]  b_writeMask,
    output logic [63:0]  b_dataWrite,
    output logic [191:0] b_dataWrite3,
    input  logic [63:0]  b_dataRead,
    input  logic         b_done,
    input  logic         b_fill_grant,
    input  logic [63:0]  b_fill_data,
    input  logic         b_fill_data_ready
);

    //------------------------------------------------------------------
    // Request
    //------------------------------------------------------------------
    // No reset on the toggles: each side only ever compares the other's
    // copy with its own, and both power up 0.
    logic req_tog   = 1'b0;   // clk_cpu
    logic req_tog_s = 1'b0;   // clk
    logic req_seen  = 1'b0;   // clk

    always_ff @(posedge clk_cpu)
        if (c_request) req_tog <= ~req_tog;

    always_ff @(posedge clk) begin
        req_tog_s    <= req_tog;
        req_seen     <= req_tog_s;
        // Sampled on the same edge as the toggle. The payload was launched
        // on or before the edge that flipped it, so a sample that sees the
        // new toggle sees the new payload.
        b_rnw        <= c_rnw;
        b_address    <= c_address;
        b_req64      <= c_req64;
        b_size       <= c_size;
        b_writeMask  <= c_writeMask;
        b_dataWrite  <= c_dataWrite;
        b_dataWrite3 <= c_dataWrite3;
    end

    assign b_request = req_tog_s ^ req_seen;

    //------------------------------------------------------------------
    // Response
    //------------------------------------------------------------------
    logic        rsp_ph = 1'b0;          // clk: flips every bus clock
    logic        done_s, grant_s, ready_s;
    logic [63:0] rdata_s, fdata_s;

    always_ff @(posedge clk) begin
        rsp_ph  <= ~rsp_ph;
        done_s  <= b_done;
        grant_s <= b_fill_grant;
        ready_s <= b_fill_data_ready;
        // Held from one completion to the next: with r4300_bus's XCLK = 1
        // b_dataRead is valid only in the clock of b_done, and this is the
        // register that used to hold it there.
        if (b_done) rdata_s <= b_dataRead;
        fdata_s <= b_fill_data;
    end

    logic        rsp_ph_c = 1'b0;        // clk_cpu: the sample
    logic        rsp_ph_q = 1'b0;        // clk_cpu: the sample before
    logic        done_c, grant_c, ready_c;

    always_ff @(posedge clk_cpu) begin
        rsp_ph_c    <= rsp_ph;
        rsp_ph_q    <= rsp_ph_c;
        done_c      <= done_s;
        grant_c     <= grant_s;
        ready_c     <= ready_s;
        c_dataRead  <= rdata_s;
        c_fill_data <= fdata_s;
    end

    wire rsp_new = rsp_ph_c ^ rsp_ph_q;  // first CPU clock of a bus clock

    // With r4300_bus's XCLK = 1 mem_done comes in the bus clock of a fill's
    // last beat, so both would reach the CPU in one CPU clock. The data cache
    // cannot take that: it reads the line (and merges a store into it) on
    // port B in the clock it sees ram_done, and cpu.vhd's register in front
    // of ram_done is then on the very edge that writes the last beat on port
    // A - the read-during-write r4300_bus.sv's CACHE LINE FILLS rule 3 is
    // about (seen in the sim as a jump table read stale out of a fresh line).
    // So mem_done for a DATA line fill that arrives with its last beat is
    // held one CPU clock; the instruction cache's fill_done is registered and
    // needs no gap, and a single access has no beats. c_size/c_rnw are the
    // CPU's own payload, held for the whole transaction.
    wire  dline     = c_rnw && (c_size == 3'b100 || c_size == 3'b010);
    wire  done_now  = rsp_new & done_c;
    wire  done_hold = done_now & ready_c & dline;
    logic done_late = 1'b0;
    always_ff @(posedge clk_cpu) done_late <= done_hold;

    assign c_done            = (done_now & ~done_hold) | done_late;
    assign c_fill_grant      = rsp_new & grant_c;
    assign c_fill_data_ready = rsp_new & ready_c;

endmodule
