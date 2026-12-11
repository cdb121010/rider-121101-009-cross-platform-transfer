// hold_table.v
//
// Random-access hold array for field events that cannot yet receive a final
// ownership decision:
//   - pending boundary: event arrived while its transfer generation was still
//     waiting for inbound-accept + outbound-confirm;
//   - overlap decision: event business time lies inside the overlap of the two
//     platform coverage ranges and waits for an explicit owner decision.
//
// Unlike a FIFO, entries can be located by event id (explicit decision) and
// removed individually.  One alloc / one remove per cycle is the engine's
// arbitration contract.
//
// dedup_tbl is the event-id deduplication table: every submitted field event
// is recorded at first receipt (with a provisional disposition), so a repeated
// submission never creates a second application.
//
// Synthesizable Verilog-2005.
`timescale 1ns/1ps

module hold_table #(
    parameter integer DEPTH = 64,
    parameter integer AW    = 6
) (
    input  wire             clk,
    input  wire             rst_n,

    // Allocate a slot (engine, one per cycle).
    input  wire             alloc_en,
    input  wire [15:0]      alloc_ev,
    input  wire [15:0]      alloc_xid,
    input  wire [31:0]      alloc_t,
    output wire             alloc_ok,
    output wire [AW-1:0]    alloc_idx,

    // Lookup by event id (combinational).
    input  wire [15:0]      lk_ev,
    output reg              lk_found,
    output reg  [AW-1:0]    lk_idx,
    output wire [15:0]      lk_xid,
    output wire [31:0]      lk_t,

    // Remove a slot (clocked).
    input  wire             rm_en,
    input  wire [AW-1:0]    rm_idx,

    // Peek one slot for the background scanner (combinational).
    input  wire [AW-1:0]    peek_idx,
    output wire             peek_valid,
    output wire [15:0]      peek_ev,
    output wire [15:0]      peek_xid,
    output wire [31:0]      peek_t,

    output wire [AW:0]      count,
    output wire             full
);
    reg               vld  [0:DEPTH-1];
    reg [15:0]        ev_m  [0:DEPTH-1];
    reg [15:0]        xid_m[0:DEPTH-1];
    reg [31:0]        t_m   [0:DEPTH-1];
    reg [AW:0]        cnt_r;

    integer i;
    reg [AW-1:0] free_idx;
    reg          free_found;

    assign count = cnt_r;
    assign full  = (cnt_r == DEPTH);

    // First free slot for allocation.
    always @(*) begin
        free_found = 1'b0;
        free_idx   = {AW{1'b0}};
        for (i = 0; i < DEPTH; i = i + 1) begin
            if (!vld[i] && !free_found) begin
                free_found = 1'b1;
                free_idx   = i[AW-1:0];
            end
        end
    end

    assign alloc_ok  = alloc_en && free_found;
    assign alloc_idx = free_idx;

    // Lookup by event id.
    always @(*) begin
        lk_found = 1'b0;
        lk_idx   = {AW{1'b0}};
        for (i = 0; i < DEPTH; i = i + 1) begin
            if (vld[i] && (ev_m[i] == lk_ev) && !lk_found) begin
                lk_found = 1'b1;
                lk_idx   = i[AW-1:0];
            end
        end
    end

    assign lk_xid = xid_m[lk_idx];
    assign lk_t   = t_m[lk_idx];

    assign peek_valid = vld[peek_idx];
    assign peek_ev    = ev_m[peek_idx];
    assign peek_xid   = xid_m[peek_idx];
    assign peek_t     = t_m[peek_idx];

    always @(posedge clk) begin
        if (!rst_n) begin
            cnt_r <= {(AW+1){1'b0}};
            for (i = 0; i < DEPTH; i = i + 1)
                vld[i] <= 1'b0;
        end else begin
            // Allocation target is a currently-free slot; removal target is a
            // currently-valid slot, so the two indices can never alias.
            if (alloc_en && free_found) begin
                vld[free_idx]   <= 1'b1;
                ev_m[free_idx]  <= alloc_ev;
                xid_m[free_idx] <= alloc_xid;
                t_m[free_idx]   <= alloc_t;
            end
            if (rm_en && vld[rm_idx]) begin
                vld[rm_idx] <= 1'b0;
            end
            // Single net count update so simultaneous alloc+remove is exact.
            cnt_r <= cnt_r +
                     ((alloc_en && free_found) ? {{AW{1'b0}}, 1'b1} : {(AW+1){1'b0}}) -
                     ((rm_en && vld[rm_idx])    ? {{AW{1'b0}}, 1'b1} : {(AW+1){1'b0}});
        end
    end
endmodule

// ---------------------------------------------------------------------------

module dedup_tbl #(
    parameter integer DEPTH = 512,
    parameter integer AW    = 9
) (
    input  wire             clk,
    input  wire             rst_n,

    // Primary lookup: ingress adjudication.
    input  wire [15:0]      lk_id,
    output reg              lk_found,
    output reg  [AW-1:0]    lk_idx,
    output wire             lk_done,
    output wire [1:0]       lk_owner,

    // Secondary lookup: finalization from scanner / decision port.
    input  wire [15:0]      lk2_id,
    output reg              lk2_found,
    output reg  [AW-1:0]    lk2_idx,

    // Add first sighting (clocked).
    input  wire             add_en,
    input  wire [15:0]      add_id,
    input  wire             add_done,
    input  wire [1:0]       add_owner,
    output wire             add_ok,
    output wire [AW-1:0]    add_idx,

    // Update disposition of an existing entry (clocked).
    input  wire             upd_en,
    input  wire [AW-1:0]    upd_idx,
    input  wire             upd_done,
    input  wire [1:0]       upd_owner,

    output wire [AW:0]      count
);
    reg               vld   [0:DEPTH-1];
    reg [15:0]        id_m  [0:DEPTH-1];
    reg               done_m[0:DEPTH-1];
    reg [1:0]         own_m [0:DEPTH-1];
    reg [AW:0]        cnt_r;

    integer i;
    reg [AW-1:0] free_idx;
    reg          free_found;

    assign count = cnt_r;

    always @(*) begin
        free_found = 1'b0;
        free_idx   = {AW{1'b0}};
        for (i = 0; i < DEPTH; i = i + 1) begin
            if (!vld[i] && !free_found) begin
                free_found = 1'b1;
                free_idx   = i[AW-1:0];
            end
        end
    end

    always @(*) begin
        lk_found = 1'b0;
        lk_idx   = {AW{1'b0}};
        for (i = 0; i < DEPTH; i = i + 1) begin
            if (vld[i] && (id_m[i] == lk_id) && !lk_found) begin
                lk_found = 1'b1;
                lk_idx   = i[AW-1:0];
            end
        end
    end

    always @(*) begin
        lk2_found = 1'b0;
        lk2_idx   = {AW{1'b0}};
        for (i = 0; i < DEPTH; i = i + 1) begin
            if (vld[i] && (id_m[i] == lk2_id) && !lk2_found) begin
                lk2_found = 1'b1;
                lk2_idx   = i[AW-1:0];
            end
        end
    end

    assign lk_done  = done_m[lk_idx];
    assign lk_owner = own_m[lk_idx];
    assign add_ok   = add_en && free_found;
    assign add_idx  = free_idx;

    always @(posedge clk) begin
        if (!rst_n) begin
            cnt_r <= {(AW+1){1'b0}};
            for (i = 0; i < DEPTH; i = i + 1)
                vld[i] <= 1'b0;
        end else begin
            if (add_en && free_found) begin
                vld[free_idx]  <= 1'b1;
                id_m[free_idx]  <= add_id;
                done_m[free_idx]<= add_done;
                own_m[free_idx]<= add_owner;
                cnt_r          <= cnt_r + 1'b1;
            end
            if (upd_en) begin
                if (vld[upd_idx]) begin
                    done_m[upd_idx] <= upd_done;
                    own_m[upd_idx]  <= upd_owner;
                end
            end
        end
    end
endmodule
