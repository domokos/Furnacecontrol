# frozen_string_literal: true

require_relative 'sim_helper'

begin
  require 'serialport'
rescue LoadError
  $LOAD_PATH.unshift File.expand_path('stubs', __dir__)
end
require File.join(LIB_DIR, 'bus_device')

# Commanding a valve on the bus so that the command certainly reaches
# the device.
class TestSwitch < Test::Unit::TestCase
  DEVICE = 12
  REGISTER = 8

  # The devices on the bus: they remember what was written to them
  class FakeBus
    attr_reader :writes

    def initialize
      @registers = Hash.new(0)
      @writes = []
    end

    def send_message(address, opcode, parameter)
      register = parameter[0].ord
      if opcode == Buscomm::SET_REGISTER
        @writes << [address, register, parameter[1].ord]
        @registers[[address, register]] = parameter[1].ord
      end
      { Content: "\0" * Buscomm::PARAMETER_START +
                 @registers[[address, register]].chr }
    end
  end

  # What a bus device needs from its base
  class FakeBase
    attr_reader :config, :logger, :comm_interface

    def initialize(bus)
      @config = Sim::Config.new
      @logger = Sim::NullLogger.new
      @comm_interface = bus
    end

    def register_checker(_process, _object); end
  end

  def setup
    @bus = FakeBus.new
    @valve = BusDevice::Switch.new(FakeBase.new(@bus), 'Buffer valves', 'test',
                                   DEVICE, REGISTER, false)
    @bus.writes.clear
  end

  test 'A valve is written to its device even if it is believed to be in position already' do
    @valve.force(:off)
    assert_equal [[DEVICE, REGISTER, 0]], @bus.writes

    @valve.force(:on)
    @valve.force(:on)
    assert_equal [[DEVICE, REGISTER, 0], [DEVICE, REGISTER, 1],
                  [DEVICE, REGISTER, 1]], @bus.writes
    assert @valve.on?
  end

  test 'A command is not skipped while the valve is being checked' do
    checking = Queue.new
    checker = Thread.new do
      @valve.instance_variable_get(:@state_semaphore).synchronize do
        checking << true
        sleep 0.2
      end
    end
    checking.pop

    # The plain switch-on gives up while the check is in progress
    assert_equal false, @valve.on
    assert_empty @bus.writes

    # The forced command waits for the check and is carried out
    @valve.force(:on)
    assert_equal [[DEVICE, REGISTER, 1]], @bus.writes
    checker.join
  end
end
