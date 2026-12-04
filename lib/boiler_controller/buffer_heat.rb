# frozen_string_literal: true

require_relative 'globals'
require_relative 'hp_base'
require_relative 'buffer_sm'

# Class of the buffer heater
class BufferHeat
  attr_reader :forward_sensor, :upper_sensor, :buf_output_sensor, :return_sensor,
              :hw_sensor, :heat_return_sensor,
              :hw_valve, :bufferbypass_valve, :boiler_path_valve,
              :heater_relay, :hp_relay, :heatpump, :hp_outputs_power,
              :hydr_shift_pump, :hw_pump,
              :hw_wiper, :heat_wiper,
              :logger, :config,
              :heater_relax_timer,
              :target_temp, :heat_source,
              :hw_boiler_assist, :boiler_used_for_hw
  attr_accessor :prev_sm_state

  # The positions of the three-way valves for each purpose.
  # With all valves off the gas boiler and the buffer are bypassed.
  RELAY_CONFIGS = {
    # The heat pump feeds the heating circuits directly
    hpdirect: { hw: :off, buffer: :off, boiler_path: :off },
    # Through the gas boiler into the buffer, heating is fed from the buffer
    buffer: { hw: :off, buffer: :on, boiler_path: :on },
    # The heat pump alone feeds the hot water tank
    hw: { hw: :on, buffer: :on, boiler_path: :off },
    # Through the gas boiler into the hot water tank
    hw_boiler: { hw: :on, buffer: :on, boiler_path: :on }
  }.freeze

  # The gas boiler stops HW production when it is told this tank temperature
  HW_WIPER_IDLE_TEMP = 65.0

  # Initialize the buffer taking its sensors and control valves
  def initialize(forward_sensor, upper_sensor, buf_output_sensor, return_sensor,
                 heat_return_sensor,
                 hw_sensor,
                 hw_valve, bufferbypass_valve,
                 heater_relay, hp_relay, hp_dhw_wiper,
                 hydr_shift_pump, hw_pump,
                 hw_wiper, heat_wiper,
                 config,
                 heatpump:, boiler_path_valve:,
                 clock: Time, sleeper: nil, threaded: true)

    # Buffer Sensors
    @forward_sensor = forward_sensor
    @upper_sensor = upper_sensor
    @buf_output_sensor = buf_output_sensor
    @return_sensor = return_sensor
    @heat_return_sensor = heat_return_sensor

    # HW_thermostat for filtered value
    @hw_sensor = hw_sensor

    # Valves
    @hw_valve = hw_valve
    @bufferbypass_valve = bufferbypass_valve
    @boiler_path_valve = boiler_path_valve

    # Pump, heat relay
    @heater_relay = heater_relay
    @hp_relay = hp_relay
    @hp_dhw_wiper = hp_dhw_wiper
    @hydr_shift_pump = hydr_shift_pump
    @hw_pump = hw_pump

    @heatpump = heatpump

    # Time sources - replaced by simulated ones in tests
    @clock = clock
    @sleeper = sleeper || Kernel.method(:sleep)
    @threaded = threaded
    @control_active = false

    # Temp wipers
    @hw_wiper = hw_wiper
    @heat_wiper = heat_wiper

    # This one ensures that there is only one control thread running
    @control_mutex = Mutex.new

    # Copy the configuration
    @config = config
    @logger = config.logger.app_logger

    # This one signals the control thread to exit
    @stop_control = Mutex.new

    # This one is used to ensure atomicity of mode setting
    @modesetting_mutex = Mutex.new

    @control_log_rate_limiter = Globals::TimerSec.new(\
      @config[:buffer_control_log_period],
      'Buffer heater controller log timer', @clock\
    )
    @heater_log_rate_limiter = Globals::TimerSec.new(\
      @config[:buffer_heater_log_period],
      'Buffer heater log period timer', @clock\
    )

    # Create the state change relaxation timer
    @heater_relax_timer = Globals::TimerSec.new(\
      @config[:buffer_heater_state_change_relaxation_time],
      'Buffer heater state change relaxation timer', @clock\
    )

    # Set the initial state
    @mode = @prev_mode = :off
    @control_thread = nil
    @relay_state = nil
    @hp_outputs_power = false

    # The heat sources to use for heating: the heat pump alone (:hp)
    # or the heat pump together with the gas boiler (:combined)
    @heat_source = :hp

    # Hot water production state
    @hw_boiler_assist = false
    @boiler_hw_active = false
    @boiler_hw_suspended = false
    @boiler_used_for_hw = false
    @hp_cut_off = false

    @target_temp = 7.0
    @overshoot_required = false

    # Create the state machine of the buffer heater
    @buffer_sm = BufferStates::BufferSM.new(self)

    @buffer_sm.init

    @forward_temp = @forward_sensor.temp
    @upper_temp = @upper_sensor.temp
    @heat_return_temp = @heat_return_sensor.temp
    @return_temp = @return_sensor.temp
    @delta_t = 0.0
  end

  # Update classes upon config_change
  def update_config_items
    @heater_relax_timer.timer = @config[:buffer_heater_state_change_relaxation_time]
    @control_log_rate_limiter.timer = @config[:buffer_control_log_period]
    @heater_log_rate_limiter.timer = @config[:buffer_heater_log_period]
  end

  # Set the operation mode of the buffer. This can take
  # the below values as a parameter:
  #
  # :floorheat, :radheat - The system is configured for heating. Heat is
  #         provided by the heat pump directly or by the heat pump and the
  #         gas boiler through the buffer. The logic actively decides
  #         what to do and how the valves/heating relays need to be configured
  #
  # :off - The system is configured for being turned off.
  #
  # :HW - The system is configured for HW production

  def mode=(new_mode)
    # Check validity of the parameter
    raise "Invalid mode parameter '#{new_mode}' passed to set_mode(mode)"\
          unless %i[floorheat radheat off HW].include? new_mode

    # Take action only if the mode is changing
    return if @mode == new_mode

    @logger.debug("Heater mode set. Got new mode: #{new_mode}")

    # Stop control if asked to do so
    if new_mode == :off
      stop_control_thread
      @prev_mode = @mode
      @mode = new_mode
      @mode_changed = true
      return
    end

    # Synchronize mode setting to the potentially running control thread
    @modesetting_mutex.synchronize do
      # Maintain a single level mode history and set the mode change flag
      @prev_mode = @mode
      @mode = new_mode
      @mode_changed = true
    end
    # of modesetting mutex sync

    # Start ontrol thread according to the new mode
    start_control_thread
  end
  # of set_mode

  # Set the required forward water temperature
  def set_target(new_target_temp, overshoot_required)
    @target_temp = new_target_temp
    @overshoot_required = overshoot_required
  end

  # Select the heat sources used for heating
  def heat_source=(new_source)
    raise "Invalid heat source '#{new_source}'"\
          unless %i[hp combined].include? new_source

    return if @heat_source == new_source

    @logger.info("Heat source changing: '#{@heat_source}' => '#{new_source}'")
    @heat_source = new_source
  end

  # Tell if the gas boiler should aid the heat pump in HW production.
  # Once the gas boiler has joined it stays for the rest of the HW run.
  def hw_boiler_assist=(assist)
    @hw_boiler_assist = assist ? true : false
  end

  def state
    @buffer_sm.current
  end

  # Heat is being delivered to the heating circuits
  def heat_available?
    @hp_outputs_power || @heater_relay.on? || @buffer_sm.current == :frombuffer
  end

  # Tells what the gas boiler was producing heat for, as the heat left in it
  # needs to be carried away when the demand ends:
  # :heating, :hw or :none if the gas boiler was not in use
  def boiler_residual_heat
    case @buffer_sm.current
    when :normal
      :heating
    when :hw
      @boiler_used_for_hw ? :hw : :none
    else
      :none
    end
  end

  # Configure the relays for a certain purpose.
  # This only manipulates the hydraulic circuit and never the heat
  # production: it is up to the caller to keep the water flowing through a
  # firing gas boiler or to stop it before the valves move.
  def set_relays(config)
    # Check validity of the parameter
    raise "Invalid relay config parameter '#{config}' passed to set_relays(config)"\
    unless RELAY_CONFIGS.key? config

    return :immediate if @relay_state == config

    @logger.info("Changing relay state: '#{@relay_state}' => '#{config}'")

    positions = RELAY_CONFIGS[config]
    switch_valve(@hw_valve, positions[:hw])
    switch_valve(@bufferbypass_valve, positions[:buffer])
    switch_valve(@boiler_path_valve, positions[:boiler_path])
    @relay_state = config

    @logger.debug('Waiting for relays to move into new position')

    # Wait until valve movement is complete
    wait @config[:three_way_movement_time]
    :delayed
  end

  # Wait for the given number of seconds
  def wait(seconds)
    @sleeper.call(seconds)
  end

  # Calculate limited boiler target watertemp taking overshoot into account
  def corrected_watertemp(watertemp)
    overshoot = @overshoot_required ? @config[:buffer_passthrough_overshoot] : 0
    if watertemp + overshoot < @config[:minimum_heating_watertemp]
      @config[:minimum_heating_watertemp]
    else
      watertemp + overshoot
    end
  end

  # The target given to both heat sources: rounded once so that
  # the heat pump and the gas boiler work towards the very same value
  def heating_target
    HPBase.round_target(corrected_watertemp(@target_temp))
  end

  # Give the same target to the gas boiler and to the heat pump.
  # The heat pump is limited to the maximum it is able to produce.
  def apply_heating_targets
    target = heating_target
    @heat_wiper.set_water_temp(target)
    @heatpump.heating_targettemp = [target, @config[:hp_max_watertemp]].min
  end

  # Start the gas boiler for heating: the valves first, then the pump and
  # only fire when water is flowing through the gas boiler
  def start_boiler_heating
    apply_heating_targets
    if @heater_relay.on?
      # The gas boiler was kept firing during HW production: do not stop
      # it. Only the HW valve turns back and both pumps run meanwhile so
      # the water keeps flowing through the gas boiler.
      @hydr_shift_pump.on
      set_relays(:buffer)
      @hw_pump.off
    else
      @hw_pump.off
      set_relays(:buffer)
      @hydr_shift_pump.on
      wait @config[:circulation_maintenance_delay]
      @heater_relay.on
    end
  end

  # Stop the gas boiler heating and keep the water flowing until it is safe.
  # Returns true if the gas boiler had to be stopped.
  def stop_boiler_heating
    return false if @heater_relay.off?

    @heater_relay.off
    wait @config[:circulation_maintenance_delay]
    true
  end

  # Start HW production of the gas boiler: the valves first, then the pump
  # and only then tell the gas boiler the real tank temperature
  def start_boiler_hw
    return if @boiler_hw_active

    @logger.info('Gas boiler joins HW production')
    if @heater_relay.on?
      # The gas boiler is firing for heating: do not stop it. Only the HW
      # valve turns and both pumps run meanwhile so the water keeps flowing
      # through the gas boiler.
      @hw_pump.on
      set_relays(:hw_boiler)
      @hydr_shift_pump.off
    else
      @hydr_shift_pump.off
      set_relays(:hw_boiler)
      @hw_pump.on
      wait @config[:circulation_maintenance_delay]
    end
    @hw_wiper.set_water_temp(@hw_sensor.temp)
    @boiler_hw_active = true
    @boiler_used_for_hw = true
  end

  # Stop HW production of the gas boiler by telling it that the tank is hot
  def stop_boiler_hw
    @hw_wiper.set_water_temp(HW_WIPER_IDLE_TEMP)
    @boiler_hw_active = false
  end

  # Housekeeping at the start of a HW run
  def begin_hw_run
    @boiler_used_for_hw = false
    @boiler_hw_suspended = false
    @hp_cut_off = false
  end

  # Housekeeping at the end of a HW run
  def end_hw_run
    stop_boiler_hw
    @boiler_hw_suspended = false
    @hp_cut_off = false
  end

  # Perform one cycle of the control loop
  def control_step
    # Make sure mode only changes outside of the block
    @modesetting_mutex.synchronize do
      # Update any objects that may use parameters from
      # the newly copied config
      update_config_items

      # Perform the actual periodic control loop actions
      if @mode_changed
        perform_mode_change
        @mode_changed = false
      else
        evaluate_heater_state_change
        update_states
      end
    end
  end

  private

  def switch_valve(valve, position)
    position == :on ? valve.on : valve.off
  end

  # Update internal states
  def update_states
    @hp_outputs_power = @heatpump.fan_rpm.positive? &&
                        @hp_relay.on?
  end

  # There is enough heat in the buffer to feed the heating from it
  def buffer_warm?
    @upper_sensor.temp > @target_temp - @config[:buffer_expiry_threshold]
  end

  #
  # Evaluate heating conditions and
  # set feed strategy
  # This routine only sets relays and heat switches no pumps
  # circulation is expected to be stable when called
  #
  def evaluate_heater_state_change
    @forward_temp = @forward_sensor.temp
    @upper_temp = @upper_sensor.temp
    @heat_return_temp = @heat_return_sensor.temp
    @return_temp = @return_sensor.temp
    @hw_temp = @hw_sensor.temp

    case @buffer_sm.current
    # Direct heating by the heat pump
    when :hpdirect
      # When it is too cold outside for the heat pump alone
      # then the gas boiler joins in and the buffer is cycled
      if @heat_source == :combined && @heater_relax_timer.expired?
        @logger.debug('Gas boiler is required for heating')
        start_buffer_cycle
      else
        set_relays(:hpdirect)
        @heatpump.heating_targettemp = corrected_watertemp(@target_temp)
      end

    # Evaluate Buffer Fill state
    when :normal
      # Normal - State change evaluation conditions

      # If the buffer is full - the forward temperature is above the
      # target - then start feeding from the buffer. The gas boiler is not
      # able to modulate its output low enough so without this it would
      # keep switching on and off.

      @delta_t = @forward_temp - @return_temp

      if (@forward_temp > heating_target + @config[:forward_above_target]) &&
         @heater_relax_timer.expired?
        @logger.debug('Overheating - buffer full.'\
                      ' State will change from buffer normal')
        @logger.debug('Decision: Feed from buffer')
        @buffer_sm.frombuffer

      # Buffer Fill - State maintenance operations
      # Keep both heat sources at the very same target
      else
        apply_heating_targets
        set_relays(:buffer)
      end

    # Evaluate feed from Buffer state
    when :frombuffer

      # Feeed from Buffer - State change evaluation conditions
      # If the buffer is empty: unable to provide at least the target temp
      # minus the hysteresis then it needs re-filling. This will ensure an
      # operation of filling the buffer with
      # target+@config[:buffer_passthrough_overshoot] and consuming until
      # target-@config[:buffer_expiry_threshold]. The effective hysteresis
      # is therefore
      # @config[:buffer_passthrough_overshoot]+@config[:buffer_expiry_threshold]

      @delta_t = @upper_temp - @heat_return_temp

      if @upper_temp < @target_temp - @config[:buffer_expiry_threshold] && \
         @heater_relax_timer.expired?
        @logger.debug('Buffer empty - state will change from buffer feed')
        # Once the heat of the buffer is used up continue with the
        # heat pump alone if the gas boiler is not required any more
        if @heat_source == :combined
          @logger.debug('Decision: normal')
          @buffer_sm.normal
        else
          @logger.debug('Decision: hpdirect')
          @buffer_sm.hpdirect
        end
      end
    # of exit criteria evaluation

    # HW state
    when :hw
      @delta_t = @forward_temp - @return_temp

      # The gas boiler may join in during the HW run
      start_boiler_hw if @hw_boiler_assist && !@boiler_used_for_hw

      if @boiler_used_for_hw
        control_boiler_assisted_hw
      else
        control_hp_only_hw
      end
    else
      @logger.debug('Unexpected state in '\
        "evaluate_heater_state_change: #{@buffer_sm.current}")
      raise 'Unexpected state in '\
            "evaluate_heater_state_change: #{@buffer_sm.current}"
    end

    feed_log
  end
  # of evaluate_heater_state_change

  # HW production by the heat pump alone
  def control_hp_only_hw
    if (@heatpump.return_temp > (@hw_temp + 2)) && @hp_outputs_power
      @hw_pump.on
      set_relays(:hw)
    else
      @hw_pump.off
      set_relays(:hw) if @hp_outputs_power
    end
  end

  # HW production by the heat pump and the gas boiler together.
  # The gas boiler is able to produce much hotter water than the
  # heat pump can take so the heat pump needs to be protected.
  def control_boiler_assisted_hw
    hp_temp = @heatpump.forward_temp
    cutoff_temp = @config[:hp_max_watertemp] - @config[:hp_hw_cutoff_margin]

    # Switch the heat pump off for the rest of the HW run
    # before the water gets too hot for it
    if !@hp_cut_off && hp_temp >= cutoff_temp
      @logger.info("HP outgoing water temp #{hp_temp} reached #{cutoff_temp}"\
                   ' - turning the heat pump off for the rest of the HW run')
      @hp_relay.off
      @hp_cut_off = true
    end

    # The post circulation of the heat pump may heat it up further
    # with the hot water of the gas boiler
    if @hp_cut_off
      if @boiler_hw_active && hp_temp >= @config[:hp_hw_hard_limit]
        @logger.warn("HP outgoing water temp #{hp_temp} reached the hard "\
                     "limit of #{@config[:hp_hw_hard_limit]} - suspending "\
                     'HW production of the gas boiler')
        # A gas boiler kept firing since heating must not carry on either
        @heater_relay.off
        stop_boiler_hw
        @boiler_hw_suspended = true
      elsif @boiler_hw_suspended && hp_temp < cutoff_temp
        @logger.info("HP outgoing water temp #{hp_temp} is below "\
                     "#{cutoff_temp} - resuming HW production of the gas boiler")
        @boiler_hw_suspended = false
        @boiler_hw_active = true
      end
    end

    # Let the gas boiler know the real temperature of the tank
    @hw_wiper.set_water_temp(@hw_temp) if @boiler_hw_active
  end

  # Start cycling the buffer with the gas boiler: either fill it or
  # feed from it based on the heat available in it
  def start_buffer_cycle
    if buffer_warm?
      @logger.debug('Setting heating to frombuffer')
      @buffer_sm.frombuffer
    else
      @logger.debug('Setting heating to normal')
      @buffer_sm.normal
    end
  end

  # Perform mode change of the boiler
  def perform_mode_change
    # :floorheat,:radheat,:off,:HW
    # @mode contains the new mode
    # @prev_mode contains the prevoius mode
    @logger.debug("Heater control mode changed, got new mode: #{@mode}")

    case @mode
    when :HW
      @buffer_sm.dhw
    when :floorheat, :radheat
      resume_heating
    else
      raise 'Invalid mode in perform_mode_change. Expecting either '\
              "':HW', ':radheat' or ':floorheat' got: '#{@mode}'"
    end
  end

  # Start or continue heating in the state appropriate
  # for the heat sources in use
  def resume_heating
    current = @buffer_sm.current
    after_hw = @prev_mode == :HW

    # A buffer cycle in progress just continues
    if %i[normal frombuffer].include? current
      @logger.debug("Continuing heating in #{current}")

    # Use up the heat left in the buffer by a cycle interrupted by HW
    elsif after_hw && @prev_sm_state == :frombuffer && buffer_warm?
      @logger.debug('Ending HW - resuming feeding from the buffer')
      @buffer_sm.frombuffer

    elsif @heat_source == :combined
      # Resume filling the buffer if it was interrupted by HW
      if after_hw && @prev_sm_state == :normal
        @logger.debug('Ending HW - resuming filling the buffer')
        @buffer_sm.normal
      else
        start_buffer_cycle
      end

    # Heat left in the buffer by a filling interrupted by HW
    elsif after_hw && @prev_sm_state == :normal && buffer_warm?
      @logger.debug('Ending HW - feeding from the buffer')
      @buffer_sm.frombuffer
    else
      @logger.debug('Setting heating to hpdirect')
      @buffer_sm.hpdirect
    end
  end

  # Control thread controlling functions
  # Start the control thread
  def start_control_thread
    # Without a control thread the owner drives control_step itself
    unless @threaded
      @control_active = true
      return
    end

    # This section is synchronized to the control mutex.
    # Only a single control thread may exist
    unless @control_mutex.try_lock
      @logger.debug('Heater thread active - '\
          'control mutex locked returning')
      return
    end

    # Set the stop thread signal inactive
    @stop_control.unlock if @stop_control.locked?

    # The controller thread
    @control_thread = Thread.new do
      Thread.current[:name] = 'Heater control'
      @logger.debug('Heater control thread created')

      # Loop until signalled to exit
      until @stop_control.locked?
        control_step
        sleep @config[:buffer_heat_control_loop_delay] unless\
            @stop_control.locked?
      end
      # Stop heat production of the boiler
      @logger.debug('Heater control turning off')
      @buffer_sm.turnoff
      @logger.debug('Heater control thread exiting')
    end
    # Of control Thread
  end
  # Of start_control_thread

  # Signal the control thread to stop
  def stop_control_thread
    @logger.debug('Heater stop_control_thread called')

    unless @threaded
      @buffer_sm.turnoff if @control_active
      @control_active = false
      return
    end

    # Only stop the control therad if it is alive
    return if !@control_mutex.locked? || @control_thread.nil?

    @logger.debug('Control thread running: signalling it to stop')

    # Signal control thread to exit
    @stop_control.lock

    # Wait for the thread to exit
    @logger.debug('Waiting control thread to exit')
    @control_thread.join

    @logger.debug('Unlocking control mutex')
    # Unlock the thread lock so a new call to start_control_thread
    # can create the control thread
    @control_mutex.unlock

    @logger.debug('Control thread stopped')
  end
  # of stop_control_thread

  # Feed logging
  def feed_log
    do_limited_logging = false
    if @heater_log_rate_limiter.expired?
      do_limited_logging = true
      @heater_log_rate_limiter.reset
    else
      do_limited_logging = false
    end

    @logger.trace('--------------------------------')
    @logger.trace("Relax timer active: #{@heater_relax_timer.sec_left}")\
    unless @heater_relax_timer.expired?
    @logger.trace("Relay state: #{@relay_state}")
    @logger.trace("SM state: #{@buffer_sm.current}")

    return unless do_limited_logging

    @logger.debug("Heater mode: #{@mode} heat source: #{@heat_source}")

    case @buffer_sm.current
    when :hpdirect
      @logger.debug('HP direct. Target: '\
        "#{corrected_watertemp(@target_temp).round(2)}")
      @logger.debug("HP forward temp: #{@heatpump.forward_temp}")
    when :normal
      @logger.debug("Normal. Target: #{heating_target}")
      @logger.debug("Forward temp: #{@forward_temp}")
      @logger.debug("Deviation: #{(heating_target - @forward_temp).round(2)}")
      @logger.debug("Buffer output temp: #{@upper_temp}")
      @logger.debug("Delta_t: #{@delta_t}")
    when :frombuffer
      @logger.debug("Target temp: #{@target_temp.round(2)}")
      @logger.debug("Feed from buffer. Buffer output temp: #{@upper_temp}")
      @logger.debug('Headroom: '\
                  "#{(@upper_temp - \
                  (@target_temp - @config[:buffer_expiry_threshold]))\
                  .round(2)}")
      @logger.debug("Delta_t: #{@delta_t}")
    when :hw
      @logger.debug("HW with gas boiler: #{@boiler_used_for_hw}"\
                    " boiler active: #{@boiler_hw_active}"\
                    " HP cut off: #{@hp_cut_off}")
      @logger.debug("Forward temp: #{@forward_temp}")
      @logger.debug("HP forward temp: #{@heatpump.forward_temp}")
      @logger.debug("Delta_t: #{@delta_t}")
    end
  end
end
# of class Bufferheat
