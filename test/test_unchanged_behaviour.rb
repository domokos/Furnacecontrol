# frozen_string_literal: true

require_relative 'sim_helper'

# What the installation did before the gas boiler was brought back.
# These must keep passing: with the heat pump as the only heat source
# nothing may change.
class TestUnchangedBehaviour < Sim::TestCase
  def setup
    @rig = Sim::Rig.new
  end

  def start_heating(target = 40.0)
    @rig.buffer.set_target(target, false)
    @rig.buffer.mode = :radheat
    @rig.step
  end

  def start_hot_water
    start_heating
    @rig.step
    @rig.buffer.mode = :HW
    @rig.step
  end

  test 'Startup: the gas boiler is told the tank is hot and the valves rest' do
    assert_equal ['gas boiler hot water wiper 65.0', 'wait 10 s'],
                 @rig.journal.entries
    assert_equal :off, @rig.buffer.state
  end

  test 'Heating starts: only the heat pump is switched on' do
    happened = @rig.from_now
    start_heating

    assert_equal ['gas boiler heating target 40.0', 'wait 8 s', 'heat pump on'],
                 happened
    assert @rig.gas_boiler.off?
    assert @rig.shift_pump.off?
  end

  test 'Heating: the heat pump gets the target, rounded up to half a degree' do
    start_heating
    happened = @rig.from_now
    @rig.step

    assert_equal ['heat pump target 40.0'], happened

    # Floor heating asks for an overshoot of 3 C on top of the target
    @rig.buffer.set_target(41.2, true)
    @rig.step
    assert_equal ['heat pump target 40.0', 'heat pump target 44.5'], happened
  end

  test 'Heating: a target below the minimum is raised to the minimum' do
    start_heating(30.0)
    @rig.step

    assert_equal 34.5, @rig.heatpump.heating_targettemp
  end

  test 'Switching between radiator and floor heating restarts the heating state' do
    start_heating
    @rig.step
    happened = @rig.from_now
    @rig.buffer.mode = :floorheat
    @rig.step

    assert_equal ['wait 8 s'], happened
    assert @rig.hp_relay.on?
  end

  test 'Hot water starts: the heat pump is asked for 60 C and nothing else moves' do
    start_heating
    @rig.step
    happened = @rig.from_now
    @rig.buffer.mode = :HW
    @rig.step

    assert_equal ['heat pump target 60.0'], happened
    assert_equal :hw, @rig.buffer.state
  end

  test 'Hot water: the valves turn once the heat pump outputs power' do
    start_hot_water
    happened = @rig.from_now

    # Compressor not running yet
    @rig.step(2)
    assert_empty happened

    # The fan runs: the heat pump outputs power
    @rig.heatpump.fan_rpm = 600
    @rig.step(2)
    assert_equal ['hot water valve on', 'buffer valves on', 'wait 10 s'],
                 happened
    assert @rig.hw_pump.off?
  end

  test 'Hot water: the pump runs only while the heat pump is hotter than the tank' do
    start_hot_water
    @rig.heatpump.fan_rpm = 600
    @rig.hw_sensor.temp = 40.0
    @rig.heatpump.return_temp = 41.0
    @rig.step(2)
    happened = @rig.from_now

    @rig.heatpump.return_temp = 42.5
    @rig.step
    assert_equal ['hot water pump on'], happened

    @rig.heatpump.return_temp = 41.9
    @rig.step
    assert_equal ['hot water pump on', 'hot water pump off'], happened
  end

  test 'Hot water done: valves return and heating continues with the heat pump' do
    start_hot_water
    @rig.heatpump.fan_rpm = 600
    @rig.hw_sensor.temp = 40.0
    @rig.heatpump.return_temp = 45.0
    @rig.step(3)
    happened = @rig.from_now

    @rig.buffer.mode = :radheat
    @rig.step

    assert_equal ['wait 8 s', 'hot water pump off',
                  'hot water valve off', 'buffer valves off', 'wait 10 s'],
                 happened
    assert @rig.hp_relay.on?
    assert @rig.gas_boiler.off?
  end

  test 'Demand ends: the heat pump is switched off' do
    start_heating
    @rig.step
    happened = @rig.from_now
    @rig.buffer.mode = :off

    assert_equal ['heat pump off'], happened
    assert_equal :off, @rig.buffer.state
  end

  test 'Defrost: with the fan stopped the heat pump does not count as producing' do
    start_heating
    @rig.heatpump.fan_rpm = 600
    @rig.step(2)
    assert @rig.buffer.hp_outputs_power

    @rig.heatpump.fan_rpm = 0
    @rig.step
    assert !@rig.buffer.hp_outputs_power
  end
end
