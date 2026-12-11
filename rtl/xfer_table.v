// xfer_table.v
//
// Bounded table of cross-platform transfer generations.  A transfer number is
// 16 bits carrying an 8-bit generation (xid[15:8]); the table is keyed by the
// full 16-bit id so a late confirm/revoke for an old generation can never
// overwrite a later re-transfer record.
//
// Per generation stores:
//   - six-class result state (NONE is "no entry / query miss"),
//   - inbound-accept and outbound-final-confirm flags with their business-time
//     boundaries, and the immutable committed decision time,
//   - scheme-revoke / revoked-after-commit / benefit-revocation markers,
//   - the old pending-claim list (up to 4 items, event id + closed status and
//     per-item close state), open count and write pointer,
//   - late-shift accounting and the last valid shift time.
//
// Three combinational keyed read ports (ingress, background scanner, operator
// query) each return the matched record bundle.  All mutations are single-cycle
// strobes from xfer_guard_top.  Context reload supports power-loss recovery.
//
// Synthesizable Verilog-2005.
`timescale 1ns/1ps

module xfer_table #(
    parameter integer MAX = 32,
    parameter integer AW  = 5
) (
    input  wire             clk,
    input  wire             rst_n,

    // ---- find port 1: ingress decode (full record bundle) ----
    input  wire [15:0]      f1_xid,
    output reg              f1_found,
    output reg  [AW-1:0]    f1_idx,
    output wire [2:0]       f1_state,
    output wire             f1_acc,
    output wire             f1_cfm,
    output wire             f1_rev,
    output wire             f1_commit,
    output wire             f1_revafter,
    output wire [7:0]       f1_outp,
    output wire [7:0]       f1_inp,
    output wire [3:0]       f1_nitem,
    output wire [3:0]       f1_open,
    output wire [1:0]       f1_wp,
    output wire [31:0]      f1_teff,
    output wire [31:0]      f1_tout,
    output wire [31:0]      f1_tcommit,
    output wire [31:0]      f1_tinmsg,
    output wire [31:0]      f1_lastshift,
    output wire [7:0]       f1_late,
    output wire [7:0]       f1_shift,
    output wire [7:0]       f1_benrev,
    output wire [15:0]      f1_item0,
    output wire [15:0]      f1_item1,
    output wire [15:0]      f1_item2,
    output wire [15:0]      f1_item3,
    output wire             f1_cl0,
    output wire             f1_cl1,
    output wire             f1_cl2,
    output wire             f1_cl3,

    // ---- find port 2: background pending scanner ----
    input  wire [15:0]      f2_xid,
    output reg              f2_found,
    output reg  [AW-1:0]    f2_idx,
    output wire [2:0]       f2_state,
    output wire [3:0]       f2_open,
    output wire [31:0]      f2_teff,
    output wire [31:0]      f2_tout,
    output wire [31:0]      f2_tcommit,

    // ---- operator query port ----
    input  wire [15:0]      q_xid,
    output reg              q_found,
    output reg  [AW-1:0]    q_idx,
    output wire [2:0]       q_state,
    output wire             q_acc,
    output wire             q_cfm,
    output wire             q_rev,
    output wire             q_commit,
    output wire             q_revafter,
    output wire [7:0]       q_outp,
    output wire [7:0]       q_inp,
    output wire [3:0]       q_nitem,
    output wire [3:0]       q_open,
    output wire [31:0]      q_teff,
    output wire [31:0]      q_tout,
    output wire [31:0]      q_tcommit,
    output wire [31:0]      q_tinmsg,
    output wire [31:0]      q_lastshift,
    output wire [7:0]       q_late,
    input  wire [1:0]       q_item,
    output wire [15:0]      q_item_id,
    output wire             q_item_closed,

    // ---- old event id -> owning generation/slot ----
    input  wire [15:0]      fe_ev,
    output reg              fe_found,
    output reg  [AW-1:0]    fe_idx,
    output reg  [1:0]       fe_slot,
    output wire [2:0]       fe_state,
    output wire             fe_closed,
    output wire [3:0]       fe_open,

    // ---- allocate a fresh generation with its initial manifest state ----
    input  wire             al_en,
    input  wire [15:0]      al_xid,
    input  wire [7:0]       al_outp,
    input  wire [7:0]       al_inp,
    input  wire [3:0]       al_n,
    input  wire [7:0]       al_shifts,
    input  wire [31:0]      al_last,
    input  wire             al_acc,
    input  wire [31:0]      al_acc_t,
    input  wire             al_cfm,
    input  wire [31:0]      al_cfm_t,
    input  wire             al_rev,
    output wire             al_ok,
    output wire [AW-1:0]    al_idx,

    // ---- single-cycle field updates ----
    input  wire             us_en,  input [AW-1:0] us_idx, input [2:0] us_state,
    input  wire             ac_en,  input [AW-1:0] ac_idx, input [31:0] ac_t,
    input  wire             cf_en,  input [AW-1:0] cf_idx, input [31:0] cf_t,
    input  wire             im_en,  input [AW-1:0] im_idx, input [31:0] im_t,
    input  wire             rv_en,  input [AW-1:0] rv_idx,
    input  wire             ra_en,  input [AW-1:0] ra_idx,
    input  wire             br_en,  input [AW-1:0] br_idx,
    input  wire             cm_en,  input [AW-1:0] cm_idx,
    input  wire [31:0]      cm_t,   input [2:0] cm_state,
    input  wire             mm_en,  input [AW-1:0] mm_idx,
    input  wire [3:0]       mm_n,   input [7:0] mm_shifts, input [31:0] mm_last,
    input  wire             it_en,  input [AW-1:0] it_idx, input [1:0] it_slot,
    input  wire [15:0]      it_id,  input wire it_closed,
    input  wire             cl_en,  input [AW-1:0] cl_idx, input [1:0] cl_slot,
    input  wire             ls_en,  input [AW-1:0] ls_idx, input [31:0] ls_t,

    // ---- power-loss context restore ----
    input  wire             rl_en,
    input  wire [AW-1:0]    rl_idx,
    input  wire [2:0]       rl_field,
    input  wire [31:0]      rl_data,

    output wire [AW:0]      used_count
);
    // Result states (six required classes; NONE is represented by !found).
    localparam [2:0] ST_REQ      = 3'd1;
    localparam [2:0] ST_WAITBOTH = 3'd2;
    localparam [2:0] ST_ACTIVE   = 3'd3;
    localparam [2:0] ST_SETTLED  = 3'd4;
    localparam [2:0] ST_REJECTED = 3'd5;

    reg               vld_r     [0:MAX-1];
    reg [15:0]        xid_r     [0:MAX-1];
    reg [2:0]         st_r       [0:MAX-1];
    reg [7:0]         outp_r    [0:MAX-1];
    reg [7:0]         inp_r     [0:MAX-1];
    reg               acc_r      [0:MAX-1];
    reg               cfm_r      [0:MAX-1];
    reg               rev_r      [0:MAX-1];
    reg               commit_r   [0:MAX-1];
    reg               revafter_r[0:MAX-1];
    reg [31:0]        teff_r    [0:MAX-1];
    reg [31:0]        tout_r    [0:MAX-1];
    reg [31:0]        tcommit_r [0:MAX-1];
    reg [31:0]        tinmsg_r  [0:MAX-1];
    reg [31:0]        lastshift_r[0:MAX-1];
    reg [3:0]         nitem_r   [0:MAX-1];
    reg [3:0]         open_r    [0:MAX-1];
    reg [1:0]         wp_r       [0:MAX-1];
    reg [7:0]         late_r    [0:MAX-1];
    reg [31:0]        latelast_r[0:MAX-1];
    reg [7:0]         shift_r   [0:MAX-1];
    reg [7:0]         benrev_r   [0:MAX-1];

    // 4 old items per generation, flattened: index = {entry_idx, slot[1:0]}.
    reg [15:0]        item_id_m  [0:4*MAX-1];
    reg               item_cl_m   [0:4*MAX-1];

    integer i, k;
    reg [AW-1:0] free_idx;
    reg          free_found;
    reg [AW:0]   used_r;

    // ---- free slot search / used count ----
    always @(*) begin
        free_found = 1'b0;
        free_idx   = {AW{1'b0}};
        used_r     = {(AW+1){1'b0}};
        for (i = 0; i < MAX; i = i + 1) begin
            if (vld_r[i]) used_r = used_r + 1'b1;
            if (!vld_r[i] && !free_found) begin
                free_found = 1'b1;
                free_idx   = i[AW-1:0];
            end
        end
    end
    assign used_count = used_r;
    assign al_ok      = al_en && free_found;
    assign al_idx      = free_idx;

    // ---- keyed match helper blocks (unrolled loops) ----
    always @(*) begin
        f1_found = 1'b0; f1_idx = {AW{1'b0}};
        for (i = 0; i < MAX; i = i + 1)
            if (vld_r[i] && (xid_r[i] == f1_xid) && !f1_found) begin
                f1_found = 1'b1; f1_idx = i[AW-1:0];
            end
    end
    always @(*) begin
        f2_found = 1'b0; f2_idx = {AW{1'b0}};
        for (i = 0; i < MAX; i = i + 1)
            if (vld_r[i] && (xid_r[i] == f2_xid) && !f2_found) begin
                f2_found = 1'b1; f2_idx = i[AW-1:0];
            end
    end
    always @(*) begin
        q_found = 1'b0; q_idx = {AW{1'b0}};
        for (i = 0; i < MAX; i = i + 1)
            if (vld_r[i] && (xid_r[i] == q_xid) && !q_found) begin
                q_found = 1'b1; q_idx = i[AW-1:0];
            end
    end
    // Flat scan over all {entry, slot} pairs (MAX is a power of two and the
    // item array is packed as index = {entry_idx[AW-1:0], slot[1:0]}).
    always @(*) begin
        fe_found = 1'b0; fe_idx = {AW{1'b0}}; fe_slot = 2'd0;
        for (k = 0; k < 4*MAX; k = k + 1) begin
            if (vld_r[k[AW+1:2]] && (item_id_m[k] == fe_ev) && !fe_found) begin
                fe_found = 1'b1;
                fe_idx   = k[AW+1:2];
                fe_slot  = k[1:0];
            end
        end
    end

    // ---- matched record bundles ----
    assign f1_state    = st_r[f1_idx];
    assign f1_acc      = acc_r[f1_idx];
    assign f1_cfm      = cfm_r[f1_idx];
    assign f1_rev      = rev_r[f1_idx];
    assign f1_commit  = commit_r[f1_idx];
    assign f1_revafter = revafter_r[f1_idx];
    assign f1_outp     = outp_r[f1_idx];
    assign f1_inp      = inp_r[f1_idx];
    assign f1_nitem    = nitem_r[f1_idx];
    assign f1_open     = open_r[f1_idx];
    assign f1_wp       = wp_r[f1_idx];
    assign f1_teff     = teff_r[f1_idx];
    assign f1_tout     = tout_r[f1_idx];
    assign f1_tcommit  = tcommit_r[f1_idx];
    assign f1_tinmsg   = tinmsg_r[f1_idx];
    assign f1_lastshift= lastshift_r[f1_idx];
    assign f1_late     = late_r[f1_idx];
    assign f1_shift    = shift_r[f1_idx];
    assign f1_benrev   = benrev_r[f1_idx];
    assign f1_item0    = item_id_m[{f1_idx,2'd0}];
    assign f1_item1    = item_id_m[{f1_idx,2'd1}];
    assign f1_item2    = item_id_m[{f1_idx,2'd2}];
    assign f1_item3    = item_id_m[{f1_idx,2'd3}];
    assign f1_cl0      = item_cl_m[{f1_idx,2'd0}];
    assign f1_cl1      = item_cl_m[{f1_idx,2'd1}];
    assign f1_cl2      = item_cl_m[{f1_idx,2'd2}];
    assign f1_cl3      = item_cl_m[{f1_idx,2'd3}];

    assign f2_state   = st_r[f2_idx];
    assign f2_open    = open_r[f2_idx];
    assign f2_teff    = teff_r[f2_idx];
    assign f2_tout    = tout_r[f2_idx];
    assign f2_tcommit = tcommit_r[f2_idx];

    assign q_state     = st_r[q_idx];
    assign q_acc       = acc_r[q_idx];
    assign q_cfm       = cfm_r[q_idx];
    assign q_rev       = rev_r[q_idx];
    assign q_commit    = commit_r[q_idx];
    assign q_revafter  = revafter_r[q_idx];
    assign q_outp      = outp_r[q_idx];
    assign q_inp       = inp_r[q_idx];
    assign q_nitem     = nitem_r[q_idx];
    assign q_open      = open_r[q_idx];
    assign q_teff      = teff_r[q_idx];
    assign q_tout      = tout_r[q_idx];
    assign q_tcommit   = tcommit_r[q_idx];
    assign q_tinmsg    = tinmsg_r[q_idx];
    assign q_lastshift = lastshift_r[q_idx];
    assign q_late      = late_r[q_idx];
    assign q_item_id   = item_id_m[{q_idx, q_item}];
    assign q_item_closed = item_cl_m[{q_idx, q_item}];

    assign fe_state  = st_r[fe_idx];
    assign fe_closed  = item_cl_m[{fe_idx, fe_slot}];
    assign fe_open   = open_r[fe_idx];

    // ---- sequential storage / updates ----
    always @(posedge clk) begin
        if (!rst_n) begin
            for (i = 0; i < MAX; i = i + 1)
                vld_r[i] <= 1'b0;
        end else begin
            // Allocate a fresh generation (single writer for the new slot).
            if (al_en && free_found) begin
                vld_r[free_idx]      <= 1'b1;
                xid_r[free_idx]      <= al_xid;
                st_r[free_idx]       <= al_rev ? ST_REJECTED :
                                        ((al_acc || al_cfm) ? ST_WAITBOTH : ST_REQ);
                outp_r[free_idx]     <= al_outp;
                inp_r[free_idx]      <= al_inp;
                acc_r[free_idx]      <= al_acc;
                cfm_r[free_idx]      <= al_cfm;
                rev_r[free_idx]      <= al_rev;
                commit_r[free_idx]   <= 1'b0;
                revafter_r[free_idx] <= 1'b0;
                teff_r[free_idx]     <= al_acc ? al_acc_t : 32'd0;
                tout_r[free_idx]     <= al_cfm ? al_cfm_t : 32'd0;
                tcommit_r[free_idx]  <= 32'd0;
                tinmsg_r[free_idx]   <= al_acc ? al_acc_t :
                                        (al_cfm ? al_cfm_t : 32'd0);
                lastshift_r[free_idx]<= al_last;
                nitem_r[free_idx]    <= al_n;
                open_r[free_idx]     <= al_n;
                wp_r[free_idx]       <= 2'd0;
                late_r[free_idx]     <= 8'd0;
                latelast_r[free_idx] <= 32'd0;
                shift_r[free_idx]    <= al_shifts;
                benrev_r[free_idx]   <= 8'd0;
            end

            if (us_en)        st_r[us_idx]    <= us_state;
            if (ac_en) begin
                acc_r[ac_idx]   <= 1'b1;
                teff_r[ac_idx]  <= ac_t;
                tinmsg_r[ac_idx]<= ac_t;
            end
            if (cf_en) begin
                cfm_r[cf_idx]   <= 1'b1;
                tout_r[cf_idx]  <= cf_t;
            end
            if (im_en)        tinmsg_r[im_idx] <= im_t;
            if (rv_en)        rev_r[rv_idx]    <= 1'b1;
            if (ra_en)        revafter_r[ra_idx]<= 1'b1;
            if (br_en)        benrev_r[br_idx] <= benrev_r[br_idx] + 8'd1;
            if (cm_en) begin
                commit_r[cm_idx] <= 1'b1;
                tcommit_r[cm_idx]<= cm_t;
                st_r[cm_idx]     <= cm_state;
            end
            if (mm_en) begin
                nitem_r[mm_idx]     <= mm_n;
                open_r[mm_idx]      <= mm_n;
                wp_r[mm_idx]        <= 2'd0;
                shift_r[mm_idx]     <= mm_shifts;
                lastshift_r[mm_idx]<= mm_last;
            end
            if (it_en) begin
                item_id_m[{it_idx, it_slot}] <= it_id;
                item_cl_m[{it_idx, it_slot}] <= it_closed;
                wp_r[it_idx] <= it_slot + 2'd1;
                if (it_closed && (open_r[it_idx] != 0))
                    open_r[it_idx] <= open_r[it_idx] - 4'd1;
            end
            if (cl_en) begin
                item_cl_m[{cl_idx, cl_slot}] <= 1'b1;
                if (!item_cl_m[{cl_idx, cl_slot}] && (open_r[cl_idx] != 0))
                    open_r[cl_idx] <= open_r[cl_idx] - 4'd1;
            end
            if (ls_en) begin
                late_r[ls_idx]      <= late_r[ls_idx] + 8'd1;
                latelast_r[ls_idx]  <= ls_t;
            end

            // Context restore (power-loss recovery).
            if (rl_en) begin
                case (rl_field)
                    3'd0: begin
                        vld_r[rl_idx] <= rl_data[0];
                        st_r[rl_idx]  <= rl_data[3:1];
                        xid_r[rl_idx] <= rl_data[19:4];
                    end
                    3'd1: begin
                        acc_r[rl_idx]      <= rl_data[0];
                        cfm_r[rl_idx]      <= rl_data[1];
                        rev_r[rl_idx]      <= rl_data[2];
                        commit_r[rl_idx]   <= rl_data[3];
                        revafter_r[rl_idx] <= rl_data[4];
                        nitem_r[rl_idx]    <= rl_data[11:8];
                        open_r[rl_idx]     <= rl_data[15:12];
                        outp_r[rl_idx]     <= rl_data[23:16];
                        inp_r[rl_idx]      <= rl_data[31:24];
                    end
                    3'd2: teff_r[rl_idx]    <= rl_data;
                    3'd3: tout_r[rl_idx]   <= rl_data;
                    3'd4: tcommit_r[rl_idx] <= rl_data;
                    3'd5: begin
                        item_id_m[{rl_idx,2'd0}] <= rl_data[15:0];
                        item_id_m[{rl_idx,2'd1}] <= rl_data[31:16];
                    end
                    3'd6: begin
                        item_id_m[{rl_idx,2'd2}] <= rl_data[15:0];
                        item_id_m[{rl_idx,2'd3}] <= rl_data[31:16];
                    end
                    3'd7: begin
                        item_cl_m[{rl_idx,2'd0}] <= rl_data[0];
                        item_cl_m[{rl_idx,2'd1}] <= rl_data[1];
                        item_cl_m[{rl_idx,2'd2}] <= rl_data[2];
                        item_cl_m[{rl_idx,2'd3}] <= rl_data[3];
                        late_r[rl_idx] <= rl_data[15:8];
                        shift_r[rl_idx]<= rl_data[23:16];
                    end
                    default: ;
                endcase
            end
        end
    end
endmodule
