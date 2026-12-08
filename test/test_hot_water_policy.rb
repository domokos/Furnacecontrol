# frozen_string_literal: true

require_relative 'sim_helper'
require File.join(LIB_DIR, 'hot_water_policy')

# The hot water target and the decision whether the gas boiler joins in.
# With the shipped settings in cold and mild weather the heat pump alone
# tops the tank up to 48 C and hot water is requested below 46 C. The gas
# boiler joins when the tank is more than 8 C below 48 C; the target
# remains 48 C.
class TestHotWaterPolicy < Test::Unit::TestCase
  def setup
    @config = Sim::Config.new
    @tank = Sim::Sensor.new(48.0)
    @thermostat = BoilerBase::ASymmetricThermostat.new(
      @tank,
      @config[:hw_thermostat_down_hysteresis],
      @config[:hw_thermostat_up_hysteresis], 0.0, 8
    )
    @policy = HotWaterPolicy.new(@thermostat, @config)
    @curve = Globals::Polycurve.new(@config[:HW_watertemp_polycurve])
    @outside = 5.0

    # The controller sets the plain target at startup
    tank_at(48.0)
    @thermostat.threshold = @curve.float_value(@outside)
  end

  # One cycle of the controller with the tank at the given temperature.
  # Returns true if hot water is being produced.
  def tank_at(temp)
    @tank.temp = temp
    8.times { @thermostat.update }
    @policy.update_config

    plain_target = @curve.float_value(@outside)
    if @thermostat.on?
      @policy.producing(plain_target)
    else
      @policy.idle(plain_target)
    end
    @thermostat.on?
  end

  test 'Top-up by the heat pump alone: requested below 46 C, done at 48 C' do
    assert !tank_at(46.0)

    assert tank_at(45.9)
    assert !@policy.boiler_joined
    assert_equal 48.0, @thermostat.threshold

    assert tank_at(48.0)
    assert !tank_at(48.1)
  end

  test 'Run with the gas boiler: it joins more than 8 C low and ends above the normal target' do
    assert tank_at(39.9)
    assert @policy.boiler_joined
    assert_equal 48.0, @thermostat.threshold

    assert tank_at(48.0)
    assert !tank_at(48.1)
    assert !@policy.boiler_joined
  end

  test 'Exactly 8 C low: the heat pump still works alone' do
    assert tank_at(40.0)

    assert !@policy.boiler_joined
    assert_equal 48.0, @thermostat.threshold
  end

  test 'Late join: a draw-off during a run of the heat pump alone makes the gas boiler join' do
    assert tank_at(43.0)
    assert !@policy.boiler_joined

    assert tank_at(39.5)
    assert @policy.boiler_joined
    assert_equal 48.0, @thermostat.threshold
  end

  test 'Latched: the gas boiler stays as the tank warms up past the joining point' do
    tank_at(36.0)
    assert tank_at(45.0)

    assert @policy.boiler_joined
    assert_equal 48.0, @thermostat.threshold
  end

  test 'After a run with the gas boiler the target remains the plain one' do
    tank_at(36.0)
    assert !tank_at(48.1)

    assert !@policy.boiler_joined
    assert_equal 48.0, @thermostat.threshold
  end

  test 'No immediate re-request: after a run with the gas boiler hot water is requested below 46 C only' do
    tank_at(36.0)
    tank_at(48.1)

    assert !tank_at(47.0)
    assert !tank_at(46.0)
    assert tank_at(45.9)
    assert !@policy.boiler_joined
  end

  test 'Hot day: the target is 40 C for both sources and the gas boiler joins below 32 C' do
    @outside = 31.0
    tank_at(48.0)

    # The heat pump alone
    assert tank_at(37.9)
    assert_equal 40.0, @thermostat.threshold
    assert !tank_at(40.1)

    # With the gas boiler
    assert tank_at(31.9)
    assert @policy.boiler_joined
    assert_equal 40.0, @thermostat.threshold
    assert tank_at(40.0)
    assert !tank_at(40.1)
  end

  test 'The target follows the outside temperature during a run' do
    @outside = 25.0
    assert tank_at(43.0)
    assert_equal 48.0, @thermostat.threshold

    @outside = 28.0
    assert tank_at(43.0)
    assert_equal 44.0, @thermostat.threshold
  end

  test 'Between runs the target is held' do
    @outside = 25.0
    tank_at(43.0)
    tank_at(48.1)
    assert_equal 48.0, @thermostat.threshold

    @outside = 31.0
    assert !tank_at(47.0)
    assert_equal 48.0, @thermostat.threshold
  end

  test 'The joining point follows the settings: multiple times the band of the hot water thermostat' do
    assert_equal 8.0, @policy.join_gap

    @config[:hw_boiler_join_multiplier] = 3
    @config[:hw_thermostat_down_hysteresis] = 2.5
    @config[:hw_thermostat_up_hysteresis] = 0.5
    @policy.update_config

    assert_equal 9.0, @policy.join_gap
  end

  test 'The target follows the outside temperature while the gas boiler has joined' do
    @outside = 25.0
    assert tank_at(36.0)
    assert @policy.boiler_joined
    assert_equal 48.0, @thermostat.threshold

    @outside = 28.0
    assert tank_at(36.0)
    assert @policy.boiler_joined
    assert_equal 44.0, @thermostat.threshold
  end
end
