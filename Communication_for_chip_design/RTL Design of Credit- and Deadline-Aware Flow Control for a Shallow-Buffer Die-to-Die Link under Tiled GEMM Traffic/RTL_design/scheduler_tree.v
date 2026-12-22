`default_nettype none
`timescale 1ns/1ps

// One match in the tree. The smaller valid score wins, and its slot index
// follows it up. An invalid leaf is not a contestant. Equal scores keep
// the left input, so a lower slot index wins the tie.
module score_pair #(
    parameter integer WIDTH = 48
) (
    input  wire                  va,
    input  wire                  vb,
    input  wire [WIDTH-1:0]      sa,
    input  wire [WIDTH-1:0]      sb,
    input  wire [7:0]            ia,
    input  wire [7:0]            ib,
    output wire                  vy,
    output wire [WIDTH-1:0]      sy,
    output wire [7:0]            iy
);
    wire b_smaller;
    wire a_out;
    wire take_b_raw;
    wire take_b;
    cmp_lt #(.WIDTH(WIDTH)) u_lt (.a(sb), .b(sa), .y(b_smaller));
    not1 u_no_a (.a(va), .y(a_out));
    or2  u_or  (.a(a_out), .b(b_smaller), .y(take_b_raw));
    and2 u_and (.a(vb), .b(take_b_raw), .y(take_b));
    or2  u_any (.a(va), .b(vb), .y(vy));
    mux2 #(.WIDTH(WIDTH)) u_score (.sel(take_b), .on1(sb), .on0(sa), .y(sy));
    mux2 #(.WIDTH(8))     u_idx   (.sel(take_b), .on1(ib), .on0(ia), .y(iy));
endmodule

// Power-of-two tree of score_pair cells. N_SLOTS is 4, 8, or 16.
// Lower slot indices sit on the left of each pair, so a tie keeps the
// lower index. Default N_SLOTS 4 is the frozen four-leaf tree.
module scheduler_tree #(
    parameter integer WIDTH   = 48,
    parameter integer N_SLOTS = 4
) (
    input  wire [N_SLOTS-1:0]         valid,
    input  wire [N_SLOTS*WIDTH-1:0]   score,
    output wire                       grant_valid,
    output wire [7:0]                 grant_idx,
    output wire [WIDTH-1:0]           grant_score
);
    localparam integer LEVELS = $clog2(N_SLOTS);

    wire [N_SLOTS-1:0]       lv_v [0:LEVELS];
    wire [N_SLOTS*WIDTH-1:0] lv_s [0:LEVELS];
    wire [N_SLOTS*8-1:0]     lv_i [0:LEVELS];

    genvar leaf;
    generate
        for (leaf = 0; leaf < N_SLOTS; leaf = leaf + 1) begin : g_leaf
            assign lv_v[0][leaf] = valid[leaf];
            assign lv_s[0][leaf*WIDTH +: WIDTH] = score[leaf*WIDTH +: WIDTH];
            assign lv_i[0][leaf*8 +: 8] = leaf[7:0];
        end
    endgenerate

    genvar lvl;
    genvar node;
    generate
        for (lvl = 0; lvl < LEVELS; lvl = lvl + 1) begin : g_lvl
            for (node = 0; node < (N_SLOTS >> (lvl + 1)); node = node + 1) begin : g_node
                score_pair #(.WIDTH(WIDTH)) u_pair (
                    .va (lv_v[lvl][2*node]),
                    .vb (lv_v[lvl][2*node+1]),
                    .sa (lv_s[lvl][(2*node)*WIDTH +: WIDTH]),
                    .sb (lv_s[lvl][(2*node+1)*WIDTH +: WIDTH]),
                    .ia (lv_i[lvl][(2*node)*8 +: 8]),
                    .ib (lv_i[lvl][(2*node+1)*8 +: 8]),
                    .vy (lv_v[lvl+1][node]),
                    .sy (lv_s[lvl+1][node*WIDTH +: WIDTH]),
                    .iy (lv_i[lvl+1][node*8 +: 8])
                );
            end
        end
    endgenerate

    assign grant_valid = lv_v[LEVELS][0];
    assign grant_score = lv_s[LEVELS][WIDTH-1:0];
    assign grant_idx   = lv_i[LEVELS][7:0];
endmodule

`default_nettype wire
