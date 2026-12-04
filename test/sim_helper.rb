# frozen_string_literal: true

# Simulation support for testing the heating logic without hardware.
#
# Every fake device writes what it does into one shared journal in plain
# words, so a test can read like a description of what the installation did.
# Time is simulated: waits return immediately and move the simulated clock.

require 'test/unit'
require 'logger'
require 'yaml'

LIB_DIR = File.expand_path('../lib/boiler_controller', __dir__)
CONFIG_FILE = File.expand_path('../etc/boiler_controller/boiler_controller.yml', __dir__)

require File.join(LIB_DIR, 'globals')
require File.join(LIB_DIR, 'hp_base')
require File.join(LIB_DIR, 'boiler_base')
require File.join(LIB_DIR, 'buffer_heat')

module Sim
  # The shipped configuration. Its keys are symbols, which newer Rubies
  # only load on request and older ones (as on the controller host) always.
  def self.load_config_file
    if YAML.respond_to?(:unsafe_load_file)
      YAML.unsafe_load_file(CONFIG_FILE)
    else
      YAML.load_file(CONFIG_FILE)
    end
  end

  # What the installation did, in the order it did it
  class Journal
    attr_reader :entries

    def initialize
      @entries = []
      @listeners = []
    end

    def record(text)
      @entries << text
      @listeners.each { |listener| listener.call(text) }
    end

    def on_record(&block)
      @listeners << block
    end

    def clear
      @entries.clear
    end
  end

  # A clock the test moves by hand
  class Clock
    def initialize
      @now = Time.at(1_700_000_000)
    end

    attr_reader :now

    def advance(seconds)
      @now += seconds
    end
  end

  # A logger that swallows everything
  class NullLogger
    %i[trace verbose debug warn error info fatal].each do |level|
      define_method(level) { |*_args| nil }
    end
  end

  # Stands in for the controller loggers
  class Loggers
    attr_reader :app_logger, :heating_logger

    def initialize
      @app_logger = NullLogger.new
      @heating_logger = NullLogger.new
    end
  end

  # The shipped configuration with test specific overrides
  class Config
    attr_reader :logger
    attr_accessor :shutdown_reason

    def initialize(overrides = {})
      @values = Sim.load_config_file.merge(overrides)
      @logger = Loggers.new
      @shutdown_reason = Globals::NO_SHUTDOWN
    end

    def [](key)
      @values[key]
    end

    def []=(key, value)
      @values[key] = value
    end
  end

  # A relay, pump or valve
  class Switch
    attr_reader :name, :state

    def initialize(name, journal, state = :off)
      @name = name
      @journal = journal
      @state = state
    end

    def on?
      @state == :on
    end

    def off?
      @state == :off
    end

    def on
      return if on?

      @state = :on
      @journal.record("#{@name} on")
    end

    def off
      return if off?

      @state = :off
      @journal.record("#{@name} off")
    end

    def delayed_off(delay = 2)
      return if off?

      @state = :off
      @journal.record("#{@name} off after #{delay} s")
    end

    # Every command sent to the device, including the ones not changing it
    def commands
      @commands ||= []
    end

    def force(new_state)
      commands << new_state
      new_state == :on ? on : off
    end
  end

  # A temperature sensor on the home bus
  class Sensor
    attr_accessor :temp

    def initialize(temp)
      @temp = temp
    end
  end

  # A wiper telling the gas boiler a temperature
  class Wiper
    attr_reader :temp_required

    def initialize(name, journal)
      @name = name
      @journal = journal
      @temp_required = nil
    end

    def set_water_temp(temp)
      return if temp == @temp_required

      @temp_required = temp
      @journal.record("#{@name} #{format('%.1f', temp)}")
    end

    def get_target
      @temp_required
    end
  end

  # The heat pump as seen over Modbus
  class HeatPump
    attr_accessor :forward_temp, :return_temp, :fan_rpm, :compressor_rpm

    def initialize(journal)
      @journal = journal
      @heating_targettemp = 20.0
      @forward_temp = 30.0
      @return_temp = 28.0
      @fan_rpm = 0
      @compressor_rpm = 0
    end

    def heating_targettemp=(temp)
      rounded = HPBase.round_target(temp)
      return if rounded == @heating_targettemp

      @heating_targettemp = rounded
      @journal.record("heat pump target #{format('%.1f', rounded)}")
    end

    attr_reader :heating_targettemp
  end

  # The buffer heater wired to simulated devices
  class Rig
    VALVES = ['hot water valve', 'buffer valves', 'boiler path valve'].freeze

    attr_reader :journal, :clock, :config, :buffer, :heatpump,
                :forward_sensor, :upper_sensor, :output_sensor,
                :return_sensor, :heat_return_sensor, :hw_sensor,
                :hw_valve, :buffer_valve, :boiler_valve,
                :gas_boiler, :hp_relay, :shift_pump, :hw_pump,
                :heat_wiper, :hw_wiper, :violations

    # Valve positions may be preset to simulate what is found at startup
    def initialize(config_overrides = {}, valves: {})
      @journal = Journal.new
      @clock = Clock.new
      @config = Config.new(config_overrides)
      @violations = []

      create_sensors
      create_switches(valves)
      @heat_wiper = Wiper.new('gas boiler heating target', @journal)
      @hw_wiper = Wiper.new('gas boiler hot water wiper', @journal)
      @heatpump = HeatPump.new(@journal)

      # The safety rules are checked after everything the installation does
      @journal.on_record { |event| check_safety(event) }

      @buffer = BufferHeat.new(
        @forward_sensor, @upper_sensor, @output_sensor, @return_sensor,
        @heat_return_sensor, @hw_sensor,
        @hw_valve, @buffer_valve,
        @gas_boiler, @hp_relay, nil,
        @shift_pump, @hw_pump,
        @hw_wiper, @heat_wiper,
        @config,
        heatpump: @heatpump, boiler_path_valve: @boiler_valve,
        clock: @clock, sleeper: method(:simulated_wait),
        threaded: false
      )
    end

    # The gas boiler is producing hot water: it is told a tank
    # temperature below the one that stops its HW production
    def boiler_makes_hot_water?
      !@hw_wiper.temp_required.nil? &&
        @hw_wiper.temp_required < BufferHeat::HW_WIPER_IDLE_TEMP
    end

    def boiler_firing?
      @gas_boiler.on? || boiler_makes_hot_water?
    end

    # Water is led through the gas boiler and a pump moves it
    def water_flows_through_boiler?
      @boiler_valve.on? && @buffer_valve.on? &&
        (@hw_valve.on? ? @hw_pump.on? : @shift_pump.on?)
    end

    # Run the control loop the given number of times
    def step(times = 1)
      times.times { @buffer.control_step }
    end

    # Let simulated time pass without the controller doing anything
    def advance(seconds)
      @clock.advance(seconds)
    end

    # Let the state change relaxation time pass
    def relax
      advance(@config[:buffer_heater_state_change_relaxation_time] + 1)
    end

    # Forget what happened so far and return what happens from now on
    def from_now
      @journal.clear
      @journal.entries
    end

    private

    def create_sensors
      @forward_sensor = Sensor.new(30.0)
      @upper_sensor = Sensor.new(25.0)
      @output_sensor = Sensor.new(30.0)
      @return_sensor = Sensor.new(28.0)
      @heat_return_sensor = Sensor.new(28.0)
      @hw_sensor = Sensor.new(45.0)
    end

    def create_switches(valves)
      @hw_valve = Switch.new('hot water valve', @journal,
                             valves.fetch(:hot_water, :off))
      @buffer_valve = Switch.new('buffer valves', @journal,
                                 valves.fetch(:buffer, :off))
      @boiler_valve = Switch.new('boiler path valve', @journal,
                                 valves.fetch(:boiler_path, :off))
      @gas_boiler = Switch.new('gas boiler', @journal)
      @hp_relay = Switch.new('heat pump', @journal)
      @shift_pump = Switch.new('shift pump', @journal)
      @hw_pump = Switch.new('hot water pump', @journal)
    end

    def simulated_wait(seconds)
      @journal.record("wait #{seconds} s")
      @clock.advance(seconds)
    end

    # The rules that must hold at every moment
    def check_safety(event)
      if @gas_boiler.on? && !water_flows_through_boiler?
        @violations << "gas boiler heats without water flow after '#{event}'"
      end

      if boiler_makes_hot_water? && !(@boiler_valve.on? && @buffer_valve.on? &&
                                      @hw_valve.on? && @hw_pump.on?)
        @violations << 'gas boiler makes hot water without water flow '\
                       "after '#{event}'"
      end

      # Only the hot water valve may turn while the gas boiler fires and
      # only with both pumps running
      if boiler_firing? && VALVES.any? { |valve| event.start_with?(valve) } &&
         !(event.start_with?('hot water valve') &&
           @shift_pump.on? && @hw_pump.on?)
        @violations << "'#{event}' while the gas boiler is firing"
      end

      return unless @heatpump.heating_targettemp > 60.0

      @violations << 'heat pump target above 60 C: '\
                     "#{@heatpump.heating_targettemp}"
    end
  end

  # Base class of the scenario tests: the safety rules must have been
  # kept throughout every scenario
  class TestCase < Test::Unit::TestCase
    def teardown
      return if @rig.nil?

      assert_empty @rig.violations, 'Safety rules were broken'
    end
  end
end
