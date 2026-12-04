# frozen_string_literal: true

require_relative 'boiler_base'

# Decides which heat sources are to be used for heating.
#
# It has a thermostat of its own on the external temperature, independent of
# every other thermostat of the controller: when it is cold outside the
# efficiency of the heat pump is low so the gas boiler joins it in heating.
# The gas boiler joins below the threshold and leaves above the threshold
# plus the hysteresis.
class HeatSourceSelector
  FILTER_SIZE = 50

  def initialize(external_sensor, config)
    @config = config
    @thermostat = BoilerBase::ASymmetricThermostat.new(
      external_sensor,
      0.0, @config[:combined_heating_hysteresis],
      @config[:combined_heating_threshold], FILTER_SIZE
    )
  end

  # Take a sample of the external temperature and follow config changes
  def update
    @thermostat.update
    @thermostat.set_hysteresis(0.0, @config[:combined_heating_hysteresis])
    @thermostat.threshold = @config[:combined_heating_threshold]
  end

  # :combined - heat pump and gas boiler together, :hp - heat pump alone
  def source
    @thermostat.on? ? :combined : :hp
  end

  def temp
    @thermostat.temp
  end
end
