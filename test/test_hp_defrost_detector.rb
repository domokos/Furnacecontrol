# frozen_string_literal: true

# Run with: ruby test/test_hp_defrost_detector.rb
# No hardware and no other file of the controller is needed.

require 'test/unit'
require_relative '../lib/boiler_controller/hp_base'

# Following what the heat pump is doing from its fan and compressor speed.
# The sequences and their timing are the ones measured on the heat pump on
# 6 Dec 2026.
class TestHPDefrostDetector < Test::Unit::TestCase
  PERIOD = 5

  # A clock the test moves by hand, counting seconds
  class Clock
    attr_reader :now

    def initialize
      @now = 0
    end

    def advance(seconds)
      @now += seconds
    end
  end

  HEATING = { fan: 680, comp: 66, out: 40, ret: 35 }.freeze
  FAN_RUNNING_ON = { fan: 680, comp: 0, out: 37, ret: 35 }.freeze
  STOPPED = { fan: 0, comp: 0, out: 33, ret: 33 }.freeze
  COMPRESSOR_ALONE = { fan: 0, comp: 50, out: 24, ret: 31 }.freeze
  JUST_STARTED = { fan: 360, comp: 12, out: 28, ret: 28 }.freeze

  def setup
    @clock = Clock.new
    @lines = []
    @detector = HPBase::DefrostDetector.new({}, ->(line) { @lines << line }, @clock)
    @relay_on = true
    @changes = []
  end

  # The heat pump shows the reading for the given time. The changes of the
  # phase are collected with the second they happened in.
  def show(seconds, reading)
    (seconds / PERIOD).times do
      @clock.advance(PERIOD)
      before = @detector.phase
      @detector.update(@relay_on, reading)
      @changes << [@clock.now, @detector.phase] if @detector.phase != before
    end
  end

  def heat
    show(10, HEATING)
    assert_equal :heating, @detector.phase
    @changes.clear
  end

  # Compressor stop, fan stop, the compressor running against the stopped fan
  def defrost_until_the_compressor_stops
    show(20, FAN_RUNNING_ON)
    show(25, STOPPED)
    show(180, COMPRESSOR_ALONE)
  end

  test 'A defrost: a stop at first, certain 30 s into the run of the compressor, over when heating restarts' do
    heat
    defrost_until_the_compressor_stops
    assert_equal [[15, :paused], [90, :defrosting]], @changes
    assert_equal 15, @detector.defrost_started
    assert_nil @detector.defrost_ended
    assert @detector.defrosting?
    assert @detector.disturbed?
    assert !@detector.delivering_heat?

    # The heat pump stops, then starts the compressor a little before the fan
    show(50, STOPPED)
    show(10, COMPRESSOR_ALONE)
    assert @detector.defrosting?
    show(60, JUST_STARTED)
    assert_equal [300, :recovering], @changes.last
    assert_equal 300, @detector.defrost_ended
    assert @detector.disturbed?
    assert @detector.delivering_heat?

    show(5, HEATING)
    assert_equal [360, :heating], @changes.last
    assert !@detector.disturbed?
    assert_includes @lines, 'HP phase: heating > paused after 5 s | fan=680 comp=0 out=37 ret=35'
  end

  test 'A start of the heat pump is not a defrost, however long it takes' do
    @relay_on = false
    show(30, STOPPED)
    assert_equal :off, @detector.phase

    @relay_on = true
    show(160, STOPPED)
    show(10, COMPRESSOR_ALONE)
    assert_equal :starting, @detector.phase
    show(5, JUST_STARTED)
    assert_equal :recovering, @detector.phase
    show(5, HEATING)
    assert_equal [:off, :starting, :recovering, :heating], @changes.map(&:last)
    assert_nil @detector.defrost_started
  end

  test 'A stop of the heat pump without the compressor running alone is not a defrost' do
    heat
    show(20, FAN_RUNNING_ON)
    show(180, STOPPED)
    show(10, COMPRESSOR_ALONE)
    show(5, JUST_STARTED)
    assert_equal [[15, :paused], [225, :recovering]], @changes
    assert_nil @detector.defrost_started
  end

  test 'A defrost already going on when the detection starts is recognised' do
    show(35, COMPRESSOR_ALONE)
    assert_equal [[5, :starting], [35, :defrosting]], @changes
    assert_equal 5, @detector.defrost_started
  end

  test 'A heat pump that does not restart after a defrost is not defrosting any more' do
    heat
    defrost_until_the_compressor_stops
    show(120, STOPPED)
    assert @detector.defrosting?

    show(5, STOPPED)
    assert_equal [360, :paused], @changes.last
    assert_equal 240, @detector.defrost_ended
    assert @detector.disturbed?
  end

  test 'Recovering lasts until the outgoing water is 2 C warmer than the return, 5 minutes at most' do
    show(300, JUST_STARTED)
    assert_equal :recovering, @detector.phase
    show(5, JUST_STARTED)
    assert_equal [305, :heating], @changes.last
  end

  test 'The phase is unknown after 20 s without a reading, and off with the relay off' do
    heat
    show(15, nil)
    assert_equal :heating, @detector.phase
    show(5, nil)
    assert_equal :unknown, @detector.phase
    assert !@detector.delivering_heat?

    @relay_on = false
    show(5, nil)
    assert_equal :off, @detector.phase

    @relay_on = true
    show(10, HEATING)
    assert_equal :heating, @detector.phase
  end
end
