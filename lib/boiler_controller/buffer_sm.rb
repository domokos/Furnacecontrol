# frozen_string_literal: true

require 'rubygems'
require 'finite_machine'

module BufferStates
  # The definition of the buffer heater state machine
  #
  # :off        - no heat production
  # :hpdirect   - the heat pump feeds the heating circuits directly,
  #               the gas boiler and the buffer are bypassed
  # :normal     - filling the buffer: heat pump and gas boiler in series
  # :frombuffer - heat sources off, heating fed from the buffer
  # :hw         - hot water production
  class BufferSM < FiniteMachine::Definition
    alias_target :buffer

    event :turnoff, to: :off
    event :hpdirect, to: :hpdirect
    event :normal, to: :normal
    event :frombuffer, to: :frombuffer
    event :dhw, to: :hw
    event :init, none: :off

    # Log state transitions and arm the state change relaxation timer
    on_before do |event|
      buffer.logger.debug('Bufferheater state change from '\
                        "#{event.from} to #{event.to}")
      buffer.prev_sm_state = event.from
      buffer.heater_relax_timer.reset
    end

    # On turning off the controller will take care of pumps
    # - Turn off the heat pump
    # - Turn off the gas boiler
    on_enter(:off) do |event|
      buffer.hp_relay.off if buffer.hp_relay.on?
      if event.name == :init
        buffer.logger.debug('Bufferheater initializing')
        buffer.stop_boiler_hw
        buffer.heater_relay.off if buffer.heater_relay.on?
        buffer.set_relays(:hpdirect)
      else
        buffer.logger.debug('Bufferheater turning off')
        buffer.logger.debug('Heater relay already off') unless\
          buffer.stop_boiler_heating
      end
    end
    # of enter off action

    # On entering direct heating by the heat pump
    # - Make sure the gas boiler is off
    # - move the valves to bypass the gas boiler and the buffer
    # - start the heat pump
    on_enter(:hpdirect) do
      buffer.logger.debug('Activating hpdirect state')
      buffer.stop_boiler_heating
      buffer.hw_pump.off if buffer.hw_pump.on?
      buffer.hydr_shift_pump.off if buffer.hydr_shift_pump.on?
      buffer.heat_wiper.set_water_temp(\
        buffer.corrected_watertemp(buffer.target_temp)
      )
      buffer.wait buffer.config[:circulation_maintenance_delay] \
        if buffer.set_relays(:hpdirect) == :immediate
      buffer.hp_relay.on
    end
    # of enter hpdirect action

    # On entering buffer filling
    # - Turn off HW production
    # - start the gas boiler with water flowing through it, or take it
    #   over without stopping if it was kept firing during HW production
    # - start the heat pump
    on_enter(:normal) do
      buffer.logger.debug('Activating normal state')
      buffer.start_boiler_heating
      buffer.hp_relay.on
    end
    # of enter normal action

    # On entering heating from buffer
    # - Turn off both heat sources
    # - feed the heating circuits from the buffer
    on_enter(:frombuffer) do
      buffer.logger.debug('Activating frombuffer state')
      buffer.hp_relay.off if buffer.hp_relay.on?
      # Waits for the boiler to stop safely before circulation is cut
      buffer.stop_boiler_heating
      buffer.hw_pump.off if buffer.hw_pump.on?

      if buffer.prev_sm_state == :hw && buffer.boiler_used_for_hw
        # Dump the heat left in the gas boiler into the buffer
        buffer.logger.debug('Coming from boiler assisted hw')
        buffer.set_relays(:buffer)
        buffer.hydr_shift_pump.on
        buffer.hydr_shift_pump\
              .delayed_off(buffer.config[:post_HW_heat_dump_into_buffer_time])
      else
        buffer.hydr_shift_pump.off if buffer.hydr_shift_pump.on?
        buffer.set_relays(:buffer)
      end
    end
    # of enter frombuffer action

    # On entering hw
    # - start HW production by the heat pump, aided by
    #   the gas boiler if requested
    # - a gas boiler firing for heating is taken over for HW production
    #   without stopping it. It is only stopped if the heat pump is to
    #   produce HW alone, as the gas boiler is bypassed then.
    on_enter(:hw) do
      buffer.logger.debug('Activating hw state')
      buffer.begin_hw_run
      unless buffer.hw_boiler_assist
        buffer.stop_boiler_heating
        if buffer.hydr_shift_pump.on?
          buffer.hydr_shift_pump.off
        else
          buffer.logger.debug('Hydr shift pump already off')
        end
        if buffer.hp_outputs_power
          buffer.wait buffer.config[:circulation_maintenance_delay] if\
            buffer.set_relays(:hw) != :delayed
        end
      end
      buffer.heatpump.heating_targettemp = buffer.config[:hp_max_watertemp]
      buffer.hp_relay.on
      buffer.start_boiler_hw if buffer.hw_boiler_assist
    end
    # of enter HW action

    # On exiting hw
    # - stop hw production of the gas boiler
    on_exit(:hw) do
      buffer.logger.debug('Deactivating hw state')
      buffer.end_hw_run
      buffer.wait buffer.config[:circulation_maintenance_delay]
    end
    # of exit hw action
  end
  # of class BufferSM
end
