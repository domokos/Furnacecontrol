# frozen_string_literal: true

require_relative 'sim_helper'

# Heating when it is cold outside: the gas boiler joins the heat pump.
# The gas boiler cannot run at a low enough power so the buffer is cycled:
# it is filled by both heat sources, then the heating is fed from it.
class TestCombinedHeating < Sim::TestCase
  TARGET = 46.0

  def setup
    @rig = Sim::Rig.new
    @buffer = @rig.buffer
  end

  # Rooms need heat while the gas boiler is required. The buffer is cold.
  def start_filling
    @buffer.set_target(TARGET, false)
    @buffer.heat_source = :combined
    @buffer.mode = :radheat
    @rig.step
  end

  # The buffer got full: heating is fed from it
  def start_feeding
    start_filling
    @rig.relax
    @rig.forward_sensor.temp = TARGET + 3.4
    @rig.step
    @rig.upper_sensor.temp = TARGET + 2
  end

  test 'Cold snap: after heating with the heat pump alone the gas boiler joins' do
    @buffer.set_target(TARGET, false)
    @buffer.mode = :radheat
    @rig.step(2)
    assert_equal :hpdirect, @buffer.state

    @buffer.heat_source = :combined
    happened = @rig.from_now

    # Not while the previous state change is settling
    @rig.step
    assert_empty happened
    assert_equal :hpdirect, @buffer.state

    @rig.relax
    @rig.step
    assert_equal ['buffer valves on', 'boiler path valve on', 'wait 10 s',
                  'shift pump on', 'wait 8 s', 'gas boiler on'], happened
    assert_equal :normal, @buffer.state
    assert @rig.hp_relay.on?
  end

  test 'Start order: valves, travel time, pump, circulation and only then the gas boiler fires' do
    happened = @rig.from_now
    start_filling

    assert_equal ['gas boiler heating target 46.0', 'heat pump target 46.0',
                  'buffer valves on', 'boiler path valve on', 'wait 10 s',
                  'shift pump on', 'wait 8 s',
                  'gas boiler on', 'heat pump on'], happened
  end

  test 'Filling: every valve is commanded on its device, also the hot water valve that is at rest already' do
    start_filling

    assert_equal :on, @rig.buffer_valve.commands.last
    assert_equal :on, @rig.boiler_valve.commands.last
    assert_equal :off, @rig.hw_valve.commands.last
    assert @rig.buffer_valve.on?
    assert @rig.boiler_valve.on?
    assert @rig.hw_valve.off?
  end

  test 'Feeding from the buffer: the buffer valves stay on so that the heating takes its water from the buffer' do
    start_feeding

    assert @rig.buffer_valve.on?
    assert_equal :on, @rig.buffer_valve.commands.last
  end

  test 'Same target: the heat pump and the gas boiler get the identical value' do
    start_filling
    happened = @rig.from_now

    # Floor heating asks for an overshoot of 3 C: 41.2 + 3 rounded up
    @buffer.set_target(41.2, true)
    @rig.step
    assert_equal ['gas boiler heating target 44.5', 'heat pump target 44.5'],
                 happened

    # An unchanged target is not written again
    @rig.step(3)
    assert_equal 2, happened.size
  end

  test 'Very cold day: the heat pump is limited to 60 C, the gas boiler gets the full target' do
    start_filling
    @buffer.set_target(66.0, true)
    @rig.step

    assert_equal 69.0, @rig.heat_wiper.temp_required
    assert_equal 60.0, @rig.heatpump.heating_targettemp
  end

  test 'Buffer full: both heat sources stop and the heating is fed from the buffer' do
    start_filling
    @rig.relax
    happened = @rig.from_now

    # Forward temperature more than 3.3 C above the target
    @rig.forward_sensor.temp = TARGET + 3.4
    @rig.step

    assert_equal ['heat pump off', 'gas boiler off', 'wait 8 s',
                  'shift pump off'], happened
    assert_equal :frombuffer, @buffer.state
  end

  test 'Buffer not full yet: a forward temperature up to 3.3 C above the target changes nothing' do
    start_filling
    @rig.relax
    happened = @rig.from_now

    @rig.forward_sensor.temp = TARGET + 3.3
    @rig.step

    assert_empty happened
    assert_equal :normal, @buffer.state
  end

  test 'Settling spike: an overshoot right after starting changes nothing' do
    start_filling
    happened = @rig.from_now

    @rig.forward_sensor.temp = TARGET + 8
    @rig.step(3)

    assert_empty happened
    assert_equal :normal, @buffer.state
  end

  test 'Buffer empty: a new filling starts with the full start sequence' do
    start_feeding
    @rig.relax
    happened = @rig.from_now

    # Buffer top more than 2.5 C below the target
    @rig.upper_sensor.temp = TARGET - 2.6
    @rig.step

    assert_equal ['shift pump on', 'wait 8 s', 'gas boiler on', 'heat pump on'],
                 happened
    assert_equal :normal, @buffer.state
  end

  test 'Warm buffer at start: the heating is fed from it and no heat source starts' do
    @rig.upper_sensor.temp = TARGET
    happened = @rig.from_now
    start_filling

    assert_equal ['buffer valves on', 'boiler path valve on', 'wait 10 s'],
                 happened
    assert_equal :frombuffer, @buffer.state
    assert @rig.gas_boiler.off?
    assert @rig.hp_relay.off?
  end

  test 'Warming up mid-cycle: the cycle is finished, the buffer is used up, then the heat pump heats alone' do
    start_filling
    @rig.relax

    # It got warmer outside: the gas boiler is not required any more
    @buffer.heat_source = :hp
    happened = @rig.from_now
    @rig.step
    assert_empty happened
    assert @rig.gas_boiler.on?

    # The filling is finished
    @rig.forward_sensor.temp = TARGET + 3.4
    @rig.step
    assert_equal :frombuffer, @buffer.state

    # The buffer is used up
    @rig.relax
    @rig.upper_sensor.temp = TARGET - 2.6
    happened = @rig.from_now
    @rig.step

    assert_equal ['buffer valves off', 'boiler path valve off', 'wait 10 s',
                  'heat pump on'], happened
    assert_equal :hpdirect, @buffer.state
    assert @rig.gas_boiler.off?
  end

  test 'Demand ends during filling: the gas boiler stops and its heat is to be carried away' do
    start_filling
    assert_equal :heating, @buffer.boiler_residual_heat

    happened = @rig.from_now
    @buffer.mode = :off

    assert_equal ['heat pump off', 'gas boiler off', 'wait 8 s'], happened
    assert_equal :off, @buffer.state
  end

  test 'Demand ends during feeding: nothing is left in the gas boiler' do
    start_feeding
    assert_equal :none, @buffer.boiler_residual_heat

    happened = @rig.from_now
    @buffer.mode = :off

    assert_empty happened
  end

  test 'Switching between radiator and floor heating does not disturb the cycle' do
    start_filling
    happened = @rig.from_now
    @buffer.mode = :floorheat
    @rig.step

    assert_empty happened
    assert_equal :normal, @buffer.state
  end

  test 'Odd positions at startup: the valves return to rest and the gas boiler stays off' do
    rig = Sim::Rig.new({}, valves: { hot_water: :on, boiler_path: :on })

    assert_equal ['gas boiler hot water wiper 65.0',
                  'hot water valve off', 'boiler path valve off', 'wait 10 s'],
                 rig.journal.entries
    assert rig.gas_boiler.off?
    assert_empty rig.violations
  end

  test 'Thermostat time: it runs while filling even if the heat pump defrosts, and while feeding' do
    start_filling

    # The fan of the heat pump is stopped: it does not output power
    @rig.heatpump.fan_rpm = 0
    @rig.step
    assert @buffer.heat_available?

    @rig.relax
    @rig.forward_sensor.temp = TARGET + 3.4
    @rig.step
    assert_equal :frombuffer, @buffer.state
    assert @buffer.heat_available?
  end

  test 'Thermostat time: it pauses while the heat pump heating alone defrosts' do
    @buffer.set_target(TARGET, false)
    @buffer.mode = :radheat
    @rig.heatpump.fan_rpm = 600
    @rig.step(2)
    assert @buffer.heat_available?

    @rig.heatpump.fan_rpm = 0
    @rig.step
    assert !@buffer.heat_available?
  end
end
