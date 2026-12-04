# frozen_string_literal: true

# Stands in for the serialport gem where it is not installed: the tests
# never open the serial bus
class SerialPort; end
