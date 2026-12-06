# frozen_string_literal: true

require '/usr/local/lib/boiler_controller/hp_base'
require 'rmodbus'

# class of the Heat Pump
class HeatPump
  # defrost_detector: tells what the heat pump is doing, see
  # HPBase::DefrostDetector
  attr_reader :mode, :defrost_detector

  # What the defrost detector is given: the config keys of the input register
  # address and of its multiplier. The first four are what it works from, the
  # rest is only logged with the changes of the phase.
  PHASE_READINGS = {
    fan: %i[hp_fan_rpm_addr hp_fan_rpm_multiplier],
    comp: %i[hp_compressor_rpm_addr hp_compressor_rpm_multiplier],
    out: %i[hp_outgoing_water_temp_addr],
    ret: %i[hp_return_water_temp_addr],
    pump: %i[hp_water_pump_rpm_addr hp_water_pump_rpm_multiplier],
    power: %i[hp_current_consumption_addr hp_current_consumption_multiplier],
    defrost: %i[hp_defrost_temp_addr]
  }.freeze

  DEFAULT_PHASE_POLL_PERIOD = 5

  def initialize(config)
    @logger = config.logger.app_logger
    @heating_logger = config.logger.heating_logger
    @config = config

    @modbus = \
      ModBus::RTUClient.new(@config[:hp_modbus_serial_device],\
                            @config[:hp_modbus_speed],\
                            { data_bits: @config[:hp_modbus_data_bits],\
                              parity: @config[:hp_modbus_parity],\
                              stop_bits: @config[:hp_modbus_stop_bits] })
    @hp_device = @modbus.with_slave(@config[:hp_modbus_slave_addr])

    @busmutex = Mutex.new

    @mode = :heating
    @logger = config.logger.app_logger

    @heating_targettemp = 20

    create_sensors

    @defrost_detector = HPBase::DefrostDetector.new(@config, ->(line) { @logger.info(line) })

    # start_discrete_inputs_logger_thread
    start_register_logger_thread
  end

  # Starts following what the heat pump is doing. The relay is the one
  # switching the heat pump on and off.
  def start_phase_detection(relay)
    # Its own access to the heat pump: a read is not repeated when the heat
    # pump does not answer, so the detection never holds the bus for long
    device = @modbus.with_slave(@config[:hp_modbus_slave_addr])
    device.read_retries = 1
    @logger.info('HP phase detection started')

    Thread.new do
      while @config.shutdown_reason == Globals::NO_SHUTDOWN
        @defrost_detector.update(relay.on?, phase_readings(device))
        period = @config[:hp_phase_poll_period]
        sleep period.is_a?(Numeric) && period.positive? ? period : DEFAULT_PHASE_POLL_PERIOD
      end
    rescue StandardError => e
      # An exception leaving a thread would abort the controller
      @logger.error("HP phase detection stopped: #{e.inspect}")
      # A detector that is not updated any more must not tell a phase
      @defrost_detector = HPBase::DefrostDetector.new(@config)
    end
  end

  def forward_temp
    @forward_temp_sensor.value
  end

  def return_temp
    @return_sensor.value
  end

  def discahrge_temp
    @discahrge_sensor.value
  end

  def defrost_temp
    @defrost_sensor.value
  end

  def outdoor_air_temp
    @outdoor_air_sensor.value
  end

  def suction_temp
    @suction_sensor.value
  end

  def exchanger_temp
    @exchanger_sensor.value
  end

  def pump_rpm
    @waterpump_rpm_sensor.value
  end

  def compressor_rpm
    @compressor_rpm_sensor.value
  end

  def fan_rpm
    @fan_rpm_sensor.value
  end

  def power
    @power_sensor.value
  end

  def mode=(new_mode)
    @mode = new_mode
    @busmutex.synchronize { @hp_device.holding_registers[@config[:hp_operating_mode_addr]] = new_mode }
  end

  # Heating target temp
  def heating_targettemp=(new_targettemp)
    return if up_to_nearest_five((new_targettemp.round(1) * 10).round(0)) == @heating_targettemp

    @heating_targettemp = up_to_nearest_five((new_targettemp.round(1) * 10).round(0))
    @logger.debug("Setting HP target watertemp to #{@heating_targettemp/10.0}")
    @busmutex.synchronize\
     { @hp_device.holding_registers[@config[:hp_heating_zone1_setpoint_addr]] = @heating_targettemp }
  end

  def heating_targettemp
    @heating_targettemp / 10.0
  end

  private

  def up_to_nearest_five(num)
    return num if (num % 5).zero?

    rounded = num.round(-1)
    rounded > num ? rounded : rounded + 5
  end

  def create_sensors
    @forward_temp_sensor = HPBase::HPSensor.new(@busmutex,
                                                { hp_device: @hp_device, name: 'HP Forward temp',
                                                  register_address: @config[:hp_outgoing_water_temp_addr],
                                                  register_type: :input, config: @config })

    @waterpump_rpm_sensor = HPBase::HPSensor.new(@busmutex,
                                                 { hp_device: @hp_device, name: 'HP Waterpump RPM',
                                                   register_address: @config[:hp_water_pump_rpm_addr],
                                                   register_type: :input, config: @config,
                                                   multiplier: @config[:hp_water_pump_rpm_multiplier] })

    @compressor_rpm_sensor = HPBase::HPSensor.new(@busmutex,
                                                  { hp_device: @hp_device, name: 'HP Compressor RPM',
                                                    register_address: @config[:hp_compressor_rpm_addr],
                                                    register_type: :input, config: @config,
                                                    multiplier: @config[:hp_compressor_rpm_multiplier] })

    @power_sensor = HPBase::HPSensor.new(@busmutex,
                                         { hp_device: @hp_device, name: 'HP Current Power Consumed',
                                           register_address: @config[:hp_current_consumption_addr],
                                           register_type: :input, config: @config,
                                           multiplier: @config[:hp_current_consumption_multiplier] })

    @fan_rpm_sensor = HPBase::HPSensor.new(@busmutex,
                                           { hp_device: @hp_device, name: 'HP Fan RPM',
                                             register_address: @config[:hp_fan_rpm_addr],
                                             register_type: :input, config: @config,
                                             multiplier: @config[:hp_fan_rpm_multiplier] })

    @return_sensor = HPBase::HPSensor.new(@busmutex,
                                          { hp_device: @hp_device, name: 'HP Return temp',
                                            register_address: @config[:hp_return_water_temp_addr],
                                            register_type: :input, config: @config })

    @discahrge_sensor = HPBase::HPSensor.new(@busmutex,
                                             { hp_device: @hp_device, name: 'HP Discharge temp',
                                               register_address: @config[:hp_discharge_temperature_addr],
                                               register_type: :input, config: @config })

    @defrost_sensor = HPBase::HPSensor.new(@busmutex,
                                           { hp_device: @hp_device, name: 'HP Defrost temp',
                                             register_address: @config[:hp_defrost_temp_addr],
                                             register_type: :input, config: @config })

    @outdoor_air_sensor = HPBase::HPSensor.new(@busmutex,
                                               { hp_device: @hp_device, name: 'HP Outdoor air temp',
                                                 register_address: @config[:hp_outdoor_air_temp_addr],
                                                 register_type: :input, config: @config })

    @suction_sensor = HPBase::HPSensor.new(@busmutex,
                                           { hp_device: @hp_device, name: 'HP Suction temp',
                                             register_address: @config[:hp_suction_temp_addr],
                                             register_type: :input, config: @config })

    @exchanger_sensor = HPBase::HPSensor.new(@busmutex,
                                             { hp_device: @hp_device, name: 'HP Heat Exchanger temp',
                                               register_address: @config[:hp_heat_exchanger_temp_addr],
                                               register_type: :input, config: @config })
  end

  # What the defrost detector needs, read in one request so that the values
  # belong to the same moment. Returns nil if the heat pump cannot be read.
  def phase_readings(device)
    addresses = PHASE_READINGS.values.map { |address, _multiplier| @config[address] }
    first = addresses.min
    raw = @busmutex.synchronize { device.read_input_registers(first, addresses.max - first + 1) }
    @phase_read_failed = false
    PHASE_READINGS.to_h do |name, (address, multiplier)|
      value = raw[@config[address] - first]
      value -= 65_536 if value >= 32_768
      [name, value * ((multiplier && @config[multiplier]) || 1)]
    end
  rescue StandardError => e
    # Logged once for a row of failed reads
    @logger.error("HP phase detection cannot read the heat pump: #{e.inspect}") unless @phase_read_failed
    @phase_read_failed = true
    nil
  end

  def start_discrete_inputs_logger_thread
    Thread.new do
      direct_modbus = HPBase::ModbusDiscreteInputsLogger.new(@busmutex, @hp_device, @logger)
      @logger_timer = Globals::TimerSec.new(5, 'HP Discrete input logger timer')
      @logger_timer.reset
      while @config.shutdown_reason == Globals::NO_SHUTDOWN
        if @logger_timer.expired?
          @logger_timer.reset
          direct_modbus.log_all_discrete_inputs
        end
        sleep 1
      end
    end
  end

  # The logger of the registers of unknown meaning. It does something only
  # while it is enabled in the configuration.
  def start_register_logger_thread
    # Its own access to the heat pump: a read is not repeated when the heat
    # pump does not answer, so the logger never holds the bus for long
    device = @modbus.with_slave(@config[:hp_modbus_slave_addr])
    device.read_retries = 1
    register_logger = HPBase::RegisterChangeLogger.new(@busmutex, device, @config)

    Thread.new do
      while @config.shutdown_reason == Globals::NO_SHUTDOWN
        register_logger.poll
        sleep HPBase::RegisterChangeLogger::PERIOD
      end
    rescue StandardError => e
      # An exception leaving a thread would abort the controller
      @logger.error("HP register logger stopped: #{e.inspect}")
    end
  end
end
