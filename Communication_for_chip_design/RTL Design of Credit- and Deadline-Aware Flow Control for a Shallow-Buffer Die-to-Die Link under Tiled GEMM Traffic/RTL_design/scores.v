`default_nettype none
`timescale 1ns/1ps

// Fields of the 336-bit Ready record. Lower score wins in every policy.
// payload [255:0], tile_id [263:256], panel_sel [264], seq [280:265],
// deadline [312:281], flits_left [317:313], consumers [325:318].
module record_fields #(
    parameter integer LEFT_W = 5
) (
    input  wire [330+LEFT_W:0] record,
    output wire [15:0]  seq,
    output wire [31:0]  deadline,
    output wire         panel_sel,
    output wire [LEFT_W-1:0] flits_left,
    output wire [7:0]   consumers
);
    assign seq        = record[280:265];
    assign deadline   = record[312:281];
    assign panel_sel  = record[264];
    assign flits_left = record[312+LEFT_W:313];
    assign consumers  = record[320+LEFT_W:313+LEFT_W];
endmodule

// 0. Oldest packed flit.
module score_fcfs #(
    parameter integer LEFT_W = 5
) (
    input  wire [330+LEFT_W:0] record,
    output wire [42+LEFT_W:0]  score
);
    wire [15:0] seq;
    wire [31:0] deadline;
    wire        panel_sel;
    wire [LEFT_W-1:0] flits_left;
    wire [7:0]  consumers;
    record_fields #(.LEFT_W(LEFT_W)) u_fields (record, seq, deadline, panel_sel, flits_left, consumers);
    assign score = {32'd0, seq};
endmodule

// 1. Earliest deadline, then packing order.
module score_edf #(
    parameter integer LEFT_W = 5
) (
    input  wire [330+LEFT_W:0] record,
    output wire [42+LEFT_W:0]  score
);
    wire [15:0] seq;
    wire [31:0] deadline;
    wire        panel_sel;
    wire [LEFT_W-1:0] flits_left;
    wire [7:0]  consumers;
    record_fields #(.LEFT_W(LEFT_W)) u_fields (record, seq, deadline, panel_sel, flits_left, consumers);
    assign score = {deadline, seq};
endmodule

// 2. Deadline, then fewest flits left, then packing order.
// The low 16 bits are flits_left[4:0] and seq[10:0].
module score_firing #(
    parameter integer LEFT_W = 5
) (
    input  wire [330+LEFT_W:0] record,
    output wire [42+LEFT_W:0]  score
);
    wire [15:0] seq;
    wire [31:0] deadline;
    wire        panel_sel;
    wire [LEFT_W-1:0] flits_left;
    wire [7:0]  consumers;
    record_fields #(.LEFT_W(LEFT_W)) u_fields (record, seq, deadline, panel_sel, flits_left, consumers);
    assign score = {deadline, flits_left, seq[10:0]};
endmodule

// 3. Deadline, then panel A before panel B, then more consumers,
//    then fewest flits left. The low two sequence bits break a full tie.
module score_shared #(
    parameter integer LEFT_W = 5
) (
    input  wire [330+LEFT_W:0] record,
    output wire [42+LEFT_W:0]  score
);
    wire [15:0] seq;
    wire [31:0] deadline;
    wire        panel_sel;
    wire [LEFT_W-1:0] flits_left;
    wire [7:0]  consumers;
    record_fields #(.LEFT_W(LEFT_W)) u_fields (record, seq, deadline, panel_sel, flits_left, consumers);
    assign score = {deadline, panel_sel, ~consumers, flits_left, seq[1:0]};
endmodule

// 4. Deadline, then most flits still left, then packing order.
// The low 16 bits are the inverted flits_left[4:0] and seq[10:0].
module score_row #(
    parameter integer LEFT_W = 5
) (
    input  wire [330+LEFT_W:0] record,
    output wire [42+LEFT_W:0]  score
);
    wire [15:0] seq;
    wire [31:0] deadline;
    wire        panel_sel;
    wire [LEFT_W-1:0] flits_left;
    wire [7:0]  consumers;
    record_fields #(.LEFT_W(LEFT_W)) u_fields (record, seq, deadline, panel_sel, flits_left, consumers);
    assign score = {deadline, ~flits_left, seq[10:0]};
endmodule

// One score on the Ready record. POLICY picks which chip this is.
module score_link #(
    parameter integer POLICY = 1,
    parameter integer LEFT_W = 5
) (
    input  wire [330+LEFT_W:0] record,
    output wire [42+LEFT_W:0]  score
);
    generate
        if (POLICY == 0) begin : g_fcfs
            score_fcfs #(.LEFT_W(LEFT_W)) u_score (record, score);
        end else if (POLICY == 2) begin : g_firing
            score_firing #(.LEFT_W(LEFT_W)) u_score (record, score);
        end else if (POLICY == 3) begin : g_shared
            score_shared #(.LEFT_W(LEFT_W)) u_score (record, score);
        end else if (POLICY == 4) begin : g_row
            score_row #(.LEFT_W(LEFT_W)) u_score (record, score);
        end else begin : g_edf
            score_edf #(.LEFT_W(LEFT_W)) u_score (record, score);
        end
    endgenerate
endmodule

`default_nettype wire
