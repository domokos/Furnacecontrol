# frozen_string_literal: true

# Decides the HW target and whether the gas boiler aids the heat pump in
# HW production.
#
# The plain target comes from the HW curve which lowers it in warm weather.
# The heat pump alone tops the tank up to the plain target. When the tank is
# below the plain target by more than a multiple of the hysteresis band of the
# HW thermostat a lot of heat is needed: the gas boiler joins in. Once joined,
# the gas boiler stays until the HW run is over. The tank target is the same
# whether or not the boiler joins.
class HotWaterPolicy
  attr_reader :boiler_joined

  def initialize(thermostat, config)
    @thermostat = thermostat
    @config = config
    @boiler_joined = false
    @producing = false
  end

  # Follow config changes of the HW thermostat
  def update_config
    @thermostat.set_hysteresis(@config[:hw_thermostat_down_hysteresis],
                               @config[:hw_thermostat_up_hysteresis])
  end

  # The gas boiler joins when the tank is below the plain target by more
  # than this
  def join_gap
    @config[:hw_boiler_join_multiplier] *
      (@thermostat.down_hysteresis + @thermostat.up_hysteresis)
  end

  # To be called in every cycle while HW is being produced
  def producing(plain_target)
    @producing = true
    @boiler_joined = true if plain_target - @thermostat.temp > join_gap

    @thermostat.threshold = plain_target
  end

  # To be called in every cycle while HW is not being produced.
  # The target is only touched at the end of a HW run to avoid sneak
  # climbing of the HW target with the external temperature.
  def idle(plain_target)
    return unless @producing

    @producing = false
    @boiler_joined = false
    @thermostat.threshold = plain_target
  end
end
