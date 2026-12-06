# AX7020 J11 expansion, Bank 35 at 3.3 V. Ground is on J11 pin 1.
# Verified against the ALINX AX7020 user manual, section 7.5.
set_property PACKAGE_PIN F20 [get_ports ber_data] ;# J11 pin 5
set_property PACKAGE_PIN G20 [get_ports ber_sck]  ;# J11 pin 7
set_property PACKAGE_PIN H18 [get_ports ber_nss]  ;# J11 pin 9
set_property IOSTANDARD LVCMOS33 [get_ports {ber_data ber_sck ber_nss}]
set_property DRIVE 8 [get_ports {ber_data ber_sck ber_nss}]
set_property SLEW SLOW [get_ports {ber_data ber_sck ber_nss}]
