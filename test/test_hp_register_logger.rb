# frozen_string_literal: true

# Run with: ruby test/test_hp_register_logger.rb
# No hardware and no other file of the controller is needed.

require 'test/unit'
require_relative '../lib/boiler_controller/hp_base'

# The logger of the heat pump registers of unknown meaning: it logs their
# changes with what the fan and the compressor are doing, and it must never
# disturb the controller.
class TestHPRegisterLogger < Test::Unit::TestCase
  FAN = 4
  COMPRESSOR = 1

  # The heat pump as the logger reads it
  class FakeHeatPump
    attr_reader :reads

    def initialize(readable)
      @readable = readable
      @registers = Hash.new(0)
      @reads = []
    end

    def []=(type, address, value)
      @registers[[type, address]] = value
    end

    %w[discrete_inputs coils input_registers holding_registers].each do |type|
      define_method("read_#{type}") do |start, count|
        @reads << [type, start, count]
        raise 'illegal data address' unless @readable.cover?(start) && @readable.cover?(start + count - 1)

        Array.new(count) { |index| @registers[[type, start + index]] }
      end
    end
  end

  def setup
    @config = {
      hp_register_log_enabled: true,
      hp_register_log_blocks: [['discrete_inputs', 0, 125], ['input_registers', 35, 2]],
      hp_fan_rpm_addr: FAN, hp_fan_rpm_multiplier: 10, hp_compressor_rpm_addr: COMPRESSOR,
      hp_current_consumption_addr: 3, hp_current_consumption_multiplier: 100,
      hp_defrost_temp_addr: 5, hp_suction_temp_addr: 8,
      hp_outgoing_water_temp_addr: 9, hp_return_water_temp_addr: 0
    }
    @heatpump = FakeHeatPump.new(0..124)
    @heatpump['input_registers', FAN] = 68
    @heatpump['input_registers', COMPRESSOR] = 66
    @heatpump['input_registers', 5] = 65_531
    @lines = []
    @logger = HPBase::RegisterChangeLogger.new(Mutex.new, @heatpump, @config,
                                               ->(line) { @lines << line })
  end

  def poll(times = 1)
    times.times { @logger.poll }
  end

  test 'A change is logged with what the fan and the compressor are doing' do
    @heatpump['discrete_inputs', 3] = 1
    poll
    assert_equal ['first read DI0-DI124, not zero: DI3=1', 'first read IR35-IR36, not zero: none'],
                 @lines

    # The fan stops while the compressor runs, and a bit follows
    @lines.clear
    @heatpump['input_registers', FAN] = 0
    @heatpump['input_registers', COMPRESSOR] = 50
    @heatpump['discrete_inputs', 17] = 1
    poll
    assert_equal ['phase=compressor_only fan=0 comp=50 power=0 defrost=-5 suction=0 out=0 ret=0 ' \
                  '| phase:running>compressor_only | DI17:0>1'], @lines

    # Nothing is logged while nothing changes
    @lines.clear
    poll(3)
    assert_empty @lines
  end

  test 'Nothing is read while the logger is disabled in the configuration' do
    @config[:hp_register_log_enabled] = false
    poll(3)
    assert_empty @heatpump.reads
    assert_empty @lines

    @config[:hp_register_log_enabled] = true
    poll
    assert !@heatpump.reads.empty?
  end

  test 'Registers the heat pump refuses are given up and the rest is still logged' do
    @config[:hp_register_log_blocks] = [['discrete_inputs', 0, 125], ['discrete_inputs', 125, 1]]

    assert_nothing_raised { poll(5) }
    refusals = @lines.grep(/not read/)
    assert_equal 3, refusals.size
    assert_equal '["discrete_inputs", 125, 1] not read, given up: RuntimeError: illegal data address',
                 refusals.last

    # The refused address is no longer asked for
    @heatpump.reads.clear
    @lines.clear
    @heatpump['discrete_inputs', 124] = 1
    poll
    assert_equal [['input_registers', 0, 10], ['discrete_inputs', 0, 125]], @heatpump.reads
    assert_equal 1, @lines.size
    assert_match(/\| DI124:0>1$/, @lines.first)
  end

  test 'A register that keeps taking new values is no longer logged, a state is' do
    poll

    # Register 35 is a measurement, register 36 switches between two values
    changes = (1..11).map do |value|
      @lines.clear
      @heatpump['input_registers', 35] = 100 + value
      @heatpump['input_registers', 36] = value % 2
      poll
      @lines.first.split(' | ').drop(1)
    end

    assert_equal ['IR35:0>101', 'IR36:0>1'], changes[0]
    assert_equal ['IR35:106>107', 'IR36:0>1'], changes[6]
    assert_equal ['IR35 takes more than 8 values, no longer logged', 'IR36:1>0'], changes[7]
    assert_equal ['IR36:0>1'], changes[8]
    assert_equal ['IR36:1>0'], changes[9]
  end
end
