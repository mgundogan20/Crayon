// Latencies of the Floating-Point IPs in clocks (Maximum_Latency, set by
// FPGA/create_ip.tcl; Vivado prints them as "IP <name> latency <n>"). The tagged
// variants (*_tagged) have the same latencies as the plain ones. A result is
// valid LATENCY clocks after the clock that samples the operands.
// `include'd inside a module. Change together with create_ip.tcl.
localparam integer ADD_LATENCY          = 12;   // float_add_subtract(_tagged)
localparam integer MULTIPLY_LATENCY     = 8;    // float_multiply(_tagged)
localparam integer DIVIDE_LATENCY       = 28;   // float_divide(_tagged)
localparam integer SQUARE_ROOT_LATENCY  = 28;   // float_square_root(_tagged)
localparam integer FROM_INTEGER_LATENCY = 6;    // float_from_integer(_tagged)
