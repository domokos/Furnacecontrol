# frozen_string_literal: true

require_relative 'globals'

module HPBase
  # Round a water temperature up to the 0.5 C grid the heat pump accepts
  def self.round_target(temp)
    tenths = (temp.round(1) * 10).round(0)
    return tenths / 10.0 if (tenths % 5).zero?

    rounded = tenths.round(-1)
    (rounded > tenths ? rounded : rounded + 5) / 10.0
  end

  # Direct Discrete inputs logger
  class ModbusDiscreteInputsLogger
    def initialize(busmutex, hp_device, logger)
      @busmutex = busmutex
      @hp_device = hp_device
      @logger = logger
      @inputs = []
    end

    def log_all_discrete_inputs
      @busmutex.synchronize { @inputs.push(@hp_device.discrete_inputs[0..34]) }
      @inputs.shift if @inputs.size > 15
      @logger.debug('Logging disrete inputs:')
      0.upto(@inputs.size - 1) { |i| @logger.debug("item: #{@inputs[i].join(',')}") }
    end
  end

  # The class of the HP value sensor
  class HPSensor
    attr_reader :name, :slave_address
    attr_accessor :mock_value

    DEFAULT_VALUE = 0

    def initialize(busmutex, param)
      @busmutex = busmutex
      @hp_device = param[:hp_device]
      @logger = param[:config].logger.app_logger
      @config = param[:config]
      @name = param[:name]
      @register_address = param[:register_address]
      @register_type = param[:register_type]
      @multiplier = param[:multiplier].nil? ? 1 : param[:multiplier]
      @signed = param[:signed].nil? || param[:signed] ? true : false

      @value_reader_mutex = Mutex.new

      @delay_timer = Globals::TimerSec.new(@config[:hp_bus_values_read_period],
                                           "HP value Sensor Delay timer: #{@name}")

      # Perform initial value read
      @delay_timer.reset
      initial_value = read_value(true)
      @lastvalue = initial_value.nil? ? DEFAULT_VALUE : initial_value
    end

    def value
      @value_reader_mutex.synchronize do
        if @delay_timer.expired?
          value_tmp = read_value
          @lastvalue = value_tmp
          @delay_timer.reset
        end
      end
      @lastvalue
    end

    private

    def to_signed16(num)
      # length = 16 # in bits
      mid = 32_768 # 2**(length - 1)
      max_unsigned = 65_536 # 2**length
      num >= mid ? num - max_unsigned : num
    end

    def read_value(dontcatchexception = false)
      val = 0
      case @register_type
      when :input
        @busmutex.synchronize { val = @hp_device.input_registers[@register_address].first }
        @signed ? to_signed16(val) * @multiplier : val * @multiplier
      when :holding
        @busmutex.synchronize { val = @hp_device.holding_registers[@register_address].first }
        @signed ? to_signed16(val) * @multiplier : val * @multiplier
      end
    rescue StandardError => e
      # Log the messaging error
      @logger.fatal('Unrecoverable communication error on HP modbus '\
        "reading #{@name}")
      @logger.fatal("Exception caught in main block: #{e.inspect}")
      @logger.fatal("Exception backtrace: #{e.backtrace.join("\n")}")
      raise e if dontcatchexception

      # Signal the main thread for fatal error shutdown
      @config.shutdown_reason = Globals::FATAL_SHUTDOWN
      @logger.fatal('Shutting down controller')
      @lastvalue
    end
    # End of Class definition HPvalueSensor
  end

  # Looks for a heat pump register that tells the heat pump is defrosting.
  # It logs every change of the registers listed in the configuration, whose
  # meaning is not known, together with what the fan and the compressor are
  # doing at that moment.
  # It is a diagnostic: a failing read is logged and never raised, and
  # registers that cannot be read are given up.
  class RegisterChangeLogger
    LOGFILE = '/var/log/boiler_controller/boiler_hp_registers.log'

    # Seconds between two passes over the registers
    PERIOD = 5

    # A block of registers is given up after this many failed reads in a row
    MAX_FAILURES = 3

    # A register taking more different values than this is a measurement and
    # not a state: logging it would only flood the log
    MAX_STATES = 8

    PREFIXES = { 'discrete_inputs' => 'DI', 'coils' => 'C',
                 'input_registers' => 'IR', 'holding_registers' => 'HR' }.freeze

    # What is logged with every change: the config keys of the input register
    # address and of its multiplier
    STATE = {
      fan: %i[hp_fan_rpm_addr hp_fan_rpm_multiplier],
      comp: %i[hp_compressor_rpm_addr hp_compressor_rpm_multiplier],
      power: %i[hp_current_consumption_addr hp_current_consumption_multiplier],
      defrost: %i[hp_defrost_temp_addr],
      suction: %i[hp_suction_temp_addr],
      out: %i[hp_outgoing_water_temp_addr],
      ret: %i[hp_return_water_temp_addr]
    }.freeze

    # output: called with every line instead of writing the log file
    def initialize(busmutex, hp_device, config, output = nil)
      @busmutex = busmutex
      @hp_device = hp_device
      @config = config
      @output = output
      reset
    end

    # One pass over the registers while the logger is enabled in the
    # configuration. Disabling and enabling it starts it afresh.
    def poll
      return reset unless @config[:hp_register_log_enabled]

      state = read_state
      return if state.nil?

      phase = phase_of(state)
      changes = []
      changes << "phase:#{@phase}>#{phase}" if @phase && @phase != phase
      @phase = phase
      Array(@config[:hp_register_log_blocks]).each { |block| changes.concat(changes_in(block)) }
      return if changes.empty?

      readings = state.map { |name, value| "#{name}=#{value}" }.join(' ')
      write("phase=#{phase} #{readings} | #{changes.join(' | ')}")
    end

    private

    def reset
      @values = {}
      @states = {}
      @failures = Hash.new(0)
      @phase = nil
    end

    # The values of a block of registers (type, first address, number of
    # addresses) or nil if the block cannot be read
    def read(block)
      return nil if @failures[block] >= MAX_FAILURES

      type, start, count = block
      PREFIXES.fetch(type)
      values = @busmutex.synchronize { @hp_device.public_send("read_#{type}", start, count) }
      @failures[block] = 0
      values.map { |value| value >= 32_768 ? value - 65_536 : value }
    rescue StandardError => e
      @failures[block] += 1
      given_up = @failures[block] >= MAX_FAILURES ? ', given up' : ''
      write("#{block.inspect} not read#{given_up}: #{e.class}: #{e.message}")
      nil
    end

    # What the heat pump is doing, read in one request
    def read_state
      addresses = STATE.values.map { |address, _multiplier| @config[address] }
      first = addresses.min
      raw = read(['input_registers', first, addresses.max - first + 1])
      return nil if raw.nil?

      STATE.to_h do |name, (address, multiplier)|
        [name, raw[@config[address] - first] * ((multiplier && @config[multiplier]) || 1)]
      end
    end

    def phase_of(state)
      if state[:fan].positive?
        state[:comp].positive? ? 'running' : 'fan_only'
      else
        state[:comp].positive? ? 'compressor_only' : 'stopped'
      end
    end

    def changes_in(block)
      values = read(block)
      return [] if values.nil?

      type, start = block
      named = values.each_with_index.map { |value, index| ["#{PREFIXES[type]}#{start + index}", value] }
      first_read = !@values.key?(named.first.first)
      changes = named.map { |name, value| change(name, value) }.compact
      if first_read
        set = named.reject { |_name, value| value.zero? }.map { |name, value| "#{name}=#{value}" }
        write("first read #{named.first.first}-#{named.last.first}, " \
              "not zero: #{set.empty? ? 'none' : set.join(' ')}")
      end
      changes
    end

    def change(name, value)
      old = @values[name]
      @values[name] = value
      return nil if old.nil? || old == value

      states = (@states[name] ||= [old])
      return nil if states.size > MAX_STATES

      states << value unless states.include?(value)
      return "#{name}:#{old}>#{value}" if states.size <= MAX_STATES

      "#{name} takes more than #{MAX_STATES} values, no longer logged"
    end

    def write(line)
      return @output.call(line) if @output

      @file ||= Logger.new(LOGFILE, 6, 1_000_000).tap do |file|
        file.formatter = proc { |_severity, time, _progname, text|
          "#{time.strftime('%Y-%m-%d %H:%M:%S')} #{text}\n"
        }
      end
      @file.info(line)
    end
  end

  # Follows what the heat pump is doing from its fan and compressor speed,
  # as the heat pump has no register telling that it is defrosting.
  #
  # The phases:
  #   :unknown     the heat pump could not be read
  #   :off         the heat pump relay is off
  #   :starting    the relay is on, the heat pump has not started yet
  #   :heating     the fan and the compressor are running
  #   :paused      the heat pump stopped by itself. This is how a defrost
  #                begins, but the heat pump also stops like this on its own
  #   :defrosting  the compressor runs against the stopped fan: it is certain
  #                now that the stop is a defrost
  #   :recovering  the compressor has started and the outgoing water is not
  #                yet warmer than the return water
  #
  # A defrost cannot be told from another stop when it begins: the compressor
  # only starts against the stopped fan about 50 seconds later.
  class DefrostDetector
    # Used for the settings missing from the configuration
    DEFAULTS = { hp_defrost_confirm_time: 30, hp_defrost_restart_time: 120,
                 hp_recovery_delta_t: 2.0, hp_recovery_max_time: 300,
                 hp_phase_stale_time: 20 }.freeze

    # since: when the current phase began
    # defrost_started: when the heat pump stopped for its last defrost
    # defrost_ended: when the last defrost was over, nil while it lasts
    attr_reader :phase, :since, :defrost_started, :defrost_ended

    # output: called with a line at every change of the phase
    # clock: only needs to respond to now
    def initialize(config, output = nil, clock = Time)
      @config = config
      @output = output
      @clock = clock
      @phase = :unknown
      @since = @clock.now
      @reading = @read_at = @reverse_since = @reverse_over_since = nil
      @defrost_started = @defrost_ended = nil
    end

    def defrosting?
      @phase == :defrosting
    end

    # The heat pump is producing heat
    def delivering_heat?
      %i[heating recovering].include?(@phase)
    end

    # The heat pump should be producing heat, but the water coming from it
    # is colder than in normal operation
    def disturbed?
      %i[paused defrosting recovering].include?(@phase)
    end

    # To be called regularly with the state of the heat pump relay and the
    # speed of the fan (:fan) and of the compressor (:comp) and the outgoing
    # (:out) and return (:ret) water temperatures read together, or with nil
    # if the heat pump could not be read
    def update(relay_on, reading)
      now = @clock.now
      @reading = reading
      return switched_off(now) unless relay_on
      return not_read(now) if reading.nil?

      @read_at = now
      fan = reading[:fan].positive?
      compressor = reading[:comp].positive?
      @reverse_since = compressor && !fan ? @reverse_since || now : nil

      enter(:starting, now) if %i[unknown off].include?(@phase)
      if @reverse_since && now - @reverse_since >= setting(:hp_defrost_confirm_time)
        defrost_certain(now)
      else
        follow(now, fan && compressor)
      end
    end

    private

    def setting(key)
      value = @config[key]
      value.is_a?(Numeric) ? value : DEFAULTS[key]
    end

    def switched_off(now)
      @reverse_since = @reverse_over_since = nil
      enter(:off, now)
    end

    def not_read(now)
      enter(:unknown, now) if @read_at.nil? || now - @read_at >= setting(:hp_phase_stale_time)
    end

    def defrost_certain(now)
      @reverse_over_since = nil
      return if @phase == :defrosting

      @defrost_started = @phase == :paused ? @since : @reverse_since
      @defrost_ended = nil
      enter(:defrosting, now)
    end

    def follow(now, running)
      case @phase
      when :starting, :paused
        enter(:recovering, now) if running
      when :heating
        enter(:paused, now) unless running
      when :defrosting
        defrost_ending(now, running)
      when :recovering
        recover(now, running)
      end
    end

    # The compressor no longer runs against the stopped fan. The heat pump
    # normally starts heating within a minute: if it does not, it is not
    # defrosting any more.
    def defrost_ending(now, running)
      @reverse_over_since ||= now
      if running
        @defrost_ended = now
        enter(:recovering, now)
      elsif now - @reverse_over_since >= setting(:hp_defrost_restart_time)
        @defrost_ended = @reverse_over_since
        enter(:paused, now)
      end
    end

    def recover(now, running)
      return enter(:paused, now) unless running

      warm = @reading[:out] - @reading[:ret] >= setting(:hp_recovery_delta_t)
      enter(:heating, now) if warm || now - @since >= setting(:hp_recovery_max_time)
    end

    def enter(phase, now)
      return if phase == @phase

      line = "HP phase: #{@phase} > #{phase} after #{(now - @since).round} s"
      line += " | #{@reading.map { |name, value| "#{name}=#{value}" }.join(' ')}" if @reading
      @phase = phase
      @since = now
      @reverse_over_since = nil
      @output&.call(line)
    end
  end
  # End of module HPBase
end
