// tb_xfer_guard.v
//
// Self-checking verification harness for xfer_guard_top.
//
// Scenario selection:  vvp tb_xfer.vvp +SCEN=<id>
//   1 trace_normal    : replay samples/normal.hex through the product ingress
//   2 trace_boundary  : replay samples/boundary.hex (rich generation story)
//   3 happy           : accept/confirm boundary, old/new routing, partial and
//                       full settlement, duplicate receipts/events, late shifts
//   4 skew            : slow inbound clock must not move the committed time;
//                       confirm-before-accept order independence
//   5 overlap         : overlapping ranges -> hold -> explicit decisions,
//                       duplicate submission suppression, event-before-manifest
//   6 pwr             : reset + NVM context reload; late revoke/confirm bind to
//                       the original generation and never touch the newer one
//   7 hf              : one continuous high-frequency input; measures max
//                       in-flight state and one-beat-per-cycle receive
//
// Optional +DUMP=<path> writes a VCD.  Every scenario ends with
// "SCENARIO_ID=<id> RESULT PASS|FAIL"; the process exit code mirrors failures.
`timescale 1ns/1ps

`define CHECK(cond, msg) \
    if (!(cond)) begin $display("CHECK FAIL: %0s", msg); fail_count = fail_count + 1; end \
    else $display("CHECK OK: %0s", msg);

module tb_xfer_guard;
    // ---------------------------------------------------------------------
    // Clock and rewritable side time bases.
    // ---------------------------------------------------------------------
    reg clk = 1'b0;
    always #5 clk = ~clk;

    reg rst_n = 1'b0;

    reg tick_out = 1'b0, tick_in = 1'b0;
    integer out_div = 1, in_div = 1;
    integer out_cnt = 0, in_cnt = 0;
    always @(negedge clk) begin
        if (!rst_n) begin
            out_cnt = 0; in_cnt = 0;
            tick_out = 1'b0; tick_in = 1'b0;
        end else begin
            if (out_cnt >= out_div - 1) begin out_cnt = 0; tick_out = 1'b1; end
            else begin out_cnt = out_cnt + 1; tick_out = 1'b0; end
            if (in_cnt >= in_div - 1) begin in_cnt = 0; tick_in = 1'b1; end
            else begin in_cnt = in_cnt + 1; tick_in = 1'b0; end
        end
    end

    // ---------------------------------------------------------------------
    // DUT interface wires / stimulus regs.
    // ---------------------------------------------------------------------
    wire [31:0] time_out, time_in;

    reg         ing_valid = 1'b0;
    wire        ing_ready;
    reg  [7:0]  ing_type = 8'd0;
    reg  [15:0] ing_a = 16'd0, ing_b = 16'd0;
    reg  [31:0] ing_time = 32'd0;
    reg  [7:0]  ing_flags = 8'd0;

    reg         qry_req = 1'b0;
    reg  [15:0] qry_xid = 16'd0;
    reg  [1:0]  qry_item_idx = 2'd0;
    wire        qry_rsp_valid, qry_rsp_found;
    wire [15:0] qry_rsp_xid, qry_rsp_item_id;
    wire [2:0]  qry_rsp_state;
    wire [7:0]  qry_rsp_gen, qry_rsp_out_plat, qry_rsp_in_plat, qry_rsp_late_shifts;
    wire [31:0] qry_rsp_t_out, qry_rsp_t_in, qry_rsp_t_commit;
    wire [3:0]  qry_rsp_old_total, qry_rsp_old_open;
    wire        qry_rsp_revoked, qry_rsp_item_closed;

    wire        grant_valid;
    wire [1:0]  grant_dst;
    wire [31:0] grant_prot_no;
    wire [15:0] grant_xid;
    wire [31:0] grant_eff_time;

    wire        route_valid;
    wire [15:0] route_ev_id, route_xid;
    wire [1:0]  route_owner;
    wire [31:0] route_time, route_prot_no;
    wire        route_dup;

    reg         dec_valid = 1'b0;
    reg  [15:0] dec_ev_id = 16'd0, dec_xid = 16'd0;
    reg         dec_owner_new = 1'b0;
    wire        dec_done_valid, dec_done_found;
    reg         dec_found_cap = 1'b0;

    reg         rel_valid = 1'b0;
    reg  [4:0]  rel_idx = 5'd0;
    reg  [2:0]  rel_field = 3'd0;
    reg  [31:0] rel_data = 32'd0;

    wire [15:0] dbg_inflight;
    wire [7:0]  dbg_xfer_used;
    wire [15:0] dbg_pend_count, dbg_ov_count;
    wire [31:0] dbg_accept_beats, dbg_route_count, dbg_dup_count, dbg_drop_count;
    wire [15:0] dbg_close_unknown, dbg_close_dup, dbg_dec_miss, dbg_late_shifts;
    wire [15:0] dbg_archived, dbg_unknown, dbg_commit_count, dbg_grant_count;
    wire        dbg_ing_ready;

    xfer_guard_top #(.OUT_PLAT_ID(8'h09), .IN_PLAT_ID(8'h08)) dut (
        .clk(clk), .rst_n(rst_n),
        .tick_out(tick_out), .tick_in(tick_in),
        .time_out(time_out), .time_in(time_in),
        .ing_valid(ing_valid), .ing_ready(ing_ready),
        .ing_type(ing_type), .ing_a(ing_a), .ing_b(ing_b),
        .ing_time(ing_time), .ing_flags(ing_flags),
        .qry_req(qry_req), .qry_xid(qry_xid), .qry_item_idx(qry_item_idx),
        .qry_rsp_valid(qry_rsp_valid), .qry_rsp_found(qry_rsp_found),
        .qry_rsp_xid(qry_rsp_xid), .qry_rsp_state(qry_rsp_state),
        .qry_rsp_gen(qry_rsp_gen), .qry_rsp_out_plat(qry_rsp_out_plat),
        .qry_rsp_in_plat(qry_rsp_in_plat),
        .qry_rsp_t_out(qry_rsp_t_out), .qry_rsp_t_in(qry_rsp_t_in),
        .qry_rsp_t_commit(qry_rsp_t_commit),
        .qry_rsp_old_total(qry_rsp_old_total), .qry_rsp_old_open(qry_rsp_old_open),
        .qry_rsp_late_shifts(qry_rsp_late_shifts),
        .qry_rsp_revoked(qry_rsp_revoked),
        .qry_rsp_item_id(qry_rsp_item_id), .qry_rsp_item_closed(qry_rsp_item_closed),
        .grant_valid(grant_valid), .grant_dst(grant_dst),
        .grant_prot_no(grant_prot_no), .grant_xid(grant_xid),
        .grant_eff_time(grant_eff_time),
        .route_valid(route_valid), .route_ev_id(route_ev_id),
        .route_xid(route_xid), .route_owner(route_owner),
        .route_time(route_time), .route_prot_no(route_prot_no),
        .route_dup(route_dup),
        .dec_valid(dec_valid), .dec_ev_id(dec_ev_id), .dec_xid(dec_xid),
        .dec_owner_new(dec_owner_new),
        .dec_done_valid(dec_done_valid), .dec_done_found(dec_done_found),
        .rel_valid(rel_valid), .rel_idx(rel_idx), .rel_field(rel_field),
        .rel_data(rel_data),
        .dbg_inflight(dbg_inflight), .dbg_xfer_used(dbg_xfer_used),
        .dbg_pend_count(dbg_pend_count), .dbg_ov_count(dbg_ov_count),
        .dbg_accept_beats(dbg_accept_beats), .dbg_route_count(dbg_route_count),
        .dbg_dup_count(dbg_dup_count), .dbg_drop_count(dbg_drop_count),
        .dbg_close_unknown(dbg_close_unknown), .dbg_close_dup(dbg_close_dup),
        .dbg_dec_miss(dbg_dec_miss), .dbg_late_shifts(dbg_late_shifts),
        .dbg_archived(dbg_archived), .dbg_unknown(dbg_unknown),
        .dbg_commit_count(dbg_commit_count), .dbg_grant_count(dbg_grant_count),
        .dbg_ing_ready(dbg_ing_ready));

    // ---------------------------------------------------------------------
    // Shipped neutral trace ROMs (both samples compiled in).
    // ---------------------------------------------------------------------
    reg [4:0] trace_addr = 5'd0;
    wire [63:0] word_normal, word_boundary;
    trace_rom #(.FILE("samples/normal.hex"))  rom_normal  (.address(trace_addr), .word(word_normal));
    trace_rom #(.FILE("samples/boundary.hex")) rom_boundary(.address(trace_addr), .word(word_boundary));

    // ---------------------------------------------------------------------
    // Monitors / golden observation arrays.
    // ---------------------------------------------------------------------
    integer fail_count = 0;
    integer route_count_mon = 0;
    integer grant_count_mon = 0;
    integer grant_idx = 0;
    reg [15:0] grant_xid_log [0:63];
    reg [31:0] grant_prot_log [0:63];
    reg [31:0] grant_t_log [0:63];

    reg [1:0]  final_owner [0:2047];
    reg        final_seen  [0:2047];
    reg [31:0] final_prot  [0:2047];
    reg [1:0]  held_owner  [0:2047];
    reg        held_seen   [0:2047];
    integer mi;
    initial begin
        for (mi = 0; mi < 2048; mi = mi + 1) begin
            final_owner[mi] = 2'd0; final_seen[mi] = 1'b0;
            final_prot[mi] = 32'd0;
            held_owner[mi] = 2'd0; held_seen[mi] = 1'b0;
        end
    end

    always @(posedge clk) begin
        if (route_valid) begin
            route_count_mon = route_count_mon + 1;
            if (route_owner == 2'd0 || route_owner == 2'd1) begin
                if (route_ev_id < 16'd2048) begin
                    final_seen[route_ev_id]  = 1'b1;
                    final_owner[route_ev_id] = route_owner;
                    final_prot[route_ev_id]  = route_prot_no;
                end
            end else begin
                if (route_ev_id < 16'd2048) begin
                    held_seen[route_ev_id]  = 1'b1;
                    held_owner[route_ev_id] = route_owner;
                end
            end
        end
        if (grant_valid) begin
            grant_count_mon = grant_count_mon + 1;
            if (grant_idx < 64) begin
                grant_xid_log[grant_idx]  = grant_xid;
                grant_prot_log[grant_idx] = grant_prot_no;
                grant_t_log[grant_idx]    = grant_eff_time;
                grant_idx = grant_idx + 1;
            end
        end
        if (dec_done_valid) dec_found_cap = dec_done_found;
    end

    // Global watchdog.
    initial begin
        repeat (1_000_000) @(posedge clk);
        $display("WATCHDOG TIMEOUT scen=%0d", scen_id);
        $finish_and_return(98);
    end

    // ---------------------------------------------------------------------
    // Reusable stimulus tasks (all stimulus changes on negedge => stable for
    // the following posedge that consumes the beat).
    // ---------------------------------------------------------------------
    task clear_mon;
        integer ci;
        begin
            route_count_mon = 0; grant_count_mon = 0; grant_idx = 0;
            dec_found_cap = 1'b0;
            for (ci = 0; ci < 2048; ci = ci + 1) begin
                final_seen[ci] = 1'b0; held_seen[ci] = 1'b0;
                final_owner[ci] = 2'd0; held_owner[ci] = 2'd0;
                final_prot[ci] = 32'd0;
            end
        end
    endtask

    task do_reset;
        begin
            rst_n = 1'b0;
            repeat (5) @(posedge clk);
            rst_n = 1'b1;
            repeat (3) @(posedge clk);
        end
    endtask

    // One rich ingress beat, held exactly one clock cycle.
    task beat;
        input [7:0]  typ;
        input [15:0] a;
        input [15:0] b;
        input [31:0] t;
        input [7:0]  fl;
        begin
            @(negedge clk);
            ing_type = typ; ing_a = a; ing_b = b; ing_time = t; ing_flags = fl;
            ing_valid = 1'b1;
            @(negedge clk);
            ing_valid = 1'b0;
            ing_type = 8'd0; ing_a = 16'd0; ing_b = 16'd0;
            ing_time = 32'd0; ing_flags = 8'd0;
        end
    endtask

    task do_query;
        input [15:0] x;
        begin
            @(negedge clk);
            qry_xid = x; qry_req = 1'b1;
            @(negedge clk);
            qry_req = 1'b0;
            wait (qry_rsp_valid === 1'b1);
        end
    endtask

    task do_dec;
        input [15:0] ev;
        input [15:0] x;
        input         nw;
        begin
            @(negedge clk);
            dec_ev_id = ev; dec_xid = x; dec_owner_new = nw; dec_valid = 1'b1;
            @(negedge clk);
            dec_valid = 1'b0;
            wait (dec_done_valid === 1'b1);
            // Payload registers were updated in the same NBA batch as the
            // valid pulse; capture directly (the posedge monitor would race).
            dec_found_cap = dec_done_found;
        end
    endtask

    task reload_field;
        input [4:0]  idx;
        input [2:0]  fld;
        input [31:0] dat;
        begin
            @(negedge clk);
            rel_idx = idx; rel_field = fld; rel_data = dat; rel_valid = 1'b1;
            @(negedge clk);
            rel_valid = 1'b0;
        end
    endtask

    task wait_final;
        input [15:0] id;
        input [1:0]  exp_owner;
        integer w;
        begin
            w = 0;
            while ((final_seen[id] !== 1'b1) && (w < 5000)) begin
                @(posedge clk); w = w + 1;
            end
            `CHECK(final_seen[id] === 1'b1, "final route arrived for event")
            `CHECK(final_owner[id] === exp_owner, "final owner matches expected")
        end
    endtask

    // Structural invariant: every occupancy/count register must equal the
    // number of valid storage slots.  This also exercises the simultaneous
    // alloc+remove count path in hold_table across the interleaved scenarios.
    task check_counts_consistent;
        integer i;
        reg [15:0] pv, ov, dv, xu;
        begin
            pv = 0; ov = 0; dv = 0; xu = 0;
            for (i = 0; i < 64; i = i + 1)
                if (dut.u_pend.vld[i]) pv = pv + 16'd1;
            for (i = 0; i < 512; i = i + 1)
                if (dut.u_ov.vld[i]) ov = ov + 16'd1;
            for (i = 0; i < 512; i = i + 1)
                if (dut.u_dd.vld[i]) dv = dv + 16'd1;
            for (i = 0; i < 32; i = i + 1)
                if (dut.u_tbl.vld_r[i]) xu = xu + 16'd1;
            `CHECK(pv === dbg_pend_count, "invariant: pend count == valid slots")
            `CHECK(ov === dbg_ov_count, "invariant: overlap count == valid slots")
            `CHECK(dv === dut.u_dd.cnt_r, "invariant: dedup count == valid slots")
            `CHECK(xu === {8'd0, dbg_xfer_used}, "invariant: table used == valid generations")
        end
    endtask

    // Project a shipped neutral 64-bit trace onto the rich product interface.
    // The neutral manifest word carries the old-item COUNT in B[3:0]; the
    // adapter instantiates the canonical item ids 1..N (the close receipts in
    // the samples reference exactly those ids).  Business time follows the
    // trace delay ticks so the sample ordering/timing is preserved.
    integer trace_t;
    task play_trace;
        input integer which; // 0=normal.hex, 1=boundary.hex
        integer idx, n, ii;
        reg [63:0] w;
        begin
            trace_t = 0;
            for (idx = 0; idx < 32; idx = idx + 1) begin
                trace_addr = idx[4:0];
                #1;
                w = (which == 0) ? word_normal : word_boundary;
                if (w[47:40] != 8'd0) begin
                    repeat (w[63:56]) @(posedge clk);
                    trace_t = trace_t + w[63:56];
                    case (w[47:40])
                        8'd1: begin // outbound manifest header + item descriptors
                            n = w[11:8]; // B[3:0] lives at word bits [11:8]
                            beat(8'd1, w[39:24], w[23:8], trace_t[31:0], 8'd0);
                            for (ii = 0; ii < n; ii = ii + 1)
                                beat(8'd8, w[39:24], 16'd1 + ii[15:0], 32'd0, 8'd0);
                        end
                        8'd2: beat(8'd2, w[39:24], w[23:8], trace_t[31:0], 8'd0);
                        8'd3: beat(8'd3, w[39:24], 16'd0, trace_t[31:0], 8'd0);
                        8'd4: beat(8'd4, w[39:24], 16'd0, trace_t[31:0], 8'd0);
                        8'd5: beat(8'd5, w[39:24], w[23:8], trace_t[31:0], 8'd0);
                        8'd6: beat(8'd6, w[39:24], 16'd0, trace_t[31:0], 8'd0);
                        8'd7: do_query(w[39:24]);
                        default: $display("TRACE: unsupported type %0d", w[47:40]);
                    endcase
                end
            end
        end
    endtask

    // ---------------------------------------------------------------------
    // Scenario 1: shipped normal sample (5 records).
    // ---------------------------------------------------------------------
    task sc_trace_normal;
        begin
            out_div = 1; in_div = 1;
            do_reset; clear_mon;
            play_trace(0);
            repeat(20) @(posedge clk);

            do_query(16'd8);
            `CHECK(qry_rsp_found === 1'b1, "normal: xid8 found")
            `CHECK(qry_rsp_state === 3'd4, "normal: xid8 SETTLED (accept+confirm, no old items)")
            `CHECK(qry_rsp_t_commit === 32'd9, "normal: xid8 commit = accept decision time 9")
            `CHECK(qry_rsp_t_in === 32'd9, "normal: xid8 inbound time 9")
            `CHECK(qry_rsp_t_out === 32'd18, "normal: xid8 outbound boundary 18")
            `CHECK(qry_rsp_old_total === 4'd0, "normal: xid8 old total 0")
            `CHECK(qry_rsp_old_open === 4'd0, "normal: xid8 old open 0")
            `CHECK(grant_count_mon === 1, "normal: exactly one grant (xid8)")
            `CHECK(grant_xid_log[0] === 16'd8, "normal: grant xid 8")
            `CHECK(grant_prot_log[0] === 32'h08000801, "normal: new protection number format")

            do_query(16'd5);
            `CHECK(qry_rsp_found === 1'b1, "normal: xid5 manifest generation found")
            `CHECK(qry_rsp_state === 3'd1, "normal: xid5 still WAITING ACCEPT")
            `CHECK(qry_rsp_old_total === 4'd2, "normal: xid5 list has two items")
            `CHECK(qry_rsp_old_open === 4'd1, "normal: event2 close leaves one open on xid5")

            do_query(16'h7777);
            `CHECK(qry_rsp_found === 1'b0, "normal: unknown xid maps to NOT REQUESTED")
            `CHECK(dbg_close_unknown === 16'd0, "normal: close receipt event2 matched xid5 list")
            `CHECK(dbg_commit_count === 16'd1, "normal: exactly one commit")
        end
    endtask

    // ---------------------------------------------------------------------
    // Scenario 2: shipped boundary sample (8 records, full tension).
    // ---------------------------------------------------------------------
    task sc_trace_boundary;
        integer dup_before;
        begin
            out_div = 1; in_div = 1;
            do_reset; clear_mon;
            play_trace(1);

            // Event 7 arrived while xid9 was only accepted (not both-confirmed):
            // it was held pending; the later scheme revoke rejects xid9, so the
            // scanner finally routes it to the original (old)承接端.
            `CHECK(held_seen[7] === 1'b1, "boundary: event7 initially held")
            `CHECK(held_owner[7] === 2'd2, "boundary: event7 provisional PENDING")
            wait_final(16'd7, 2'd0);

            do_query(16'd9);
            `CHECK(qry_rsp_found === 1'b1, "boundary: xid9 found")
            `CHECK(qry_rsp_state === 3'd5, "boundary: xid9 REJECTED by late revoke")
            `CHECK(qry_rsp_revoked === 1'b1, "boundary: revoke marker set")
            `CHECK(qry_rsp_old_total === 4'd4, "boundary: xid9 four old items")
            `CHECK(qry_rsp_old_open === 4'd3, "boundary: closing event4 leaves 3 open")
            `CHECK(qry_rsp_t_out === 32'd48, "boundary: both-side outbound boundary 48 archived")
            `CHECK(qry_rsp_t_in === 32'd14, "boundary: inbound accept decision time 14 preserved")
            `CHECK(qry_rsp_t_commit === 32'd0, "boundary: rejected generation never commits")
            qry_item_idx = 2'd3;
            do_query(16'd9);
            `CHECK(qry_rsp_item_id === 16'd4, "boundary: item slot3 is event4")
            `CHECK(qry_rsp_item_closed === 1'b1, "boundary: event4 closed receipt valid")
            qry_item_idx = 2'd0;

            do_query(16'd10);
            `CHECK(qry_rsp_state === 3'd1, "boundary: second transfer xid10 stays WAITING ACCEPT")
            `CHECK(qry_rsp_old_open === 4'd0, "boundary: xid10 has no old list")
            `CHECK(qry_rsp_t_commit === 32'd0, "boundary: xid10 untouched by xid9 late messages")
            `CHECK(grant_count_mon === 0, "boundary: no grant for rejected/request-only generations")

            // Duplicate submission of event7 must be suppressed (one application).
            dup_before = dbg_dup_count;
            beat(8'd5, 16'd9, 16'd7, 32'd200, 8'd0);
            repeat(5) @(posedge clk);
            `CHECK(dbg_dup_count === dup_before + 1, "boundary: duplicate event7 counted once")
            `CHECK(final_owner[7] === 2'd0, "boundary: duplicate event7 still owned old")
            `CHECK(dbg_close_unknown === 16'd0, "boundary: event4 close matched")
        end
    endtask

    // ---------------------------------------------------------------------
    // Scenario 3: happy path, partial/full settlement, idempotent receipts.
    // ---------------------------------------------------------------------
    task sc_happy;
        integer d0;
        begin
            out_div = 1; in_div = 1;
            do_reset; clear_mon;

            beat(8'd1, 16'h0101, 16'h0004, 32'd100, 8'd0);
            beat(8'd8, 16'h0101, 16'd101, 32'd0, 8'd0);
            beat(8'd8, 16'h0101, 16'd102, 32'd0, 8'd0);
            beat(8'd8, 16'h0101, 16'd103, 32'd0, 8'd0);
            beat(8'd8, 16'h0101, 16'd104, 32'd0, 8'd0);
            beat(8'd2, 16'h0101, 16'd1, 32'd1000, 8'd0);   // accept: T_eff=1000
            beat(8'd5, 16'h0101, 16'd201, 32'd500, 8'd0);   // before confirm -> pending
            beat(8'd3, 16'h0101, 16'd0, 32'd900, 8'd0);     // confirm cut=900 (<T)
            wait_final(16'd201, 2'd0);

            beat(8'd5, 16'h0101, 16'd202, 32'd950, 8'd0);   // < T -> old
            beat(8'd5, 16'h0101, 16'd203, 32'd1000, 8'd0);  // == T -> new
            beat(8'd5, 16'h0101, 16'd204, 32'd1500, 8'd0);  // > T -> new
            repeat(5) @(posedge clk);
            `CHECK(final_seen[202] && final_owner[202] === 2'd0, "happy ev202 -> old")
            `CHECK(final_seen[203] && final_owner[203] === 2'd1, "happy ev203 -> new")
            `CHECK(final_seen[204] && final_owner[204] === 2'd1, "happy ev204 -> new")
            `CHECK(final_prot[201] === 32'h09010100, "happy old protection number")
            `CHECK(final_prot[203] === 32'h08010101, "happy new protection number")
            `CHECK(grant_count_mon === 1, "happy: grant exactly once")
            `CHECK(grant_xid_log[0] === 16'h0101, "happy: grant carries xid")
            `CHECK(grant_prot_log[0] === 32'h08010101, "happy: grant protection number")
            `CHECK(grant_dst === 2'b11, "happy: grant fans out to intake+subsidy")

            // Partial settlement: close 101 twice (historical receipt valid),
            // then 102..104; the last close moves ACTIVE -> SETTLED.
            beat(8'd4, 16'd101, 16'd0, 32'd1100, 8'd0);
            beat(8'd4, 16'd101, 16'd0, 32'd1101, 8'd0);
            `CHECK(dbg_close_dup === 16'd1, "happy: duplicate close receipt idempotent")
            beat(8'd4, 16'd102, 16'd0, 32'd1102, 8'd0);
            beat(8'd4, 16'd103, 16'd0, 32'd1103, 8'd0);
            beat(8'd4, 16'd104, 16'd0, 32'd1104, 8'd0);
            repeat(5) @(posedge clk);

            qry_item_idx = 2'd0; do_query(16'h0101);
            `CHECK(qry_rsp_state === 3'd4, "happy: fully SETTLED after all closes")
            `CHECK(qry_rsp_old_total === 4'd4, "happy: total remains four")
            `CHECK(qry_rsp_old_open === 4'd0, "happy: open count zero")
            `CHECK(qry_rsp_t_commit === 32'd1000, "happy: committed boundary unchanged")
            `CHECK(qry_rsp_t_in === 32'd1000, "happy: inbound decision time")
            `CHECK(qry_rsp_t_out === 32'd900, "happy: outbound boundary")
            `CHECK(qry_rsp_item_id === 16'd101 && qry_rsp_item_closed === 1'b1, "happy item0 closed")
            qry_item_idx = 2'd3; do_query(16'h0101);
            `CHECK(qry_rsp_item_id === 16'd104 && qry_rsp_item_closed === 1'b1, "happy item3 closed")

            beat(8'd9, 16'h0101, 16'd1, 32'd1200, 8'd0); // late shift report
            do_query(16'h0101);
            `CHECK(qry_rsp_late_shifts === 8'd1, "happy: late shift reported to old batch")

            d0 = dbg_dup_count;
            beat(8'd5, 16'h0101, 16'd203, 32'd1000, 8'd0);
            repeat(3) @(posedge clk);
            `CHECK(dbg_dup_count === d0 + 1, "happy: repeated new event suppressed")
            `CHECK(grant_count_mon === 1, "happy: no second grant on repeats/closes")
        end
    endtask

    // ---------------------------------------------------------------------
    // Scenario 4: clock skew immunity + arrival-order rewrite.
    // ---------------------------------------------------------------------
    task sc_skew;
        begin
            // Inbound business clock ~11x slower than core; outbound 2x.
            out_div = 2; in_div = 11;
            do_reset; clear_mon;
            `CHECK(time_out < 32'd4 && time_in < 32'd4, "skew: timebases restart from reset")

            beat(8'd1, 16'h0202, 16'h0000, 32'd50, 8'd0);
            beat(8'd2, 16'h0202, 16'd1, 32'd1000, 8'd0); // decision value fixed
            repeat(120) @(posedge clk);                 // slow inbound clock crawls
            beat(8'd3, 16'h0202, 16'd0, 32'd700, 8'd0);
            do_query(16'h0202);
            $display("SKEW clocks: time_out=%0d time_in=%0d (div out=2 in=11)", time_out, time_in);
            `CHECK(qry_rsp_state === 3'd4, "skew: n=0 generation settles at commit")
            `CHECK(qry_rsp_t_commit === 32'd1000, "skew: boundary stays accept decision 1000")
            `CHECK(qry_rsp_t_in === 32'd1000, "skew: inbound time is carried value, not slow counter")
            `CHECK(qry_rsp_t_out === 32'd700, "skew: outbound boundary 700")
            `CHECK(time_in < 32'd60, "skew: inbound timebase really is slow")
            repeat(100) @(posedge clk);
            do_query(16'h0202);
            `CHECK(qry_rsp_t_commit === 32'd1000, "skew: boundary immutable after more wall time")

            // Order rewrite: outbound confirm arrives BEFORE inbound accept.
            out_div = 1; in_div = 1;
            do_reset; clear_mon;
            beat(8'd3, 16'h0303, 16'd0, 32'd500, 8'd0); // confirm first
            do_query(16'h0303);
            `CHECK(qry_rsp_state === 3'd2, "order: confirm-only waits for accept (WAIT_BOTH)")
            beat(8'd2, 16'h0303, 16'd1, 32'd800, 8'd0); // accept completes
            do_query(16'h0303);
            `CHECK(qry_rsp_state === 3'd4, "order: commit after late accept")
            `CHECK(qry_rsp_t_commit === 32'd800, "order: decision value is the accept time 800")
            `CHECK(qry_rsp_t_out === 32'd500, "order: earlier confirm boundary retained 500")
            `CHECK(grant_count_mon === 1 && grant_xid_log[0] === 16'h0303, "order: one grant for 0x0303")
        end
    endtask

    // ---------------------------------------------------------------------
    // Scenario 5: overlap window, explicit decisions, reorder, dedup.
    // ---------------------------------------------------------------------
    task sc_overlap;
        integer d0, k;
        begin
            out_div = 1; in_div = 1;
            do_reset; clear_mon;

            beat(8'd1, 16'h0404, 16'h0002, 32'd100, 8'd0);
            beat(8'd8, 16'h0404, 16'd301, 32'd0, 8'd0);
            beat(8'd8, 16'h0404, 16'd302, 32'd0, 8'd0);
            beat(8'd2, 16'h0404, 16'd1, 32'd1000, 8'd0);
            beat(8'd3, 16'h0404, 16'd0, 32'd1300, 8'd0); // overlap [1000,1300]

            beat(8'd5, 16'h0404, 16'd401, 32'd900, 8'd0);  // before window -> old
            beat(8'd5, 16'h0404, 16'd402, 32'd1000, 8'd0); // lower endpoint -> hold
            beat(8'd5, 16'h0404, 16'd403, 32'd1150, 8'd0); // inside -> hold
            beat(8'd5, 16'h0404, 16'd404, 32'd1300, 8'd0); // upper endpoint -> hold
            beat(8'd5, 16'h0404, 16'd405, 32'd1301, 8'd0); // after cut -> new
            repeat(5) @(posedge clk);
            `CHECK(dbg_ov_count === 16'd3, "overlap: exactly three events held for decision")
            `CHECK(final_owner[401] === 2'd0, "overlap: ev401 old")
            `CHECK(final_owner[405] === 2'd1, "overlap: ev405 new")
            `CHECK(held_owner[402] === 2'd3 && held_owner[403] === 2'd3 && held_owner[404] === 2'd3,
                  "overlap: 402/403/404 held OV")

            d0 = dbg_dup_count;
            beat(8'd5, 16'h0404, 16'd403, 32'd1150, 8'd0); // re-submit held event
            repeat(3) @(posedge clk);
            `CHECK(dbg_dup_count === d0 + 1, "overlap: held duplicate suppressed")
            `CHECK(dbg_ov_count === 16'd3, "overlap: duplicate did not add a hold")

            do_dec(16'd402, 16'h0404, 1'b0); // explicit -> old
            `CHECK(dec_found_cap === 1'b1, "overlap: decision 402 found")
            do_dec(16'd403, 16'h0404, 1'b1); // explicit -> new
            `CHECK(dec_found_cap === 1'b1, "overlap: decision 403 found")
            do_dec(16'd404, 16'h0404, 1'b0); // explicit -> old
            wait_final(16'd402, 2'd0);
            wait_final(16'd403, 2'd1);
            wait_final(16'd404, 2'd0);
            `CHECK(final_prot[403] === 32'h08040401, "overlap: decided-new protection number")
            `CHECK(final_prot[402] === 32'h09040400, "overlap: decided-old protection number")
            `CHECK(dbg_ov_count === 16'd0, "overlap: hold array drained")

            do_dec(16'd999, 16'h0404, 1'b1); // unknown event decision
            `CHECK(dec_found_cap === 1'b0, "overlap: unknown decision rejected")
            `CHECK(dbg_dec_miss === 16'd1, "overlap: dec miss counted")

            d0 = dbg_dup_count;
            beat(8'd5, 16'h0404, 16'd403, 32'd1150, 8'd0); // finalized duplicate
            repeat(3) @(posedge clk);
            `CHECK(dbg_dup_count === d0 + 1, "overlap: finalized duplicate returns stored owner")

            // Arrival-order rewrite: field event precedes its manifest.
            beat(8'd5, 16'h0505, 16'd501, 32'd100, 8'd0);
            beat(8'd1, 16'h0505, 16'd0, 32'd200, 8'd0);
            beat(8'd2, 16'h0505, 16'd1, 32'd1000, 8'd0);
            beat(8'd3, 16'h0505, 16'd0, 32'd900, 8'd0);
            wait_final(16'd501, 2'd0);

            do_query(16'h0404);
            `CHECK(qry_rsp_state === 3'd3, "overlap: xid404 remains ACTIVE with 2 open items")
            `CHECK(qry_rsp_old_open === 4'd2, "overlap: old items untouched by event routing")
        end
    endtask

    // ---------------------------------------------------------------------
    // Scenario 6: power-loss recovery, generation binding, no overwrite.
    // ---------------------------------------------------------------------
    task sc_pwr;
        reg [31:0] head_g1;
        begin
            out_div = 1; in_div = 1;
            do_reset; clear_mon;

            // Original generation G1=0x0109: manifest with one old item and an
            // inbound accept; the outbound final confirm is still outstanding
            // when power is lost.
            beat(8'd1, 16'h0109, 16'h0001, 32'd10, 8'd0);
            beat(8'd8, 16'h0109, 16'd701, 32'd0, 8'd0);
            beat(8'd2, 16'h0109, 16'd1, 32'd1000, 8'd0);

            // Power loss: full reset; firmware restores the generation context
            // from nonvolatile storage through the reload port.
            rst_n = 1'b0;
            repeat(5) @(posedge clk);
            rst_n = 1'b1;
            repeat(3) @(posedge clk);
            clear_mon;

            head_g1 = {12'b0, 16'h0109, 3'd2, 1'b1}; // valid + WAIT_BOTH + xid
            reload_field(5'd0, 3'd0, head_g1);
            // flags: acc=1, n=1, open=1, out plat=0x09, in plat=0x08
            reload_field(5'd0, 3'd1, 32'h08091101);
            reload_field(5'd0, 3'd2, 32'd1000);   // accepted decision time
            reload_field(5'd0, 3'd3, 32'd0);      // no outbound boundary yet
            reload_field(5'd0, 3'd4, 32'd0);      // not committed
            reload_field(5'd0, 3'd5, 32'h000002BD); // item slot0 = event 701
            reload_field(5'd0, 3'd7, 32'd0);      // item open, counters zero

            // After recovery the rider starts a NEW transfer generation G2.
            beat(8'd1, 16'h020A, 16'h0000, 32'd20, 8'd0);
            beat(8'd2, 16'h020A, 16'd1, 32'd2000, 8'd0);
            beat(8'd3, 16'h020A, 16'd0, 32'd1900, 8'd0);
            do_query(16'h020A);
            `CHECK(qry_rsp_state === 3'd4, "pwr: G2 commits SETTLED")
            `CHECK(qry_rsp_t_commit === 32'd2000, "pwr: G2 boundary 2000")
            `CHECK(grant_count_mon === 1, "pwr: only G2 grant so far")
            `CHECK(grant_xid_log[0] === 16'h020A, "pwr: grant belongs to G2")

            // Late revoke and late confirm for the ORIGINAL generation G1.
            beat(8'd2, 16'h0109, 16'd2, 32'd1100, 8'd0);
            beat(8'd3, 16'h0109, 16'd0, 32'd1200, 8'd0);

            qry_item_idx = 2'd0;
            do_query(16'h0109);
            `CHECK(qry_rsp_found === 1'b1, "pwr: reloaded G1 still addressable")
            `CHECK(qry_rsp_state === 3'd5, "pwr: late revoke binds G1 -> REJECTED")
            `CHECK(qry_rsp_revoked === 1'b1, "pwr: G1 revoke marker")
            `CHECK(qry_rsp_old_total === 4'd1, "pwr: G1 old list restored")
            `CHECK(qry_rsp_old_open === 4'd1, "pwr: G1 old item still open")
            `CHECK(qry_rsp_t_in === 32'd1000, "pwr: G1 accept time survived restore")
            `CHECK(qry_rsp_t_out === 32'd1200, "pwr: late G1 confirm archived to G1")
            `CHECK(qry_rsp_t_commit === 32'd0, "pwr: rejected G1 has no commit")
            `CHECK(qry_rsp_item_id === 16'd701 && qry_rsp_item_closed === 1'b0,
                  "pwr: G1 old item 701 restored open")
            qry_item_idx = 2'd0;

            // The newer generation record must be byte-for-byte unaffected.
            do_query(16'h020A);
            `CHECK(qry_rsp_state === 3'd4, "pwr: G2 still SETTLED")
            `CHECK(qry_rsp_t_commit === 32'd2000, "pwr: G2 commit not overwritten")
            `CHECK(qry_rsp_t_out === 32'd1900, "pwr: G2 boundary not overwritten")
            `CHECK(grant_count_mon === 1 && grant_xid_log[0] === 16'h020A,
                  "pwr: no G1 grant; G2 grant intact")

            // New-platform event after G2 effective uses the G2 number.
            beat(8'd5, 16'h020A, 16'd601, 32'd2500, 8'd0);
            wait_final(16'd601, 2'd1);
            `CHECK(final_prot[601] === 32'h08020A01, "pwr: post-retransfer event uses G2 protection")
            // A G1-era event is still routed to the original old承接端.
            beat(8'd5, 16'h0109, 16'd702, 32'd1300, 8'd0);
            wait_final(16'd702, 2'd0);
            `CHECK(final_prot[702] === 32'h09010900, "pwr: G1 event stays on original platform")
        end
    endtask

    // ---------------------------------------------------------------------
    // Scenario 7: high-frequency single input; throughput + in-flight metrics.
    // ---------------------------------------------------------------------
    task sc_hf;
        integer i, k, total;
        integer ready_low;
        integer max_inf, max_xu, max_pc, max_oc;
        reg [15:0] samp_inf;
        begin
            out_div = 1; in_div = 1;
            do_reset; clear_mon;
            total = 3 + 16 + 256; // HF generation setup + 16 transfers + 256 events
            ready_low = 0;
            max_inf = 0; max_xu = 0; max_pc = 0; max_oc = 0;

            // One beat per negedge -> the DUT sees one beat per cycle.
            for (i = 0; i < total; i = i + 1) begin
                @(negedge clk);
                ing_valid = 1'b1;
                if (i == 0) begin
                    ing_type = 8'd1; ing_a = 16'h0F09; ing_b = 16'h0000;
                    ing_time = 32'd100; ing_flags = 8'd0;
                end else if (i == 1) begin
                    ing_type = 8'd2; ing_a = 16'h0F09; ing_b = 16'd1;
                    ing_time = 32'd1000; ing_flags = 8'd0;
                end else if (i == 2) begin
                    ing_type = 8'd3; ing_a = 16'h0F09; ing_b = 16'd0;
                    ing_time = 32'd1200; ing_flags = 8'd0; // overlap [1000,1200]
                end else if (i >= 3 && i < 19) begin
                    ing_type = 8'd6; ing_a = 16'h0100 + (i[15:0] - 16'd3);
                    ing_b = 16'd0; ing_time = 32'd50 + (i - 3); ing_flags = 8'd0;
                end else begin
                    k = i - 18; // 1..256
                    ing_type = 8'd5; ing_a = 16'h0F09; ing_b = 16'd1000 + k[15:0];
                    ing_time = 32'd1100; ing_flags = 8'd0; // all inside overlap
                end
                #1;
                if (ing_ready !== 1'b1) ready_low = ready_low + 1;
                samp_inf = dbg_inflight;
                if (samp_inf > max_inf) max_inf = samp_inf;
                if (dbg_xfer_used > max_xu) max_xu = dbg_xfer_used;
                if (dbg_pend_count > max_pc) max_pc = dbg_pend_count;
                if (dbg_ov_count > max_oc) max_oc = dbg_ov_count;
            end
            @(negedge clk);
            ing_valid = 1'b0; ing_type = 8'd0; ing_a = 16'd0; ing_b = 16'd0;
            ing_time = 32'd0; ing_flags = 8'd0;

            wait (dbg_ov_count == 16'd256);
            repeat(5) @(posedge clk);
            if (dbg_inflight > max_inf) max_inf = dbg_inflight;
            if (dbg_xfer_used > max_xu) max_xu = dbg_xfer_used;
            if (dbg_pend_count > max_pc) max_pc = dbg_pend_count;
            if (dbg_ov_count > max_oc) max_oc = dbg_ov_count;

            $display("METRIC scen=hf total_beats=%0d accepted=%0d cycles=%0d ready_low_cycles=%0d max_inflight=%0d max_xfer_used=%0d max_pend=%0d max_ov=%0d final_ov=%0d drop=%0d route_count=%0d",
                     total, dbg_accept_beats, total, ready_low,
                     max_inf, max_xu, max_pc, max_oc, dbg_ov_count,
                     dbg_drop_count, dbg_route_count);

            `CHECK(dbg_accept_beats === total, "hf: every beat accepted (one/cycle)")
            `CHECK(ready_low === 0, "hf: ing_ready never low during burst")
            `CHECK(dbg_drop_count === 0, "hf: no overflow drop")
            `CHECK(dbg_ov_count === 16'd256, "hf: all 256 overlap events held")
            `CHECK(dbg_xfer_used === 8'd17, "hf: 17 generations tracked (HF + 16)")
            `CHECK(dbg_inflight === 16'd273, "hf: final in-flight = 17 records + 256 holds")
            `CHECK(max_inf >= 273, "hf: measured max in-flight reaches peak")

            // Drain the overlap decisions one per cycle and verify ownership.
            for (k = 1; k <= 256; k = k + 1)
                do_dec(16'd1000 + k[15:0], 16'h0F09, (k[0] === 1'b1));
            repeat(10) @(posedge clk);
            `CHECK(dbg_ov_count === 16'd0, "hf: all overlap decisions drained")
            for (k = 1; k <= 256; k = k + 1) begin
                if (final_seen[1000 + k] !== 1'b1) begin
                    $display("CHECK FAIL: hf missing final route ev=%0d", 1000 + k);
                    fail_count = fail_count + 1;
                end else begin
                    if (final_owner[1000 + k] !== ((k[0] === 1'b1) ? 2'd1 : 2'd0)) begin
                        $display("CHECK FAIL: hf owner mismatch ev=%0d got=%0d", 1000 + k,
                                 final_owner[1000 + k]);
                        fail_count = fail_count + 1;
                    end
                end
            end
            $display("HF_DECIDED_EVENTS=256");
        end
    endtask

    // ---------------------------------------------------------------------
    // Top-level dispatch.
    // ---------------------------------------------------------------------
    integer scen_id = 0;
    reg [255:0] dumpfile;
    initial begin
        if (!$value$plusargs("SCEN=%d", scen_id)) scen_id = 0;
        if ($value$plusargs("DUMP=%s", dumpfile)) begin
            $dumpfile(dumpfile);
            $dumpvars(0, tb_xfer_guard);
        end
        repeat(6) @(posedge clk);
        rst_n = 1'b1;
        repeat(3) @(posedge clk);

        case (scen_id)
            1: sc_trace_normal;
            2: sc_trace_boundary;
            3: sc_happy;
            4: sc_skew;
            5: sc_overlap;
            6: sc_pwr;
            7: sc_hf;
            default: begin
                $display("FATAL: pass +SCEN=1..7 (got %0d)", scen_id);
                $finish_and_return(2);
            end
        endcase

        repeat(20) @(posedge clk);
        check_counts_consistent;
        if (fail_count == 0) begin
            $display("SCENARIO_ID=%0d RESULT PASS", scen_id);
            $finish_and_return(0);
        end else begin
            $display("SCENARIO_ID=%0d RESULT FAIL failures=%0d", scen_id, fail_count);
            $finish_and_return(1);
        end
    end
endmodule
