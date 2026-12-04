# frozen_string_literal: true

require_relative 'sim_helper'
require File.join(LIB_DIR, 'heat_source_selector')

# Choosing the heat sources for heating by the outside temperature:
# the gas boiler joins the heat pump below -5 C and leaves above -4 C.
class TestHeatSourceSelector < Test::Unit::TestCase
  def setup
    @config = Sim::Config.new
    @external = Sim::Sensor.new(-3.0)
    @selector = HeatSourceSelector.new(@external, @config)
    outside_at(-3.0)
  end

  # The outside temperature settles at the given value
  def outside_at(temp)
    @external.temp = temp
    HeatSourceSelector::FILTER_SIZE.times { @selector.update }
    @selector.source
  end

  test 'Mild day: at -3 C the heat pump heats alone' do
    assert_equal :hp, outside_at(-3.0)
  end

  test 'Cold snap: below -5 C the gas boiler joins' do
    assert_equal :hp, outside_at(-5.0)
    assert_equal :combined, outside_at(-5.1)
  end

  test 'Hovering at the threshold: the heat sources change once and return only above -4 C' do
    assert_equal :combined, outside_at(-5.2)
    assert_equal :combined, outside_at(-4.8)
    assert_equal :combined, outside_at(-5.2)
    assert_equal :combined, outside_at(-4.0)

    assert_equal :hp, outside_at(-3.9)
    assert_equal :hp, outside_at(-4.8)
    assert_equal :hp, outside_at(-5.0)
  end

  test 'Started on a cold day: the gas boiler is in use from the start' do
    selector = HeatSourceSelector.new(Sim::Sensor.new(-8.0), @config)

    assert_equal :combined, selector.source
  end

  test 'A single wrong reading of the outside temperature changes nothing' do
    @external.temp = -30.0
    @selector.update

    assert_equal :hp, @selector.source
  end

  test 'The threshold and the hysteresis follow the settings' do
    @config[:combined_heating_threshold] = -7.0
    @config[:combined_heating_hysteresis] = 2.0

    assert_equal :hp, outside_at(-6.9)
    assert_equal :combined, outside_at(-7.1)
    assert_equal :combined, outside_at(-5.0)
    assert_equal :hp, outside_at(-4.9)
  end
end
