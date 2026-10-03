# AX7020 J11 scope outputs.
#
# Existing project mapping:
#   scope_tx_bit -> J11 PIN3 -> FPGA F17
#   scope_rx_bit -> J11 PIN4 -> FPGA F16
# Each pin carries a 4 Mbit/s NRZ stream: QPSK sym[1] then sym[0],
# with 25 clocks per bit at the fixed 100 MHz design point.
#
# Both signals are registered symbol bit[0] values and remain stable between
# symbol events, making them easier to compare on a normal oscilloscope.
# Verify the physical J11 pinout and the bank VCCO is 3.3 V before probing.

set_property PACKAGE_PIN F17 [get_ports scope_tx_bit]
set_property PACKAGE_PIN F16 [get_ports scope_rx_bit]

set_property IOSTANDARD LVCMOS33 [get_ports {scope_tx_bit scope_rx_bit}]
set_property DRIVE 8 [get_ports {scope_tx_bit scope_rx_bit}]
set_property SLEW SLOW [get_ports {scope_tx_bit scope_rx_bit}]
