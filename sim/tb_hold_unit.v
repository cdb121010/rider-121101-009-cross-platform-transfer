// tb_hold_unit.v
//
// Focused unit checks for the bounded storage primitives in rtl/hold_table.v:
//   - hold_table allocation / lookup / removal / occupancy, and the exact
//     simultaneous alloc+remove count update (the collision the engine can
//     present under rewritten interleaved event order);
//   - dedup_tbl add / primary+secondary lookup / disposition update / count.
//
// Self-checking; prints "HOLD_UNIT RESULT PASS" and exits 0 on success.
`timescale 1ns/1ps

`define UCHECK(cond, msg) \
    if (!(cond)) begin $display("UNIT CHECK FAIL: %0s", msg); fails = fails + 1; end \
    else $display("UNIT CHECK OK: %0s", msg);

module tb_hold_unit;
    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst_n = 1'b0;
    integer fails = 0;
    integer i;

    // ---- hold_table (small depth for direct observation) ----
    reg         h_alloc_en = 1'b0;
    reg [15:0]  h_alloc_ev = 16'd0, h_alloc_xid = 16'd0;
    reg [31:0]  h_alloc_t = 32'd0;
    wire        h_alloc_ok;
    wire [2:0]  h_alloc_idx;
    reg [15:0]  h_lk_ev = 16'd0;
    wire        h_lk_found;
    wire [2:0]  h_lk_idx;
    wire [15:0] h_lk_xid;
    wire [31:0] h_lk_t;
    reg         h_rm_en = 1'b0;
    reg [2:0]   h_rm_idx = 3'd0;
    reg [2:0]   h_peek_idx = 3'd0;
    wire        h_peek_valid;
    wire [15:0] h_peek_ev, h_peek_xid;
    wire [31:0] h_peek_t;
    wire [3:0]  h_count;
    wire        h_full;

    hold_table #(.DEPTH(8), .AW(3)) u_h (
        .clk(clk), .rst_n(rst_n),
        .alloc_en(h_alloc_en), .alloc_ev(h_alloc_ev), .alloc_xid(h_alloc_xid),
        .alloc_t(h_alloc_t), .alloc_ok(h_alloc_ok), .alloc_idx(h_alloc_idx),
        .lk_ev(h_lk_ev), .lk_found(h_lk_found), .lk_idx(h_lk_idx),
        .lk_xid(h_lk_xid), .lk_t(h_lk_t),
        .rm_en(h_rm_en), .rm_idx(h_rm_idx),
        .peek_idx(h_peek_idx), .peek_valid(h_peek_valid),
        .peek_ev(h_peek_ev), .peek_xid(h_peek_xid), .peek_t(h_peek_t),
        .count(h_count), .full(h_full));

    // ---- dedup_tbl ----
    reg [15:0]  d_lk_id = 16'd0;
    wire        d_lk_found;
    wire [2:0]  d_lk_idx;
    wire        d_lk_done;
    wire [1:0]  d_lk_owner;
    reg [15:0]  d_lk2_id = 16'd0;
    wire        d_lk2_found;
    wire [2:0]  d_lk2_idx;
    reg         d_add_en = 1'b0;
    reg [15:0]  d_add_id = 16'd0;
    reg         d_add_done = 1'b0;
    reg [1:0]   d_add_owner = 2'd0;
    wire        d_add_ok;
    wire [2:0]  d_add_idx;
    reg         d_upd_en = 1'b0;
    reg [2:0]   d_upd_idx = 3'd0;
    reg         d_upd_done = 1'b0;
    reg [1:0]   d_upd_owner = 2'd0;
    wire [3:0]  d_count;

    dedup_tbl #(.DEPTH(8), .AW(3)) u_d (
        .clk(clk), .rst_n(rst_n),
        .lk_id(d_lk_id), .lk_found(d_lk_found), .lk_idx(d_lk_idx),
        .lk_done(d_lk_done), .lk_owner(d_lk_owner),
        .lk2_id(d_lk2_id), .lk2_found(d_lk2_found), .lk2_idx(d_lk2_idx),
        .add_en(d_add_en), .add_id(d_add_id), .add_done(d_add_done),
        .add_owner(d_add_owner), .add_ok(d_add_ok), .add_idx(d_add_idx),
        .upd_en(d_upd_en), .upd_idx(d_upd_idx), .upd_done(d_upd_done),
        .upd_owner(d_upd_owner), .count(d_count));

    task h_alloc;
        input [15:0] ev; input [15:0] x; input [31:0] t;
        begin
            @(negedge clk);
            h_alloc_ev = ev; h_alloc_xid = x; h_alloc_t = t; h_alloc_en = 1'b1;
            @(negedge clk);
            h_alloc_en = 1'b0;
        end
    endtask

    initial begin
        repeat(4) @(posedge clk);
        rst_n = 1'b1;
        repeat(2) @(posedge clk);

        // --- hold: three allocations ---
        h_alloc(16'd101, 16'h0109, 32'd1000);
        h_alloc(16'd102, 16'h0109, 32'd1100);
        h_alloc(16'd103, 16'h020A, 32'd2000);
        repeat(2) @(posedge clk);
        `UCHECK(h_count === 4'd3, "hold count==3 after three allocs")
        `UCHECK(u_h.vld[0] && u_h.vld[1] && u_h.vld[2], "hold slots 0..2 valid")

        h_lk_ev = 16'd102;
        #1;
        `UCHECK(h_lk_found === 1'b1 && h_lk_idx === 3'd1, "hold lookup ev102 -> slot1")
        `UCHECK(h_lk_xid === 16'h0109 && h_lk_t === 32'd1100, "hold lookup record fields")

        h_peek_idx = 3'd2;
        #1;
        `UCHECK(h_peek_valid === 1'b1 && h_peek_ev === 16'd103, "hold peek slot2")

        // --- simultaneous alloc (new ev 104 -> free slot 3) + remove slot0 ---
        @(negedge clk);
        h_alloc_en = 1'b1; h_alloc_ev = 16'd104; h_alloc_xid = 16'h0303; h_alloc_t = 32'd3000;
        h_rm_en = 1'b1; h_rm_idx = 3'd0;
        @(posedge clk);
        #1;
        h_alloc_en = 1'b0; h_rm_en = 1'b0;
        `UCHECK(h_count === 4'd3, "concurrent alloc+remove keeps count 3 (net zero)")
        `UCHECK(u_h.vld[0] === 1'b0, "concurrent remove cleared slot0")
        `UCHECK(u_h.vld[1] === 1'b1 && u_h.vld[2] === 1'b1, "slots1/2 survive")
        `UCHECK(u_h.vld[3] === 1'b1 && u_h.ev_m[3] === 16'd104, "concurrent alloc landed slot3")

        // --- another concurrent pair: remove slot1, alloc ev105 ---
        // The allocator reuses the first free slot (slot0 was freed above).
        begin : pair2
            reg [2:0] exp_slot2;
            @(negedge clk);
            h_alloc_en = 1'b1; h_alloc_ev = 16'd105; h_alloc_xid = 16'h0404; h_alloc_t = 32'd4000;
            h_rm_en = 1'b1; h_rm_idx = 3'd1;
            #1;
            exp_slot2 = h_alloc_idx; // combinational first-free under pre-edge state
            @(posedge clk);
            #1;
            h_alloc_en = 1'b0; h_rm_en = 1'b0;
            `UCHECK(h_count === 4'd3, "second concurrent pair keeps count 3")
            `UCHECK(u_h.vld[1] === 1'b0, "second pair removed slot1")
            `UCHECK(u_h.vld[exp_slot2] === 1'b1 && u_h.ev_m[exp_slot2] === 16'd105,
                   "second pair alloc landed in reused free slot")
        end

        // --- drain every slot (removing an invalid slot is a harmless no-op) ---
        for (i = 0; i < 8; i = i + 1) begin
            @(negedge clk); h_rm_en = 1'b1; h_rm_idx = i[2:0];
            @(negedge clk); h_rm_en = 1'b0;
        end
        repeat(2) @(posedge clk);
        `UCHECK(h_count === 4'd0, "hold drained to zero")
        h_lk_ev = 16'd104; #1;
        `UCHECK(h_lk_found === 1'b0, "lookup after removal misses")

        // --- dedup: add provisional, secondary lookup, finalize update ---
        @(negedge clk);
        d_add_en = 1'b1; d_add_id = 16'd777; d_add_done = 1'b0; d_add_owner = 2'd2;
        @(negedge clk); d_add_en = 1'b0;
        repeat(1) @(posedge clk);
        `UCHECK(d_count === 4'd1, "dedup count==1 after add")
        d_lk_id = 16'd777; #1;
        `UCHECK(d_lk_found === 1'b1 && d_lk_done === 1'b0 && d_lk_owner === 2'd2,
               "dedup primary lookup provisional PEND")
        d_lk2_id = 16'd777; #1;
        `UCHECK(d_lk2_found === 1'b1 && d_lk2_idx === d_lk_idx, "dedup secondary lookup index")
        @(negedge clk);
        d_upd_en = 1'b1; d_upd_idx = d_lk2_idx; d_upd_done = 1'b1; d_upd_owner = 2'd1;
        @(negedge clk); d_upd_en = 1'b0;
        repeat(1) @(posedge clk);
        d_lk_id = 16'd777; #1;
        `UCHECK(d_lk_done === 1'b1 && d_lk_owner === 2'd1, "dedup finalize update -> NEW/done")

        // --- reset clears occupancy ---
        rst_n = 1'b0; repeat(3) @(posedge clk); rst_n = 1'b1; repeat(2) @(posedge clk);
        `UCHECK(h_count === 4'd0 && d_count === 4'd0, "reset clears both tables")

        if (fails == 0) begin
            $display("HOLD_UNIT RESULT PASS");
            $finish_and_return(0);
        end else begin
            $display("HOLD_UNIT RESULT FAIL failures=%0d", fails);
            $finish_and_return(1);
        end
    end

    initial begin
        repeat(2_000_000) @(posedge clk);
        $display("HOLD_UNIT WATCHDOG");
        $finish_and_return(98);
    end
endmodule
