// xfer_guard_top.v
//
// Cross-platform rider protection transfer controller (product top).
//
// The terminal mediates a rider moving between two protection platforms.  A
// transfer generation is keyed by a 16-bit transfer number whose high byte is
// the generation; the engine keeps one record per generation and never merges
// or rewrites old generations.
//
// Result taxonomy (queryable by transfer number):
//   ST_NONE      no record (operator query miss => "未申请")
//   ST_REQ       manifest/request issued, waiting inbound accept ("等待接受")
//   ST_WAITBOTH  inbound accept OR outbound final confirm present, waiting the
//                other ("等待双方确认")
//   ST_ACTIVE    both confirmations committed; new scheme effective but old
//                items remain open ("已生效但旧事项未结清")
//   ST_SETTLED   effective and every old item closed ("完全结清")
//   ST_REJECTED  inbound scheme revocation/ rejection ("被拒")
//
// Boundary rule: the committed effective business time is the inbound accept's
// carried decision value (t_eff).  It is latched verbatim and is never
// recomputed from the receiver-side clock, so a slow inbound time base cannot
// move the boundary.  When the outbound confirmed cut is later than t_eff the
// two coverage ranges overlap; field events whose business time lies in the
// closed overlap interval are held and require an explicit owner decision.
// Events before/after the boundary are routed to the old/new protection number
// directly.  Event ids are deduplicated at first receipt, so a re-submission
// never creates a second application.
//
// Interfaces:
//   ing_*   one protocol beat per cycle (types 1..6,8,9 of the trace spec;
//           type 7 uses the dedicated qry_* operator channel)
//   qry_*   operator query by transfer number -> both boundary times and the
//           unsettled old-item count
//   grant_* protection number fan-out to the intake (接案) and subsidy (补贴)
//           devices exactly once per committed generation
//   route_* per field-event disposition (old / new / held / duplicate)
//   dec_*   explicit overlap ownership decision
//   rel_*   context restore from nonvolatile storage after power loss
//   tick_*  rewritable side business-clock enables
//
// Synthesizable Verilog-2005; no latches, no SystemVerilog.
`timescale 1ns/1ps

module xfer_guard_top #(
    parameter [7:0]  OUT_PLAT_ID = 8'h09,
    parameter [7:0]  IN_PLAT_ID  = 8'h08,
    parameter integer XFER_MAX   = 32,
    parameter integer XAW        = 5,
    parameter integer PEND_DEPTH = 64,
    parameter integer PAW        = 6,
    parameter integer OV_DEPTH  = 512,
    parameter integer OAW       = 9,
    parameter integer DEDUP_DEPTH = 512,
    parameter integer DAW       = 9
) (
    // Core clock / reset.
    input  wire        clk,
    input  wire        rst_n,

    // Rewritable platform business clocks: one pulse per common time unit.
    input  wire        tick_out,
    input  wire        tick_in,
    output wire [31:0] time_out,
    output wire [31:0] time_in,

    // Unified protocol ingress (one beat per cycle).
    input  wire        ing_valid,
    output wire        ing_ready,
    input  wire [7:0]  ing_type,
    input  wire [15:0] ing_a,      // xfer id for types 1,2,3,5,6,8,9; event id for type 4
    input  wire [15:0] ing_b,      // type-dependent (item count/action/event id)
    input  wire [31:0] ing_time,   // carried business timestamp
    input  wire [7:0]  ing_flags,  // bit0: manifest item initially closed

    // Operator query channel (request pulse, one-cycle response pulse).
    input  wire        qry_req,
    input  wire [15:0] qry_xid,
    input  wire [1:0]  qry_item_idx,
    output reg         qry_rsp_valid,
    output wire        qry_rsp_found,
    output wire [15:0] qry_rsp_xid,
    output wire [2:0]  qry_rsp_state,
    output wire [7:0]  qry_rsp_gen,
    output wire [7:0]  qry_rsp_out_plat,
    output wire [7:0]  qry_rsp_in_plat,
    output wire [31:0] qry_rsp_t_out,
    output wire [31:0] qry_rsp_t_in,
    output wire [31:0] qry_rsp_t_commit,
    output wire [3:0]  qry_rsp_old_total,
    output wire [3:0]  qry_rsp_old_open,
    output wire [7:0]  qry_rsp_late_shifts,
    output wire        qry_rsp_revoked,
    output wire [15:0] qry_rsp_item_id,
    output wire        qry_rsp_item_closed,

    // Protection grant to intake + subsidy devices.
    output reg         grant_valid,
    output wire [1:0]  grant_dst,
    output reg  [31:0] grant_prot_no,
    output reg  [15:0] grant_xid,
    output reg  [31:0] grant_eff_time,

    // Field-event routing / disposition stream.
    output reg         route_valid,
    output reg  [15:0] route_ev_id,
    output reg  [15:0] route_xid,
    output reg  [1:0]  route_owner,   // 0 old, 1 new, 2 pending-boundary, 3 overlap-decide
    output reg  [31:0] route_time,
    output reg  [31:0] route_prot_no,
    output reg         route_dup,

    // Explicit ownership decision for overlap-held events.
    input  wire        dec_valid,
    input  wire [15:0] dec_ev_id,
    input  wire [15:0] dec_xid,
    input  wire        dec_owner_new,
    output reg         dec_done_valid,
    output reg         dec_done_found,

    // Power-loss context restore (streamed record fields from NVM firmware).
    input  wire        rel_valid,
    input  wire [XAW-1:0] rel_idx,
    input  wire [2:0]  rel_field,
    input  wire [31:0] rel_data,

    // Measurement / debug.
    output wire [15:0] dbg_inflight,
    output wire [7:0]  dbg_xfer_used,
    output wire [15:0] dbg_pend_count,
    output wire [15:0] dbg_ov_count,
    output wire [31:0] dbg_accept_beats,
    output wire [31:0] dbg_route_count,
    output wire [31:0] dbg_dup_count,
    output wire [31:0] dbg_drop_count,
    output wire [15:0] dbg_close_unknown,
    output wire [15:0] dbg_close_dup,
    output wire [15:0] dbg_dec_miss,
    output wire [15:0] dbg_late_shifts,
    output wire [15:0] dbg_archived,
    output wire [15:0] dbg_unknown,
    output wire [15:0] dbg_commit_count,
    output wire [15:0] dbg_grant_count,
    output wire        dbg_ing_ready
);
    // ---- protocol type codes (samples/protocol.md table 1..7 + extensions) ----
    localparam [7:0] T_MANIFEST = 8'd1; // outbound manifest (header)
    localparam [7:0] T_ACCRV    = 8'd2; // inbound accept / revoke
    localparam [7:0] T_CONFIRM  = 8'd3; // outbound final confirm
    localparam [7:0] T_CLOSE    = 8'd4; // old-item close receipt
    localparam [7:0] T_EVENT    = 8'd5; // overlap-window / field new event
    localparam [7:0] T_REQ      = 8'd6; // second / new transfer application
    localparam [7:0] T_ITEM     = 8'd8; // old-item descriptor beat
    localparam [7:0] T_LATE     = 8'd9; // late shift report

    // ---- type-2 action codes packed in ing_b[1:0] ----
    localparam [1:0] ACT_ACCEPT          = 2'd1;
    localparam [1:0] ACT_REVOKE_SCHEME  = 2'd2;
    localparam [1:0] ACT_REVOKE_BENEFIT= 2'd3;

    // ---- result states ----
    localparam [2:0] ST_REQ      = 3'd1;
    localparam [2:0] ST_WAITBOTH = 3'd2;
    localparam [2:0] ST_ACTIVE   = 3'd3;
    localparam [2:0] ST_SETTLED  = 3'd4;
    localparam [2:0] ST_REJECTED = 3'd5;

    // ---- route owner codes ----
    localparam [1:0] OWN_OLD  = 2'd0;
    localparam [1:0] OWN_NEW  = 2'd1;
    localparam [1:0] OWN_PEND = 2'd2;
    localparam [1:0] OWN_OV   = 2'd3;

    function [31:0] prot_old;
        input [15:0] x;
        begin
            prot_old = {OUT_PLAT_ID, x, 8'h00};
        end
    endfunction
    function [31:0] prot_new;
        input [15:0] x;
        begin
            prot_new = {IN_PLAT_ID, x, 8'h01};
        end
    endfunction

    // =====================================================================
    // Side business time bases (rewritable tick rates).
    // =====================================================================
    biz_timebase #(.INIT(32'd0)) u_time_out (
        .clk(clk), .rst_n(rst_n), .tick(tick_out), .t(time_out));
    biz_timebase #(.INIT(32'd0)) u_time_in (
        .clk(clk), .rst_n(rst_n), .tick(tick_in), .t(time_in));

    // =====================================================================
    // Generation table.
    // =====================================================================
    wire        f1_found;
    wire [XAW-1:0] f1_idx;
    wire [2:0]  f1_state;
    wire        f1_acc, f1_cfm, f1_rev, f1_commit, f1_revafter;
    wire [7:0]  f1_outp, f1_inp;
    wire [3:0]  f1_nitem, f1_open;
    wire [1:0]  f1_wp;
    wire [31:0] f1_teff, f1_tout, f1_tcommit, f1_tinmsg, f1_lastshift;
    wire [7:0]  f1_late, f1_shift, f1_benrev;
    wire [15:0] f1_item0, f1_item1, f1_item2, f1_item3;
    wire        f1_cl0, f1_cl1, f1_cl2, f1_cl3;

    wire        f2_found;
    wire [XAW-1:0] f2_idx;
    wire [2:0]  f2_state;
    wire [3:0]  f2_open;
    wire [31:0] f2_teff, f2_tout, f2_tcommit;

    wire        q_found;
    wire [XAW-1:0] q_idx;
    wire [2:0]  q_state;
    wire        q_acc, q_cfm, q_rev, q_commit, q_revafter;
    wire [7:0]  q_outp, q_inp;
    wire [3:0]  q_nitem, q_open;
    wire [31:0] q_teff, q_tout, q_tcommit, q_tinmsg, q_lastshift;
    wire [7:0]  q_late;
    wire [15:0] q_item_id;
    wire        q_item_closed;

    wire        fe_found;
    wire [XAW-1:0] fe_idx;
    wire [1:0]  fe_slot;
    wire [2:0]  fe_state;
    wire        fe_closed;
    wire [3:0]  fe_open;

    // Pending-hold peek bundle (used by the table's scanner lookup port).
    wire [PAW-1:0] p_peek_idx;
    wire        p_peek_valid;
    wire [15:0] p_peek_ev, p_peek_xid;
    wire [31:0] p_peek_t;

    wire [XAW:0] used_count;

    // Table update strobes (driven combinationally from the accepted beat).
    reg         t_al_en;
    reg  [15:0] t_al_xid;
    reg  [3:0]  t_al_n;
    reg  [7:0]  t_al_shifts;
    reg  [31:0] t_al_last;
    reg         t_al_acc, t_al_cfm, t_al_rev;
    reg  [31:0] t_al_acc_t, t_al_cfm_t;
    wire        t_al_ok;
    wire [XAW-1:0] t_al_idx;

    wire        t_us_en;  wire [XAW-1:0] t_us_idx; wire [2:0] t_us_state;
    wire        t_ac_en;  wire [XAW-1:0] t_ac_idx; wire [31:0] t_ac_t;
    wire        t_cf_en;  wire [XAW-1:0] t_cf_idx; wire [31:0] t_cf_t;
    wire        t_rv_en;  wire [XAW-1:0] t_rv_idx;
    wire        t_ra_en;  wire [XAW-1:0] t_ra_idx;
    wire        t_br_en;  wire [XAW-1:0] t_br_idx;
    wire        t_cm_en;  wire [XAW-1:0] t_cm_idx; wire [31:0] t_cm_t; wire [2:0] t_cm_state;
    wire        t_mm_en;  wire [XAW-1:0] t_mm_idx;
    wire [3:0]  t_mm_n;   wire [7:0] t_mm_shifts; wire [31:0] t_mm_last;
    wire        t_it_en;  wire [XAW-1:0] t_it_idx; wire [1:0] t_it_slot;
    wire [15:0] t_it_id;  wire t_it_closed;
    wire        t_cl_en;  wire [XAW-1:0] t_cl_idx; wire [1:0] t_cl_slot;
    wire        t_ls_en;  wire [XAW-1:0] t_ls_idx; wire [31:0] t_ls_t;

    xfer_table #(.MAX(XFER_MAX), .AW(XAW)) u_tbl (
        .clk(clk), .rst_n(rst_n),
        .f1_xid(ing_a),
        .f1_found(f1_found), .f1_idx(f1_idx), .f1_state(f1_state),
        .f1_acc(f1_acc), .f1_cfm(f1_cfm), .f1_rev(f1_rev),
        .f1_commit(f1_commit), .f1_revafter(f1_revafter),
        .f1_outp(f1_outp), .f1_inp(f1_inp),
        .f1_nitem(f1_nitem), .f1_open(f1_open), .f1_wp(f1_wp),
        .f1_teff(f1_teff), .f1_tout(f1_tout), .f1_tcommit(f1_tcommit),
        .f1_tinmsg(f1_tinmsg), .f1_lastshift(f1_lastshift),
        .f1_late(f1_late), .f1_shift(f1_shift), .f1_benrev(f1_benrev),
        .f1_item0(f1_item0), .f1_item1(f1_item1), .f1_item2(f1_item2),
        .f1_item3(f1_item3),
        .f1_cl0(f1_cl0), .f1_cl1(f1_cl1), .f1_cl2(f1_cl2), .f1_cl3(f1_cl3),
        .f2_xid(p_peek_xid),
        .f2_found(f2_found), .f2_idx(f2_idx), .f2_state(f2_state),
        .f2_open(f2_open), .f2_teff(f2_teff), .f2_tout(f2_tout),
        .f2_tcommit(f2_tcommit),
        .q_xid(qry_xid),
        .q_found(q_found), .q_idx(q_idx), .q_state(q_state),
        .q_acc(q_acc), .q_cfm(q_cfm), .q_rev(q_rev), .q_commit(q_commit),
        .q_revafter(q_revafter), .q_outp(q_outp), .q_inp(q_inp),
        .q_nitem(q_nitem), .q_open(q_open), .q_teff(q_teff),
        .q_tout(q_tout), .q_tcommit(q_tcommit), .q_tinmsg(q_tinmsg),
        .q_lastshift(q_lastshift), .q_late(q_late),
        .q_item(qry_item_idx), .q_item_id(q_item_id),
        .q_item_closed(q_item_closed),
        .fe_ev(ing_a),
        .fe_found(fe_found), .fe_idx(fe_idx), .fe_slot(fe_slot),
        .fe_state(fe_state), .fe_closed(fe_closed), .fe_open(fe_open),
        .al_en(t_al_en), .al_xid(t_al_xid),
        .al_outp(OUT_PLAT_ID), .al_inp(IN_PLAT_ID),
        .al_n(t_al_n), .al_shifts(t_al_shifts), .al_last(t_al_last),
        .al_acc(t_al_acc), .al_acc_t(t_al_acc_t),
        .al_cfm(t_al_cfm), .al_cfm_t(t_al_cfm_t), .al_rev(t_al_rev),
        .al_ok(t_al_ok), .al_idx(t_al_idx),
        .us_en(t_us_en), .us_idx(t_us_idx), .us_state(t_us_state),
        .ac_en(t_ac_en), .ac_idx(t_ac_idx), .ac_t(t_ac_t),
        .cf_en(t_cf_en), .cf_idx(t_cf_idx), .cf_t(t_cf_t),
        .im_en(1'b0), .im_idx({XAW{1'b0}}), .im_t(32'd0),
        .rv_en(t_rv_en), .rv_idx(t_rv_idx),
        .ra_en(t_ra_en), .ra_idx(t_ra_idx),
        .br_en(t_br_en), .br_idx(t_br_idx),
        .cm_en(t_cm_en), .cm_idx(t_cm_idx), .cm_t(t_cm_t), .cm_state(t_cm_state),
        .mm_en(t_mm_en), .mm_idx(t_mm_idx), .mm_n(t_mm_n),
        .mm_shifts(t_mm_shifts), .mm_last(t_mm_last),
        .it_en(t_it_en), .it_idx(t_it_idx), .it_slot(t_it_slot),
        .it_id(t_it_id), .it_closed(t_it_closed),
        .cl_en(t_cl_en), .cl_idx(t_cl_idx), .cl_slot(t_cl_slot),
        .ls_en(t_ls_en), .ls_idx(t_ls_idx), .ls_t(t_ls_t),
        .rl_en(rel_valid), .rl_idx(rel_idx), .rl_field(rel_field), .rl_data(rel_data),
        .used_count(used_count));

    // =====================================================================
    // Hold arrays and dedup table.
    // =====================================================================
    wire        p_alloc_ok;
    wire [PAW-1:0] p_alloc_idx;
    wire [PAW:0] p_count;
    wire        p_full;
    wire [PAW-1:0] p_lk_idx_dummy; // unused lookup port tied off
    wire        p_lk_found_dummy;
    wire [15:0] p_lk_xid_dummy;
    wire [31:0] p_lk_t_dummy;

    reg         p_alloc_en;
    reg  [15:0] p_alloc_ev, p_alloc_xid;
    reg  [31:0] p_alloc_t;
    wire        p_rm_en;
    wire [PAW-1:0] p_rm_idx;
    reg  [PAW-1:0] scan_ptr;
    assign p_peek_idx = scan_ptr;

    hold_table #(.DEPTH(PEND_DEPTH), .AW(PAW)) u_pend (
        .clk(clk), .rst_n(rst_n),
        .alloc_en(p_alloc_en), .alloc_ev(p_alloc_ev), .alloc_xid(p_alloc_xid),
        .alloc_t(p_alloc_t), .alloc_ok(p_alloc_ok), .alloc_idx(p_alloc_idx),
        .lk_ev(16'd0), .lk_found(p_lk_found_dummy), .lk_idx(p_lk_idx_dummy),
        .lk_xid(p_lk_xid_dummy), .lk_t(p_lk_t_dummy),
        .rm_en(p_rm_en), .rm_idx(p_rm_idx),
        .peek_idx(p_peek_idx), .peek_valid(p_peek_valid),
        .peek_ev(p_peek_ev), .peek_xid(p_peek_xid), .peek_t(p_peek_t),
        .count(p_count), .full(p_full));

    wire        o_alloc_ok;
    wire [OAW-1:0] o_alloc_idx;
    wire [OAW:0] o_count;
    wire        o_full;
    wire        o_lk_found;
    wire [OAW-1:0] o_lk_idx;
    wire [15:0] o_lk_xid;
    wire [31:0] o_lk_t;

    reg         o_alloc_en;
    reg  [15:0] o_alloc_ev, o_alloc_xid;
    reg  [31:0] o_alloc_t;
    wire        o_rm_en;
    wire [OAW-1:0] o_rm_idx;

    hold_table #(.DEPTH(OV_DEPTH), .AW(OAW)) u_ov (
        .clk(clk), .rst_n(rst_n),
        .alloc_en(o_alloc_en), .alloc_ev(o_alloc_ev), .alloc_xid(o_alloc_xid),
        .alloc_t(o_alloc_t), .alloc_ok(o_alloc_ok), .alloc_idx(o_alloc_idx),
        .lk_ev(dec_ev_id), .lk_found(o_lk_found), .lk_idx(o_lk_idx),
        .lk_xid(o_lk_xid), .lk_t(o_lk_t),
        .rm_en(o_rm_en), .rm_idx(o_rm_idx),
        .peek_idx({OAW{1'b0}}), .peek_valid(), .peek_ev(), .peek_xid(), .peek_t(),
        .count(o_count), .full(o_full));

    wire        dd_lk_found;
    wire [DAW-1:0] dd_lk_idx;
    wire        dd_lk_done;
    wire [1:0]  dd_lk_owner;
    wire        dd_lk2_found;
    wire [DAW-1:0] dd_lk2_idx;
    wire        dd_add_ok;
    wire [DAW-1:0] dd_add_idx;
    wire [DAW:0] dd_count;

    wire        dd_add_en;
    wire [15:0] dd_add_id;
    wire        dd_add_done;
    wire [1:0]  dd_add_owner;
    wire        dd_upd_en;
    wire [DAW-1:0] dd_upd_idx;
    wire        dd_upd_done;
    wire [1:0]  dd_upd_owner;
    wire [15:0] dd_lk2_id;

    dedup_tbl #(.DEPTH(DEDUP_DEPTH), .AW(DAW)) u_dd (
        .clk(clk), .rst_n(rst_n),
        .lk_id(ing_b), .lk_found(dd_lk_found), .lk_idx(dd_lk_idx),
        .lk_done(dd_lk_done), .lk_owner(dd_lk_owner),
        .lk2_id(dd_lk2_id), .lk2_found(dd_lk2_found), .lk2_idx(dd_lk2_idx),
        .add_en(dd_add_en), .add_id(dd_add_id), .add_done(dd_add_done),
        .add_owner(dd_add_owner), .add_ok(dd_add_ok), .add_idx(dd_add_idx),
        .upd_en(dd_upd_en), .upd_idx(dd_upd_idx),
        .upd_done(dd_upd_done), .upd_owner(dd_upd_owner),
        .count(dd_count));

    // =====================================================================
    // Beat decode and event adjudication (combinational).
    // =====================================================================
    wire b_man  = ing_valid && ing_ready && (ing_type == T_MANIFEST);
    wire b_acrv = ing_valid && ing_ready && (ing_type == T_ACCRV);
    wire b_cfm  = ing_valid && ing_ready && (ing_type == T_CONFIRM);
    wire b_clo  = ing_valid && ing_ready && (ing_type == T_CLOSE);
    wire b_evt  = ing_valid && ing_ready && (ing_type == T_EVENT);
    wire b_req  = ing_valid && ing_ready && (ing_type == T_REQ);
    wire b_itm  = ing_valid && ing_ready && (ing_type == T_ITEM);
    wire b_late = ing_valid && ing_ready && (ing_type == T_LATE);

    // Ready-independent raw type decode (used by the ready logic to avoid a
    // combinational loop through ing_ready).
    wire evt_raw = ing_valid && (ing_type == T_EVENT);

    wire [1:0] ac_act = ing_b[1:0];
    wire        ac_is_accept = (ac_act == ACT_ACCEPT);
    wire        ac_is_revsch = (ac_act == ACT_REVOKE_SCHEME);
    wire        ac_is_revben = (ac_act == ACT_REVOKE_BENEFIT);

    // Classification of a fresh field event against the matched generation.
    reg [1:0] ev_dst;
    always @(*) begin
        ev_dst = OWN_PEND;
        if (evt_raw && !dd_lk_found) begin
            if (!f1_found)
                ev_dst = OWN_PEND;
            else case (f1_state)
                ST_REQ, ST_WAITBOTH: ev_dst = OWN_PEND;
                ST_REJECTED:          ev_dst = OWN_OLD;
                ST_ACTIVE, ST_SETTLED: begin
                    if ((f1_tout > f1_teff) &&
                        (ing_time >= f1_teff) && (ing_time <= f1_tout))
                        ev_dst = OWN_OV;
                    else if (ing_time < f1_teff)
                        ev_dst = OWN_OLD;
                    else
                        ev_dst = OWN_NEW;
                end
                default: ev_dst = OWN_PEND;
            endcase
        end else if (evt_raw && dd_lk_found) begin
            ev_dst = dd_lk_owner; // duplicate: echo stored disposition
        end
    end

    // Commit can be completed by either side's second confirmation.
    wire commit_by_accept = b_acrv && f1_found && ac_is_accept &&
                            f1_cfm && !f1_rev && !f1_commit;
    wire commit_by_confirm = b_cfm && f1_found && f1_acc &&
                             !f1_rev && !f1_commit;
    wire commit_now = commit_by_accept || commit_by_confirm;
    wire [31:0] commit_t = commit_by_accept ? ing_time : f1_teff;
    wire [2:0]  commit_state = (f1_open == 4'd0) ? ST_SETTLED : ST_ACTIVE;

    // ---------------------------------------------------------------------
    // ing_ready: one beat per cycle; back-pressure only when a required
    // bounded structure is full.  The verified burst stays inside bounds.
    // ---------------------------------------------------------------------
    reg ready_comb;
    always @(*) begin
        ready_comb = 1'b1;
        if (ing_valid) begin
            // New generation allocation needs a free table slot.
            if (!f1_found &&
                ((ing_type == T_MANIFEST) || (ing_type == T_REQ) ||
                 (ing_type == T_ACCRV) || (ing_type == T_CONFIRM)) &&
                (used_count >= XFER_MAX))
                ready_comb = 1'b0;
            // Item descriptors must reference an existing generation.
            if (ing_type == T_ITEM && !f1_found)
                ready_comb = 1'b0;
            // Event bursts must fit the selected hold array and dedup table.
            if (ing_type == T_EVENT && !dd_lk_found) begin
                if ((ev_dst == OWN_PEND) && (p_count >= PEND_DEPTH))
                    ready_comb = 1'b0;
                if ((ev_dst == OWN_OV) && (o_count >= OV_DEPTH))
                    ready_comb = 1'b0;
                if (dd_count >= DEDUP_DEPTH)
                    ready_comb = 1'b0;
            end
        end
    end
    assign ing_ready = ready_comb;
    assign dbg_ing_ready = ing_ready;

    // ---------------------------------------------------------------------
    // Table update wiring for ingress beats.
    // ---------------------------------------------------------------------
    always @(*) begin
        t_al_en = 1'b0; t_al_xid = 16'd0; t_al_n = 4'd0;
        t_al_shifts = 8'd0; t_al_last = 32'd0;
        t_al_acc = 1'b0; t_al_cfm = 1'b0; t_al_rev = 1'b0;
        t_al_acc_t = 32'd0; t_al_cfm_t = 32'd0;

        if (b_man && !f1_found) begin
            t_al_en = 1'b1; t_al_xid = ing_a;
            t_al_n = ing_b[3:0]; t_al_shifts = ing_b[15:8]; t_al_last = ing_time;
        end else if (b_req && !f1_found) begin
            t_al_en = 1'b1; t_al_xid = ing_a; t_al_last = ing_time;
        end else if (b_acrv && !f1_found && ac_is_accept) begin
            t_al_en = 1'b1; t_al_xid = ing_a; t_al_acc = 1'b1; t_al_acc_t = ing_time;
        end else if (b_acrv && !f1_found && ac_is_revsch) begin
            t_al_en = 1'b1; t_al_xid = ing_a; t_al_rev = 1'b1;
        end else if (b_cfm && !f1_found) begin
            t_al_en = 1'b1; t_al_xid = ing_a; t_al_cfm = 1'b1; t_al_cfm_t = ing_time;
        end
    end

    // A scheme revocation before both confirmations rejects the generation.
    wire rev_reject = b_acrv && f1_found && ac_is_revsch &&
                      (f1_state == ST_REQ || f1_state == ST_WAITBOTH);
    // Closing the last open old item of an ACTIVE generation completes it.
    wire close_settle = b_clo && fe_found && !fe_closed &&
                        (fe_open == 4'd1) && (fe_state == ST_ACTIVE);
    assign t_us_en    = rev_reject || close_settle;
    assign t_us_idx   = close_settle ? fe_idx : f1_idx;
    assign t_us_state = close_settle ? ST_SETTLED : ST_REJECTED;

    assign t_ac_en = b_acrv && f1_found && ac_is_accept;
    assign t_ac_idx= f1_idx;
    assign t_ac_t  = ing_time;

    assign t_cf_en = b_cfm && f1_found;
    assign t_cf_idx = f1_idx;
    assign t_cf_t = ing_time;

    assign t_rv_en = b_acrv && f1_found && ac_is_revsch;
    assign t_rv_idx= f1_idx;

    assign t_ra_en = b_acrv && f1_found && ac_is_revsch && f1_commit;
    assign t_ra_idx= f1_idx;

    assign t_br_en = b_acrv && f1_found && ac_is_revben;
    assign t_br_idx= f1_idx;

    assign t_cm_en = commit_now;
    assign t_cm_idx= f1_idx;
    assign t_cm_t  = commit_t;
    assign t_cm_state = commit_state;

    assign t_mm_en = b_man && f1_found;
    assign t_mm_idx= f1_idx;
    assign t_mm_n  = ing_b[3:0];
    assign t_mm_shifts = ing_b[15:8];
    assign t_mm_last = ing_time;

    assign t_it_en = b_itm && f1_found;
    assign t_it_idx= f1_idx;
    assign t_it_slot = f1_wp;
    assign t_it_id = ing_b;
    assign t_it_closed = ing_flags[0];

    assign t_cl_en = b_clo && fe_found && !fe_closed;
    assign t_cl_idx= fe_idx;
    assign t_cl_slot = fe_slot;

    assign t_ls_en = b_late && f1_found;
    assign t_ls_idx = f1_idx;
    assign t_ls_t = ing_time;

    // ---------------------------------------------------------------------
    // Event hold / dedup wiring for ingress.
    // ---------------------------------------------------------------------
    always @(*) begin
        p_alloc_en = 1'b0; p_alloc_ev = 16'd0; p_alloc_xid = 16'd0; p_alloc_t = 32'd0;
        o_alloc_en = 1'b0; o_alloc_ev = 16'd0; o_alloc_xid = 16'd0; o_alloc_t = 32'd0;
        if (b_evt && !dd_lk_found) begin
            if (ev_dst == OWN_PEND) begin
                p_alloc_en = 1'b1; p_alloc_ev = ing_b; p_alloc_xid = ing_a; p_alloc_t = ing_time;
            end else if (ev_dst == OWN_OV) begin
                o_alloc_en = 1'b1; o_alloc_ev = ing_b; o_alloc_xid = ing_a; o_alloc_t = ing_time;
            end
        end
        // Scanner moving a pending entry into the overlap hold array.
        if (scan_move_ov) begin
            o_alloc_en = 1'b1; o_alloc_ev = p_peek_ev; o_alloc_xid = p_peek_xid; o_alloc_t = p_peek_t;
        end
    end

    assign dd_add_en    = b_evt && !dd_lk_found;
    assign dd_add_id    = ing_b;
    assign dd_add_done  = (ev_dst == OWN_OLD || ev_dst == OWN_NEW);
    assign dd_add_owner = ev_dst;

    // ---------------------------------------------------------------------
    // Background scanner: one pending slot per idle cycle.
    // ---------------------------------------------------------------------
    reg [1:0] scan_owner;
    reg       scan_final, scan_move_ov;
    always @(*) begin
        scan_owner    = OWN_PEND;
        scan_final    = 1'b0;
        scan_move_ov  = 1'b0;
        if (p_peek_valid && f2_found) begin
            if (f2_state == ST_REJECTED) begin
                scan_owner = OWN_OLD;
                scan_final = 1'b1;
            end else if (f2_state == ST_ACTIVE || f2_state == ST_SETTLED) begin
                if ((f2_tout > f2_teff) &&
                    (p_peek_t >= f2_teff) && (p_peek_t <= f2_tout)) begin
                    scan_move_ov = 1'b1;
                end else if (p_peek_t < f2_teff) begin
                    scan_owner = OWN_OLD;
                    scan_final = 1'b1;
                end else begin
                    scan_owner = OWN_NEW;
                    scan_final = 1'b1;
                end
            end
        end
    end

    assign p_rm_en  = scan_final || scan_move_ov;
    assign p_rm_idx = scan_ptr;

    // Decision port removes the overlap slot.
    assign o_rm_en  = dec_valid && o_lk_found;
    assign o_rm_idx = o_lk_idx;

    // Dedup secondary lookup/update mux between scanner and decision.
    assign dd_lk2_id = dec_valid ? dec_ev_id : p_peek_ev;
    wire dd_upd_from_dec  = dec_valid && o_lk_found;
    wire dd_upd_from_scan = scan_final || scan_move_ov;
    assign dd_upd_en   = dd_upd_from_dec || dd_upd_from_scan;
    assign dd_upd_idx  = dd_lk2_idx;
    assign dd_upd_done = dd_upd_from_dec ? 1'b1 : scan_final;
    assign dd_upd_owner= dd_upd_from_dec ? (dec_owner_new ? OWN_NEW : OWN_OLD)
                                         : (scan_move_ov ? OWN_OV : scan_owner);

    // ---------------------------------------------------------------------
    // Route stream mux (one disposition per cycle, ingress has priority).
    // ---------------------------------------------------------------------
    wire route_fire_ing  = b_evt;
    wire route_fire_dec  = dec_valid && o_lk_found;
    wire route_fire_scan = scan_final;
    wire route_fire      = route_fire_ing || route_fire_dec || route_fire_scan;

    reg [15:0] rt_ev, rt_xid;
    reg [1:0]  rt_own;
    reg [31:0] rt_t, rt_prot;
    reg        rt_dup;
    always @(*) begin
        rt_ev = 16'd0; rt_xid = 16'd0; rt_own = OWN_PEND;
        rt_t = 32'd0; rt_prot = 32'd0; rt_dup = 1'b0;
        if (route_fire_ing) begin
            rt_ev = ing_b; rt_xid = ing_a; rt_t = ing_time;
            if (dd_lk_found) begin
                rt_own = dd_lk_owner; rt_dup = 1'b1;
                if (dd_lk_owner == OWN_OLD)      rt_prot = prot_old(ing_a);
                else if (dd_lk_owner == OWN_NEW) rt_prot = prot_new(ing_a);
            end else begin
                rt_own = ev_dst; rt_dup = 1'b0;
                if (ev_dst == OWN_OLD)      rt_prot = prot_old(ing_a);
                else if (ev_dst == OWN_NEW)  rt_prot = prot_new(ing_a);
            end
        end else if (route_fire_dec) begin
            rt_ev = dec_ev_id; rt_xid = dec_xid; rt_t = o_lk_t;
            rt_own = dec_owner_new ? OWN_NEW : OWN_OLD; rt_dup = 1'b0;
            rt_prot = dec_owner_new ? prot_new(dec_xid) : prot_old(dec_xid);
        end else if (route_fire_scan) begin
            rt_ev = p_peek_ev; rt_xid = p_peek_xid; rt_t = p_peek_t;
            rt_own = scan_owner; rt_dup = 1'b0;
            rt_prot = (scan_owner == OWN_NEW) ? prot_new(p_peek_xid)
                                              : prot_old(p_peek_xid);
        end
    end

    assign grant_dst = 2'b11; // fan-out to intake (bit0) and subsidy (bit1)

    // Query response payload registers.
    reg [15:0] qry_rsp_xid_r;
    reg [2:0]  qry_rsp_state_r;
    reg [7:0]  qry_rsp_gen_r, qry_rsp_outp_r, qry_rsp_inp_r;
    reg [31:0] qry_rsp_tout_r, qry_rsp_tin_r, qry_rsp_tcommit_r;
    reg [3:0]  qry_rsp_total_r, qry_rsp_open_r;
    reg [7:0]  qry_rsp_late_r;
    reg        qry_rsp_rev_r;
    reg [15:0] qry_rsp_item_id_r;
    reg        qry_rsp_item_closed_r;
    reg        qry_rsp_found_r;

    assign qry_rsp_found      = qry_rsp_found_r;
    assign qry_rsp_xid        = qry_rsp_xid_r;
    assign qry_rsp_state      = qry_rsp_state_r;
    assign qry_rsp_gen        = qry_rsp_gen_r;
    assign qry_rsp_out_plat   = qry_rsp_outp_r;
    assign qry_rsp_in_plat    = qry_rsp_inp_r;
    assign qry_rsp_t_out      = qry_rsp_tout_r;
    assign qry_rsp_t_in       = qry_rsp_tin_r;
    assign qry_rsp_t_commit   = qry_rsp_tcommit_r;
    assign qry_rsp_old_total  = qry_rsp_total_r;
    assign qry_rsp_old_open   = qry_rsp_open_r;
    assign qry_rsp_late_shifts= qry_rsp_late_r;
    assign qry_rsp_revoked    = qry_rsp_rev_r;
    assign qry_rsp_item_id    = qry_rsp_item_id_r;
    assign qry_rsp_item_closed= qry_rsp_item_closed_r;

    // Debug counters.
    reg [31:0] c_accept, c_route, c_dup, c_drop;
    reg [15:0] c_close_unk, c_close_dup, c_dec_miss, c_late, c_arch, c_unk, c_commit, c_grant;

    assign dbg_accept_beats   = c_accept;
    assign dbg_route_count    = c_route;
    assign dbg_dup_count      = c_dup;
    assign dbg_drop_count     = c_drop;
    assign dbg_close_unknown  = c_close_unk;
    assign dbg_close_dup      = c_close_dup;
    assign dbg_dec_miss       = c_dec_miss;
    assign dbg_late_shifts    = c_late;
    assign dbg_archived       = c_arch;
    assign dbg_unknown        = c_unk;
    assign dbg_commit_count   = c_commit;
    assign dbg_grant_count    = c_grant;
    assign dbg_xfer_used      = {{(8-(XAW+1)){1'b0}}, used_count};
    assign dbg_pend_count     = {{(16-(PAW+1)){1'b0}}, p_count};
    assign dbg_ov_count        = {{(16-(OAW+1)){1'b0}}, o_count};
    assign dbg_inflight       = {8'd0, dbg_xfer_used} + dbg_pend_count + dbg_ov_count;

    // =====================================================================
    // Sequential engine: pulse outputs, counters, query capture, scanner ptr.
    // =====================================================================
    always @(posedge clk) begin
        if (!rst_n) begin
            route_valid <= 1'b0; dec_done_valid <= 1'b0;
            dec_done_found <= 1'b0; grant_valid <= 1'b0;
            route_ev_id <= 16'd0; route_xid <= 16'd0; route_owner <= OWN_PEND;
            route_time <= 32'd0; route_prot_no <= 32'd0; route_dup <= 1'b0;
            grant_prot_no <= 32'd0; grant_xid <= 16'd0; grant_eff_time <= 32'd0;
            qry_rsp_valid <= 1'b0; qry_rsp_found_r <= 1'b0;
            qry_rsp_xid_r <= 16'd0; qry_rsp_state_r <= 3'd0;
            qry_rsp_gen_r <= 8'd0; qry_rsp_outp_r <= 8'd0; qry_rsp_inp_r <= 8'd0;
            qry_rsp_tout_r <= 32'd0; qry_rsp_tin_r <= 32'd0; qry_rsp_tcommit_r <= 32'd0;
            qry_rsp_total_r <= 4'd0; qry_rsp_open_r <= 4'd0; qry_rsp_late_r <= 8'd0;
            qry_rsp_rev_r <= 1'b0; qry_rsp_item_id_r <= 16'd0; qry_rsp_item_closed_r <= 1'b0;
            scan_ptr <= {PAW{1'b0}};
            c_accept <= 32'd0; c_route <= 32'd0; c_dup <= 32'd0; c_drop <= 32'd0;
            c_close_unk <= 16'd0; c_close_dup <= 16'd0; c_dec_miss <= 16'd0; c_late <= 16'd0;
            c_arch <= 16'd0; c_unk <= 16'd0; c_commit <= 16'd0; c_grant <= 16'd0;
        end else begin
            // One-cycle pulse defaults.
            route_valid    <= route_fire;
            dec_done_valid <= dec_valid;
            dec_done_found <= dec_valid && o_lk_found;
            grant_valid    <= 1'b0;

            if (route_fire) begin
                route_ev_id    <= rt_ev;
                route_xid      <= rt_xid;
                route_owner    <= rt_own;
                route_time     <= rt_t;
                route_prot_no  <= rt_prot;
                route_dup      <= rt_dup;
                c_route        <= c_route + 32'd1;
            end

            if (ing_valid && ing_ready)
                c_accept <= c_accept + 32'd1;

            // Grant exactly once per committed generation.
            if (commit_now) begin
                grant_valid   <= 1'b1;
                grant_prot_no <= prot_new(ing_a);
                grant_xid     <= ing_a;
                grant_eff_time<= commit_t;
                c_commit      <= c_commit + 16'd1;
                c_grant       <= c_grant + 16'd1;
            end

            // Query response capture (registered one-cycle response).
            qry_rsp_valid <= qry_req;
            if (qry_req) begin
                qry_rsp_found_r       <= q_found;
                qry_rsp_xid_r        <= qry_xid;
                qry_rsp_state_r      <= q_state;
                qry_rsp_gen_r        <= qry_xid[15:8];
                qry_rsp_outp_r       <= q_outp;
                qry_rsp_inp_r        <= q_inp;
                qry_rsp_tout_r       <= q_tout;
                qry_rsp_tin_r        <= q_teff;
                qry_rsp_tcommit_r   <= q_tcommit;
                qry_rsp_total_r     <= q_nitem;
                qry_rsp_open_r       <= q_open;
                qry_rsp_late_r       <= q_late;
                qry_rsp_rev_r        <= q_rev;
                qry_rsp_item_id_r    <= q_item_id;
                qry_rsp_item_closed_r<= q_item_closed;
            end

            // Metrics for exceptional / archive paths.
            if (b_evt && dd_lk_found) c_dup <= c_dup + 32'd1;
            if (b_clo && !fe_found)  c_close_unk <= c_close_unk + 16'd1;
            if (b_clo && fe_found && fe_closed) c_close_dup <= c_close_dup + 16'd1;
            if (dec_valid && !o_lk_found) c_dec_miss <= c_dec_miss + 16'd1;
            if (b_late && f1_found)  c_late <= c_late + 16'd1;
            if ((b_acrv || b_cfm) && f1_found &&
                (f1_state == ST_REJECTED || f1_commit) && !commit_now)
                c_arch <= c_arch + 16'd1;
            if (((b_itm || b_late) && !f1_found) ||
                ((b_acrv || b_cfm) && !f1_found &&
                 !(t_al_en)))
                c_unk <= c_unk + 16'd1;

            // Background scan pointer advances while the ingress is idle and
            // no explicit decision is being serviced.
            if (!ing_valid && !dec_valid)
                scan_ptr <= scan_ptr + 1'b1;
        end
    end
endmodule
