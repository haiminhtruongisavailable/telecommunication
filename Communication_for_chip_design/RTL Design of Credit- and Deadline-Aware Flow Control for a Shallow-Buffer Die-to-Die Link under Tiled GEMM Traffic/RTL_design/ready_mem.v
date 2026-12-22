`default_nettype none
`timescale 1ns/1ps

// Waiting slots. A GEMM record and an other-stack record that arrive
// in the same cycle take two slots. Each other-stack record takes the next
// sequence number. flits_left on a GEMM record is C_TILE minus the flits of
// that tile already sent. N_SLOTS defaults to 4. Ports v0..v3 and r0..r3
// stay the first four slots so the older benches keep their connections.
module ready_mem #(
    parameter integer W_FLIT  = 256,
    parameter integer TILE_W  = 8,
    parameter integer SEQ_W   = 16,
    parameter integer DL_W    = 32,
    parameter integer N_SLOTS = 4,
    parameter integer POLICY  = 0,
    parameter integer C_TILE  = 16,
    parameter integer TILE_STEP = 16,
    parameter integer SLACK   = 40
) (
    input  wire                    clk,
    input  wire                    rst,
    input  wire                    rec_valid,
    input  wire                    rec_sel,
    input  wire [TILE_W-1:0]       rec_tile,
    input  wire [7:0]              rec_wave,
    input  wire [W_FLIT-1:0]       rec_payload,
    input  wire                    other_valid,
    input  wire [W_FLIT-1:0]       other_flit,
    input  wire [DL_W-1:0]         other_deadline,
    // consumers is 1 on the teacher path. Wave mode passes the panel fanout.
    // rec2_* is the second GEMM flit. Tied invalid, it does not change admission.
    input  wire [7:0]              rec_consumers,
    input  wire                    use_wave_dl,
    input  wire [7:0]              wave_w,
    input  wire                    rec2_valid,
    input  wire                    rec2_sel,
    input  wire [TILE_W-1:0]       rec2_tile,
    input  wire [7:0]              rec2_wave,
    input  wire [W_FLIT-1:0]       rec2_payload,
    input  wire [7:0]              rec2_consumers,
    input  wire                    grant_valid,
    input  wire [7:0]              grant_idx,
    input  wire                    consume,
    output wire                    square_finished,
    output wire [8:0]              ready_count,
    output wire                    v0,
    output wire                    v1,
    output wire                    v2,
    output wire                    v3,
    output wire [330+$clog2(C_TILE+1):0] r0,
    output wire [330+$clog2(C_TILE+1):0] r1,
    output wire [330+$clog2(C_TILE+1):0] r2,
    output wire [330+$clog2(C_TILE+1):0] r3,
    output wire [N_SLOTS-1:0]      slot_valid,
    output wire [N_SLOTS*(331+$clog2(C_TILE+1))-1:0] slot_rec,
    output wire [330+$clog2(C_TILE+1):0] score_rec,
    output wire [330+$clog2(C_TILE+1):0] record,
    output wire                    gemm_accept,
    output wire                    gemm_accept2,
    output wire                    other_accept
);
    // {valid, is_gemm, wave_id[7:0], consumers[7:0], flits_left[LEFT_W-1:0],
    //  deadline[31:0], seq[15:0], panel_sel, tile_id[7:0], payload[255:0]}
    // LEFT_W = ceil(log2(C_TILE+1)). C_TILE 16 keeps LEFT_W 5 and REC_W 336.
    localparam integer LEFT_W = $clog2(C_TILE + 1);
    localparam integer REC_W = 331 + LEFT_W;
    localparam integer GEMM_B = REC_W - 2;
    localparam integer LEFT_HI = 312 + LEFT_W;
    localparam integer IDX_W = $clog2(N_SLOTS);
    localparam integer CNT_W = $clog2(N_SLOTS + 1);

    reg [REC_W-1:0] slot_q [0:N_SLOTS-1];
    reg [N_SLOTS-1:0] occ;
    reg [SEQ_W-1:0] issue_q;
    reg [REC_W-1:0] last_q;
    reg [4:0] sent_cnt [0:255];
    reg [8:0] count_q;
    // 1 after a contested single-slot admit of GEMM. Reset favors GEMM next.
    reg        last_admit;
    integer si;

    wire [IDX_W-1:0] gix = grant_idx[IDX_W-1:0];
    // Variable bit-select stays in a combinational block. A continuous
    // occ[gix] can stay stale when grant_valid rises and the index does not.
    reg slot_occ;
    reg [REC_W-1:0] held;
    always @(*) begin
        slot_occ = occ[gix];
        held = slot_q[gix];
    end
    wire grant_occ = grant_valid && slot_occ;
    wire       held_gemm = held[GEMM_B];
    wire [LEFT_W-1:0] held_left = held[LEFT_HI:313];

    // Free the granted slot, then GEMM, an optional second GEMM, then other.
    // rec2_valid tied off leaves one GEMM. Two or more free slots take both
    // sources. One free slot with both pending:
    // FCFS alternates (last_admit). EDF, shortest, most-consumers, and
    // longest take the earlier deadline and give a tie to GEMM.
    // A refused record stays on its input.
    wire       grant_take = consume && grant_occ;
    wire [N_SLOTS-1:0] occ_after;
    reg  [CNT_W-1:0] n_after;
    wire       one_free;
    wire       contested;
    wire       other_earlier;
    wire       give_other;
    wire       deadline_admit;
    wire [31:0] gemm_deadline;
    wire [31:0] gemm_deadline2;
    wire [7:0]  wave_mask;
    wire [7:0]  base_tile;
    wire [7:0]  base_tile2;
    wire [31:0] tile_deadline;
    wire [31:0] wave_deadline;
    genvar oi;
    generate
        for (oi = 0; oi < N_SLOTS; oi = oi + 1) begin : g_occ
            assign occ_after[oi] = occ[oi] & ~(grant_take & (gix == oi[IDX_W-1:0]));
        end
    endgenerate
    integer ci;
    always @(*) begin
        n_after = {CNT_W{1'b0}};
        for (ci = 0; ci < N_SLOTS; ci = ci + 1)
            if (occ_after[ci])
                n_after = n_after + {{(CNT_W-1){1'b0}}, 1'b1};
    end
    // Deadline is tile*C_TILE+SLACK. Wave mode stores T_wave+SLACK, with
    // T_wave = TILE_STEP * (tile aligned down to wave_w). Default TILE_STEP
    // equals C_TILE, so the frozen wave deadline stays C_TILE * base + SLACK.
    // The same value is what admission compares against the other-stack deadline.
    assign tile_deadline = ({24'b0, rec_tile} * C_TILE[31:0]) + SLACK[31:0];
    assign wave_mask = wave_w - 8'd1;
    assign base_tile = rec_tile & ~wave_mask;
    assign base_tile2 = rec2_tile & ~wave_mask;
    assign wave_deadline = ({24'b0, base_tile} * TILE_STEP[31:0]) + SLACK[31:0];
    assign gemm_deadline = use_wave_dl ? wave_deadline : tile_deadline;
    assign gemm_deadline2 = use_wave_dl
        ? (({24'b0, base_tile2} * TILE_STEP[31:0]) + SLACK[31:0])
        : (({24'b0, rec2_tile} * C_TILE[31:0]) + SLACK[31:0]);
    assign one_free   = (n_after == (N_SLOTS[CNT_W-1:0] - {{(CNT_W-1){1'b0}}, 1'b1}));
    assign contested  = rec_valid && other_valid && one_free;
    assign other_earlier = other_deadline < gemm_deadline;
    assign deadline_admit = (POLICY == 1) || (POLICY == 2)
                         || (POLICY == 3) || (POLICY == 4);
    assign give_other = contested && (deadline_admit ? other_earlier : last_admit);
    assign gemm_accept  = rec_valid && (n_after < N_SLOTS[CNT_W-1:0]) && !give_other;
    // The second GEMM flit enters only after the first, and only while a
    // slot remains. Other-stack then takes whatever is left.
    assign gemm_accept2 = rec2_valid && gemm_accept
        && ((n_after + {{(CNT_W-1){1'b0}}, 1'b1}) < N_SLOTS[CNT_W-1:0]);
    assign other_accept = other_valid && (
        (n_after + {{(CNT_W-1){1'b0}}, gemm_accept}
                 + {{(CNT_W-1){1'b0}}, gemm_accept2}) < N_SLOTS[CNT_W-1:0]);

    // Residue 1 means fifteen flits of this tile have already left.
    assign square_finished = consume && grant_occ && held_gemm && (held_left == 5'd1);
    assign ready_count = count_q;
    assign v0 = occ[0];
    assign v1 = occ[1];
    assign v2 = occ[2];
    assign v3 = occ[3];
    assign r0 = slot_q[0];
    assign r1 = slot_q[1];
    assign r2 = slot_q[2];
    assign r3 = slot_q[3];
    assign record    = grant_occ ? held : last_q;
    assign score_rec = record;

    genvar pk;
    generate
        for (pk = 0; pk < N_SLOTS; pk = pk + 1) begin : g_pack
            assign slot_valid[pk] = occ[pk];
            assign slot_rec[pk*REC_W +: REC_W] = slot_q[pk];
        end
    endgenerate

    function [IDX_W-1:0] first_free;
        input [N_SLOTS-1:0] m;
        integer k;
        begin
            first_free = {IDX_W{1'b0}};
            for (k = N_SLOTS - 1; k >= 0; k = k - 1)
                if (!m[k])
                    first_free = k[IDX_W-1:0];
        end
    endfunction

    // The flits-left field is the only part this replaces.
    function [REC_W-1:0] with_left;
        input [REC_W-1:0] rec;
        input [4:0]   sent;
        reg   [LEFT_W-1:0] left;
        begin
            left = C_TILE[LEFT_W-1:0] - sent;
            with_left = {rec[REC_W-1:LEFT_HI+1], left, rec[312:0]};
        end
    endfunction

    always @(posedge clk) begin
        if (rst) begin
            for (si = 0; si < N_SLOTS; si = si + 1) begin
                slot_q[si] <= {REC_W{1'b0}};
                occ[si]    <= 1'b0;
            end
            issue_q <= {SEQ_W{1'b0}};
            last_q  <= {REC_W{1'b0}};
            count_q <= 9'd0;
            last_admit <= 1'b0;
            for (si = 0; si < 256; si = si + 1)
                sent_cnt[si] <= 5'd0;
        end else begin
            begin : write_both
                reg [N_SLOTS-1:0] mask;
                reg [IDX_W-1:0] gs, gs2, os;
                reg take_g, take_g2, take_o;
                reg [SEQ_W-1:0] seq_g, seq_g2, seq_o;
                reg [8:0] n_occ;
                reg [7:0] sent_tile;
                reg sent_gemm;
                reg [4:0] old_sent, new_sent, stamp_sent, stamp_sent2;
                reg [REC_W-1:0] nxt [0:N_SLOTS-1];
                reg [REC_W-1:0] gemm_rec, gemm_rec2, other_rec;
                integer fi;

                mask = occ;
                if (grant_take)
                    mask[gix] = 1'b0;
                sent_tile = held[263:256];
                sent_gemm = held[GEMM_B];
                old_sent  = sent_cnt[sent_tile];
                if (grant_take && sent_gemm && (old_sent != (C_TILE[4:0] - 5'd1)))
                    new_sent = old_sent + 5'd1;
                else if (grant_take && sent_gemm)
                    new_sent = 5'd0;
                else
                    new_sent = old_sent;

                take_g = gemm_accept;
                take_g2 = gemm_accept2;
                take_o = other_accept;
                gs = {IDX_W{1'b0}};
                gs2 = {IDX_W{1'b0}};
                os = {IDX_W{1'b0}};
                if (take_g) begin
                    gs = first_free(mask);
                    mask[gs] = 1'b1;
                end
                if (take_g2) begin
                    gs2 = first_free(mask);
                    mask[gs2] = 1'b1;
                end
                if (take_o) begin
                    os = first_free(mask);
                    mask[os] = 1'b1;
                end
                n_occ = 9'd0;
                for (fi = 0; fi < N_SLOTS; fi = fi + 1)
                    if (mask[fi])
                        n_occ = n_occ + 9'd1;
                seq_g = issue_q;
                seq_g2 = issue_q + (take_g ? {{(SEQ_W-1){1'b0}}, 1'b1} : {SEQ_W{1'b0}});
                seq_o = issue_q
                    + (take_g ? {{(SEQ_W-1){1'b0}}, 1'b1} : {SEQ_W{1'b0}})
                    + (take_g2 ? {{(SEQ_W-1){1'b0}}, 1'b1} : {SEQ_W{1'b0}});

                for (fi = 0; fi < N_SLOTS; fi = fi + 1)
                    nxt[fi] = slot_q[fi];
                if (consume && grant_occ && sent_gemm) begin
                    for (fi = 0; fi < N_SLOTS; fi = fi + 1) begin
                        if (mask[fi] && slot_q[fi][GEMM_B] && (slot_q[fi][263:256] == sent_tile))
                            nxt[fi] = with_left(slot_q[fi], new_sent);
                    end
                    sent_cnt[sent_tile] <= new_sent;
                    last_q <= held;
                end
                if (take_g) begin
                    if (consume && grant_occ && sent_gemm && (rec_tile == sent_tile))
                        stamp_sent = new_sent;
                    else
                        stamp_sent = sent_cnt[rec_tile];
                    gemm_rec = {
                        1'b1, 1'b1, rec_wave, rec_consumers, {LEFT_W{1'b0}},
                        gemm_deadline, seq_g, rec_sel, rec_tile, rec_payload
                    };
                    gemm_rec = with_left(gemm_rec, stamp_sent);
                    nxt[gs] = gemm_rec;
                end
                if (take_g2) begin
                    if (consume && grant_occ && sent_gemm && (rec2_tile == sent_tile))
                        stamp_sent2 = new_sent;
                    else
                        stamp_sent2 = sent_cnt[rec2_tile];
                    gemm_rec2 = {
                        1'b1, 1'b1, rec2_wave, rec2_consumers, {LEFT_W{1'b0}},
                        gemm_deadline2, seq_g2, rec2_sel, rec2_tile, rec2_payload
                    };
                    gemm_rec2 = with_left(gemm_rec2, stamp_sent2);
                    nxt[gs2] = gemm_rec2;
                end
                if (take_o) begin
                    other_rec = {
                        1'b1, 1'b0, 8'd0, 8'd1, {{(LEFT_W-1){1'b0}}, 1'b1},
                        other_deadline, seq_o, 1'b0, {TILE_W{1'b0}}, other_flit
                    };
                    nxt[os] = other_rec;
                end
                for (fi = 0; fi < N_SLOTS; fi = fi + 1)
                    slot_q[fi] <= nxt[fi];
                occ <= mask;
                if (take_g || take_g2 || take_o)
                    issue_q <= issue_q
                        + (take_g ? {{(SEQ_W-1){1'b0}}, 1'b1} : {SEQ_W{1'b0}})
                        + (take_g2 ? {{(SEQ_W-1){1'b0}}, 1'b1} : {SEQ_W{1'b0}})
                        + (take_o ? {{(SEQ_W-1){1'b0}}, 1'b1} : {SEQ_W{1'b0}});
                count_q <= n_occ;
                if (!deadline_admit && contested && gemm_accept)
                    last_admit <= 1'b1;
                else if (!deadline_admit && contested && other_accept)
                    last_admit <= 1'b0;
            end
        end
    end
endmodule

`default_nettype wire
