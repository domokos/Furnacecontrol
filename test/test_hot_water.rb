# frozen_string_literal: true

require_relative 'sim_helper'

# Hot water production. The heat pump tops the tank up alone. When a lot of
# heat is needed the gas boiler joins in: it is able to produce much hotter
# water than the heat pump can take, so the heat pump needs to be protected.
class TestHotWater < Sim::TestCase
  def setup
    @rig = Sim::Rig.new
    @buffer = @rig.buffer
    @rig.hw_sensor.temp = 39.0

    # Heating with the heat pump alone is in progress
    @buffer.set_target(40.0, false)
    @buffer.mode = :radheat
    @rig.step(2)
  end

  def start_hot_water(with_boiler:)
    @buffer.hw_boiler_assist = with_boiler
    @buffer.mode = :HW
    @rig.step
  end

  # It is cold outside: both heat sources are filling the buffer
  def start_filling
    @buffer.mode = :off
    @buffer.set_target(46.0, false)
    @buffer.heat_source = :combined
    @buffer.mode = :radheat
    @rig.step
    assert @rig.gas_boiler.on?
  end

  # A hot water run with the gas boiler suspended
  def start_hot_water_with_boiler_suspended
    start_hot_water(with_boiler: true)
    @rig.heatpump.return_temp = 50.0
    @rig.step
  end

  test 'Small gap: the heat pump works alone and the gas boiler stays off' do
    happened = @rig.from_now
    start_hot_water(with_boiler: false)
    @rig.heatpump.fan_rpm = 600
    @rig.heatpump.return_temp = 45.0
    @rig.step(3)

    assert_equal ['heat pump target 60.0',
                  'hot water pump on',
                  'hot water valve on', 'buffer valves on', 'wait 10 s'],
                 happened
    assert !@rig.boiler_firing?
    assert @rig.boiler_valve.off?
  end

  test 'Large gap: water is led through the gas boiler, the pump runs, then the gas boiler fires alongside the heat pump' do
    happened = @rig.from_now
    start_hot_water(with_boiler: true)

    assert_equal ['heat pump target 60.0',
                  'hot water valve on', 'buffer valves on',
                  'boiler path valve on', 'wait 10 s',
                  'hot water pump on', 'wait 8 s',
                  'gas boiler hot water wiper 39.0'], happened
    assert @rig.hp_relay.on?
    assert @rig.boiler_makes_hot_water?
  end

  test 'The gas boiler is told the real tank temperature as the tank warms up' do
    start_hot_water(with_boiler: true)
    happened = @rig.from_now

    @rig.hw_sensor.temp = 41.5
    @rig.step

    assert_equal ['gas boiler hot water wiper 41.5'], happened
  end

  test 'Draw-off during a run of the heat pump alone: the gas boiler joins' do
    start_hot_water(with_boiler: false)
    @rig.heatpump.fan_rpm = 600
    @rig.heatpump.return_temp = 45.0
    @rig.step(3)
    happened = @rig.from_now

    @buffer.hw_boiler_assist = true
    @rig.step

    assert_equal ['boiler path valve on', 'wait 10 s', 'wait 8 s',
                  'gas boiler hot water wiper 39.0'], happened
    assert @rig.hw_pump.on?
  end

  test 'Boiler joins during defrost after HP-only DHW has routed water to the tank' do
    @rig.hw_sensor.temp = 44.6
    @rig.heatpump.fan_rpm = 680
    @rig.heatpump.return_temp = 47.0
    @rig.step
    start_hot_water(with_boiler: false)
    @rig.step(2)
    assert @rig.hw_valve.on?
    assert @rig.hw_pump.on?

    @rig.heatpump.return_temp = 41.0
    @rig.step
    assert @rig.hw_pump.off?

    @rig.heatpump.fan_rpm = 0
    @rig.heatpump.compressor_rpm = 22
    @rig.step(2)
    assert @rig.hw_valve.on?
    assert @rig.hw_pump.off?
    assert @rig.boiler_valve.off?

    @rig.hw_sensor.temp = 39.25
    @buffer.hw_boiler_assist = true
    happened = @rig.from_now
    @rig.step

    assert_equal ['boiler path valve on', 'wait 10 s',
                  'hot water pump on', 'wait 8 s',
                  'gas boiler hot water wiper 39.2'], happened
    assert @rig.hp_relay.on?
    assert @rig.hw_valve.on?
    assert @rig.hw_pump.on?
    assert @rig.boiler_makes_hot_water?
  end

  test 'Once joined the gas boiler stays until the hot water run is over' do
    start_hot_water(with_boiler: true)
    happened = @rig.from_now

    @buffer.hw_boiler_assist = false
    @rig.step(3)

    assert_empty happened
    assert @rig.boiler_makes_hot_water?
  end

  test 'Hot water with a large gap interrupts a filling: the gas boiler keeps firing, only the hot water valve turns with both pumps running' do
    start_filling
    happened = @rig.from_now
    start_hot_water(with_boiler: true)

    assert_equal ['heat pump target 60.0',
                  'hot water pump on',
                  'hot water valve on', 'wait 10 s',
                  'shift pump off',
                  'gas boiler hot water wiper 39.0'], happened
    assert @rig.gas_boiler.on?
    assert @rig.hp_relay.on?
  end

  test 'Hot water with a small gap interrupts a filling: the gas boiler stops as the heat pump works alone bypassing it' do
    start_filling
    happened = @rig.from_now
    start_hot_water(with_boiler: false)

    assert_equal ['gas boiler off', 'wait 8 s', 'shift pump off',
                  'heat pump target 60.0'], happened
    assert !@rig.boiler_firing?
  end

  test 'Hot water done: the gas boiler kept firing takes the filling up again, only the hot water valve turns back' do
    start_filling
    start_hot_water(with_boiler: true)
    happened = @rig.from_now

    @buffer.mode = :radheat
    @rig.step

    assert_equal ['gas boiler hot water wiper 65.0', 'wait 8 s',
                  'heat pump target 46.0',
                  'shift pump on',
                  'hot water valve off', 'wait 10 s',
                  'hot water pump off'], happened
    assert_equal :normal, @buffer.state
    assert @rig.gas_boiler.on?
    assert @rig.hp_relay.on?
  end

  test 'Hot water done but it got warmer meanwhile: the gas boiler kept firing stops before the valves move' do
    start_filling
    start_hot_water(with_boiler: true)
    @buffer.heat_source = :hp
    happened = @rig.from_now

    @buffer.mode = :radheat
    @rig.step

    assert_equal ['gas boiler hot water wiper 65.0', 'wait 8 s',
                  'gas boiler off', 'wait 8 s',
                  'hot water pump off',
                  'hot water valve off', 'buffer valves off',
                  'boiler path valve off', 'wait 10 s'], happened
    assert_equal :hpdirect, @buffer.state
  end

  test 'Demand ends during hot water that interrupted a filling: the gas boiler stops while the hot water pump still runs' do
    start_filling
    start_hot_water(with_boiler: true)
    happened = @rig.from_now

    @buffer.mode = :off

    assert_equal ['gas boiler hot water wiper 65.0', 'wait 8 s',
                  'heat pump off', 'gas boiler off', 'wait 8 s'], happened
    assert @rig.hw_pump.on?
  end

  test 'Hot water done: heating with the heat pump alone resumes' do
    start_hot_water(with_boiler: true)
    happened = @rig.from_now

    @buffer.mode = :radheat
    @rig.step(2)

    assert_equal ['gas boiler hot water wiper 65.0', 'wait 8 s',
                  'hot water pump off',
                  'hot water valve off', 'buffer valves off',
                  'boiler path valve off', 'wait 10 s',
                  'heat pump target 40.0'], happened
    assert_equal :hpdirect, @buffer.state
  end

  test 'Hot water done while feeding from the buffer: the heat of the gas boiler is put into the buffer' do
    @buffer.mode = :off
    @buffer.set_target(46.0, false)
    @buffer.heat_source = :combined
    @rig.upper_sensor.temp = 48.0
    @buffer.mode = :radheat
    @rig.step
    assert_equal :frombuffer, @buffer.state

    start_hot_water(with_boiler: true)
    happened = @rig.from_now
    @buffer.mode = :radheat
    @rig.step

    assert_equal ['gas boiler hot water wiper 65.0', 'wait 8 s',
                  'heat pump off', 'hot water pump off',
                  'hot water valve off', 'wait 10 s',
                  'shift pump on', 'shift pump off after 80 s'], happened
    assert_equal :frombuffer, @buffer.state
  end

  test 'Demand ends after hot water with the gas boiler: its heat is to be carried away' do
    start_hot_water(with_boiler: true)
    assert_equal :hw, @buffer.boiler_residual_heat

    happened = @rig.from_now
    @buffer.mode = :off

    assert_equal ['gas boiler hot water wiper 65.0', 'wait 8 s',
                  'heat pump off'], happened
  end

  test 'Demand ends after hot water by the heat pump alone: nothing is left in the gas boiler' do
    start_hot_water(with_boiler: false)

    assert_equal :none, @buffer.boiler_residual_heat
  end

  test 'Cut-off: the boiler is suspended at 50 C return water while the heat pump stays on' do
    start_hot_water(with_boiler: true)
    happened = @rig.from_now

    @rig.heatpump.return_temp = 49.9
    @rig.heatpump.forward_temp = 58.0
    @rig.step
    assert_empty happened

    @rig.heatpump.return_temp = 50.0
    @rig.step
    assert_equal ['gas boiler hot water wiper 65.0'], happened
    assert @rig.hp_relay.on?
    assert !@rig.boiler_makes_hot_water?

    # Boiler production resumes below the cutoff when assistance is still requested.
    @rig.from_now
    @rig.heatpump.return_temp = 49.9
    @rig.step
    assert_equal ['gas boiler hot water wiper 39.0'], happened
    assert @rig.hp_relay.on?
    assert @rig.boiler_makes_hot_water?
  end

  test 'No cut-off without the gas boiler: the heat pump keeps running at 56 C return water' do
    start_hot_water(with_boiler: false)
    happened = @rig.from_now

    @rig.heatpump.return_temp = 56.0
    @rig.step(3)

    assert_empty happened
    assert @rig.hp_relay.on?
  end

  test 'The boiler resumes once the heat pump water is below 50 C again' do
    start_hot_water(with_boiler: true)
    @rig.heatpump.return_temp = 50.0
    @rig.step
    happened = @rig.from_now

    @rig.heatpump.return_temp = 50.0
    @rig.step(2)
    assert_empty happened

    @rig.heatpump.return_temp = 49.9
    @rig.step
    assert_equal ['gas boiler hot water wiper 39.0'], happened
    assert @rig.hp_relay.on?
  end

  test 'Suspended boiler is bypassed only after 60 seconds while DHW continues' do
    start_hot_water_with_boiler_suspended
    happened = @rig.from_now

    @rig.advance(59)
    @rig.step
    assert_empty happened
    assert @rig.boiler_valve.on?

    @rig.advance(1)
    @rig.step
    assert_equal ['boiler path valve off', 'wait 10 s'], happened
    assert @rig.hw_pump.on?
    assert @rig.hp_relay.on?
    assert !@rig.boiler_makes_hot_water?
    @rig.from_now
    @rig.step
    assert_empty happened
  end

  test 'Resuming before the delay cancels the bypass and a later suspension gets a fresh delay' do
    start_hot_water_with_boiler_suspended
    @rig.advance(59)
    @rig.heatpump.return_temp = 49.9
    happened = @rig.from_now
    @rig.step
    assert_equal ['gas boiler hot water wiper 39.0'], happened
    assert @rig.boiler_valve.on?

    @rig.heatpump.return_temp = 50.0
    @rig.step
    @rig.advance(59)
    @rig.step
    assert @rig.boiler_valve.on?
    @rig.advance(1)
    @rig.step
    assert @rig.boiler_valve.off?
  end

  test 'Resuming after bypass restores the boiler path before requesting heat' do
    start_hot_water_with_boiler_suspended
    @rig.advance(60)
    @rig.step
    @rig.heatpump.return_temp = 49.9
    happened = @rig.from_now

    @rig.step
    assert_equal ['boiler path valve on', 'wait 10 s',
                  'gas boiler hot water wiper 39.0'], happened
    assert @rig.hw_pump.on?
    assert @rig.boiler_makes_hot_water?
  end

  test 'Boiler stays suspended if HP return becomes too hot while the path is restored' do
    start_hot_water_with_boiler_suspended
    @rig.advance(60)
    @rig.step
    @rig.heatpump.return_temp = 49.9
    @rig.journal.on_record do |event|
      @rig.heatpump.return_temp = 50.0 if event == 'boiler path valve on'
    end
    happened = @rig.from_now

    @rig.step
    assert_equal ['boiler path valve on', 'wait 10 s'], happened
    assert !@rig.boiler_makes_hot_water?
    @rig.from_now
    @rig.step
    assert_equal ['boiler path valve off', 'wait 10 s'], happened
  end

  test 'A pending bypass cannot change valves after DHW has ended' do
    start_hot_water_with_boiler_suspended
    @buffer.mode = :radheat
    @rig.step(2)
    @rig.advance(60)
    happened = @rig.from_now

    @rig.step
    assert_empty happened
    assert_equal :hpdirect, @buffer.state
  end

  test 'Cut-off in a run that interrupted a filling: the firing boiler stops and heating restarts safely afterwards' do
    start_filling
    start_hot_water(with_boiler: true)
    happened = @rig.from_now
    @rig.heatpump.return_temp = 50.0
    @rig.step
    assert_equal ['gas boiler off', 'gas boiler hot water wiper 65.0'], happened
    assert @rig.hp_relay.on?
    assert @rig.hw_pump.on?

    # Hot water done: the filling starts again from a stopped gas boiler
    happened = @rig.from_now
    @buffer.mode = :radheat
    @rig.step
    assert_equal ['wait 8 s', 'heat pump target 46.0', 'hot water pump off',
                  'hot water valve off', 'wait 10 s',
                  'shift pump on', 'wait 8 s', 'gas boiler on'], happened
  end

  test 'The heat pump remains on for the heating that follows a boiler cut-off' do
    start_hot_water_with_boiler_suspended
    assert @rig.hp_relay.on?

    @buffer.mode = :radheat
    @rig.step

    assert @rig.hp_relay.on?
  end

  test 'A new hot water run starts with the heat pump again after a cut-off' do
    start_hot_water_with_boiler_suspended
    @buffer.mode = :radheat
    @rig.step(2)
    @rig.heatpump.return_temp = 40.0

    start_hot_water(with_boiler: true)
    @rig.step

    assert @rig.hp_relay.on?
  end

  test 'Hot water requested while everything is off: it works the same' do
    @buffer.mode = :off
    happened = @rig.from_now
    start_hot_water(with_boiler: true)

    assert_equal ['heat pump target 60.0', 'heat pump on',
                  'hot water valve on', 'buffer valves on',
                  'boiler path valve on', 'wait 10 s',
                  'hot water pump on', 'wait 8 s',
                  'gas boiler hot water wiper 39.0'], happened
  end
end
