# Combined heating: setup, logic and pilot notes

Working notes for the `CombinedHeating` branch: the gas boiler joins the heat
pump in heating when it is cold outside and in hot water production when a lot
of heat is needed. They also cover the heat pump defrost detection, which is
on `RefineHP` too. Written on 5 Dec 2026 after the first pilot run; the code
logic below was updated on 8 Dec 2026. Production and pilot observations are
dated separately and do not establish the current state of deimos.

## State on 7 Dec 2026

- **Production (deimos):** runs `RefineHP` (`f3ee146`) since 6 Dec 20:03:57,
  heat pump only, with the phase and defrost detection. The register logger
  is switched off. Combined heating ran there only for the pilot on 4 Dec and
  was reverted that day at 22:44 with a clean stop.
- **`test.rb` on deimos:** uncommitted local edit. Its `test` mode sets the
  buffer-fill valves and runs the shift pump until Ctrl-C. It never switches
  the heater relay on.
- **Branches at the time:** `RefineHP` was at `f3ee146`; `d12f3a9` was a
  reference point for `CombinedHeating`, with `RefineHP` merged in. The
  `CombinedHeating` code has since changed, including its assisted hot water
  cutoff. This section does not claim that later code was deployed to deimos.
- **Reference commits:** `RefineHP` = production, heat pump only. `bbf5321`
  (Oct 2022) = gas boiler with buffer cycling, the behaviour being restored.
- **Hydraulic drawing:** [hidraulika.pdf](./hidraulika.pdf) carries the valve
  names of the code since 7 Dec. The names agree with the code (see
  Installation); they have not been checked against the pipes.

## Environment

- **Production host:** `ssh boiler@deimos` (sudo available), repo in
  `~/git/Furnacecontrol`, Ruby 3.0.2, finite_machine 0.14.0.
- **Deploy:** `git pull`, `sudo ./install`, then start or restart
  `boilercontrol`. Install overwrites
  `/etc/boiler_controller/boiler_controller.yml` and does not restart the
  service.
- **Revert:** stop the service, `git checkout RefineHP`, `sudo ./install`,
  start. Verified to give a tree identical to a pristine `RefineHP` install.
- **Service:** stop goes through the REST API and took 23 to 42 s of a 60 s
  limit. Restart on failure waits 180 s.
- **REST (plain HTTP, 192.168.130.8:4567):** `GET /current:<name>`,
  `GET /log:on|off`, `PATCH /reload`, `GET /shutdown`. Home Assistant reads it.
- **Logs:** `/var/log/boiler_controller/boiler_controller.log` and
  `boiler_heating.log` (a block every 15 s). They rotate at about 1 MB, so the
  raw readings of a pilot run have to be copied away to be kept.
- **Home Assistant:** polls the REST values every 30 s and keeps about ten
  days of history. That history is the only record of the heat pump readings;
  the controller logs do not hold them.
- **Tests:** on `CombinedHeating`, `bundle exec rake test` (after
  `bundle install`). On deimos, from the repo root:
  `/usr/bin/ruby -W0 -e 'Dir["test/test_*.rb"].sort.each { |f| require File.expand_path(f) }'`
  `RefineHP` has no Rakefile and no simulation: its two tests,
  `test/test_hp_register_logger.rb` and `test/test_hp_defrost_detector.rb`,
  are run one by one with `ruby`.
- **Firmware source:** `/home/doma/git/RS485_device` (branch `integrate_HP`)
  holds the register maps and sensor wiring of the bus devices. Reference
  only, not to be changed as part of this work.

## Installation

| Bus device | Registers that matter |
|---|---|
| Main panel (11) | Sensors on one shared 1-Wire bus: 1 hot water, 2 basement, 3 output (after the buffer), 4 buffer. 6 hot water valve (the contact also moves the valve of the 30-litre buffer), 9 shift pump, 10 hot water pump, 13 heater relay, two boiler wipers |
| Mixer controller (12) | Sensors: 1 mixer, 2 heating return, 3 boiler forward, 4 boiler return. 7 (contact SPA) boiler path valve, 8 (contact SPB) buffer valves |
| HP controller (13) | 5 heat pump on/off relay. The other relays and inputs are defined but not used by any logic |
| Heat pump | Chofu, Modbus on `/dev/ttyHPBUS`. Maximum water temperature 60 °C. It defrosts on its own schedule; the controller has no influence on that, and no register tells that it is defrosting |

The hydraulics as drawn in [hidraulika.pdf](./hidraulika.pdf):

- **Two loops meet in the heat pump exchanger.** The heat pump's own loop
  runs from the heat pump to the exchanger and back, moved by the heat pump's
  own water pump (the one it reports over Modbus). The 30-litre buffer sits on
  that loop, on the way back to the heat pump. The house side is moved by the
  hot water pump, the shift pump and the radiator and floor pumps.
- **Five three-way valves on three contacts.** The names below are the ones
  on the drawing and in the code.

| Valve | Contact | Where | Off | On |
|---|---|---|---|---|
| `boiler_path_valve` | Mixer controller 7 (SPA, "HW_HP_ONLY") | Right after the exchanger | Past the gas boiler, to the hot water pump | Through the gas boiler |
| `hw_valve` | Main panel 6 ("contact 2 on main board") | After the gas boiler | To the shift pump and the 800 l buffer | To the hot water pump and the tank |
| `hw_valve`, second valve on the same contact | Main panel 6 | On the heat pump's loop, at the 30-litre buffer | Through the 30-litre buffer | Past it, so that it is not heated to 60 °C during hot water production |
| `bufferbypass_valve`, two valves in tandem | Mixer controller 8 (SPB, "Usebuffer") | Supply side: at the top outlet of the 800 l buffer. Return side: on the heating return | Supply comes on the direct line from the exchanger, the return goes past the buffer | Supply comes from the buffer, the return goes into it |

- **Port A is taken to be the "on" port of every valve.** The drawing marks
  the ports A and B but not which one is energised; the code only fits the
  drawing with A.
- **Valve settings and the path of the water** (`RELAY_CONFIGS` in
  [buffer_heat.rb](../lib/boiler_controller/buffer_heat.rb); `RefineHP` only
  uses the first and the third):

| Setting | `hw_valve` | `bufferbypass_valve` | `boiler_path_valve` | Path |
|---|---|---|---|---|
| Heat pump direct | off | off | off | Exchanger, direct line, heating circuits |
| Fill through the gas boiler | off | on | on | Exchanger, gas boiler (Immergas Victrix R), shift pump, 800 l buffer. The heating circuits draw from the buffer |
| Hot water, heat pump alone | on | on | off | Exchanger, hot water pump, tank |
| Hot water with the gas boiler | on | on | on | Exchanger, gas boiler, hot water pump, tank |

- **In hot water with the heat pump alone the `hw_valve` after the gas boiler
  is not in the path of the water:** the water reaches the tank through the
  off port of `boiler_path_valve`. The contact then only switches the
  30-litre buffer out of the heat pump's loop.
- **Boiler path valve on = water goes through the gas boiler:** confirmed on
  the installation during the pilot.
- **Names that mislead in the code and in the logs:**
  - On `RefineHP` the boiler path valve is `hw_hp_only_valve` and is logged as
    "Forward three-way valve", the same name as the hot water valve. `RefineHP`
    never drives it, so every such log line there is the hot water valve. On
    `CombinedHeating` it is logged as "Gas boiler path three-way valve".
  - The code describes the buffer valves as "after the heat exchanger and
    after the buffer output". Neither of the two sits right after the
    exchanger; the table above gives their places on the drawing.
- **Mixing valve of the floor circuit:** it is not a valve with two positions.
  It is moved by two motor contacts (mixer controller 5 and 6).
- **Water pump settings of the heat pump:** holding registers 41 to 44.
  Register 41 selects the mode of the heat pump's water pump: 0 = always on,
  2 = "sniffing cycles", in which the pump only runs from time to time.
- **Sniffing mode does not work on this heat pump and is probably buggy on
  the Chofu. Leave register 41 at 0.** It was tried by hand on 6 Dec 2026
  from 18:57 to 19:34, with 1 minute on and 30 minutes off (registers 42 and
  43). After the next defrost ended at 19:10 the compressor did not start
  again although hot water was being requested, and the water pump stopped
  about 19:21. The heat pump stayed stopped for 24 minutes and started 12 s
  after register 41 was set back to 0. Registers 42 to 44 still read 1, 30
  and 1 when they were last logged at 20:03 that day, against 3, 5 and 3
  before.
- **Buffer sensor (main panel register 4):** sits below the buffer outlet. It
  lags when the buffer fills and leads when it empties.
- **Gas boiler:** error code 10 = no flow. Its minimum output is too high to be
  carried away by the radiator and floor circuits alone, which is why the
  buffer is cycled whenever it heats.

## How valve and switch states are kept

- **The microcontrollers hold the state.** A valve or switch state written on
  the bus is stored in the output register of the microcontroller (the pin
  register on the mixer controller, the shift register buffer on the main
  panel), and that register drives the valve directly.
- **Sending the same state again is safe.** The microcontroller knows from its
  stored state whether anything has to change.
- **The check process keeps the system synchronized.** It periodically reads
  every switch from its device and rewrites it if it differs from what the
  controller holds.
- **Consequence for the code:** remembering a valve's state in the controller
  and writing only on a change is not needed, and it makes the code harder to
  read. Write the wanted state.
- **Where the code stands:** on `CombinedHeating` `set_relays` writes all
  three valve contacts on every configuration change through `Switch#force`;
  it does not write or wait when the requested configuration is unchanged.
  `Switch#on` and `Switch#off` still compare with the remembered state before
  writing, and `set_relays` on `RefineHP` uses those.
- **Loss of communication:** the microcontrollers switch everything off when no
  command or ping arrives, so a dead controller leaves a defined state.

## Software

All in [lib/boiler_controller](../lib/boiler_controller).

- [heating_controller.rb](../lib/boiler_controller/heating_controller.rb):
  main loop, demand (`:HW` over `:RAD`/`:RADFLOOR`/`:FLOOR`), targets, pumps
  and zone valves. Devices are wired in
  [heating_devices.rb](../lib/boiler_controller/heating_devices.rb).
- [heating_sm.rb](../lib/boiler_controller/heating_sm.rb): off, heating,
  postheating, posthwing.
- [buffer_heat.rb](../lib/boiler_controller/buffer_heat.rb) and
  [buffer_sm.rb](../lib/boiler_controller/buffer_sm.rb): heat production.
  States: off, hpdirect, normal (fill), frombuffer (feed), hw.
- [heat_source_selector.rb](../lib/boiler_controller/heat_source_selector.rb):
  decides whether the gas boiler joins in heating.
- [hot_water_policy.rb](../lib/boiler_controller/hot_water_policy.rb): decides
  the hot water target and whether the gas boiler joins.
- [hp_base.rb](../lib/boiler_controller/hp_base.rb): holds
  `RegisterChangeLogger`, the diagnostic logger of the heat pump registers,
  and `DefrostDetector`, which follows what the heat pump is doing. See the
  two sections below. Both are fed by
  [heatpump.rb](../lib/boiler_controller/heatpump.rb).
- [test/sim_helper.rb](../test/sim_helper.rb): fake devices, simulated time and
  safety rules checked after every action. The scenario tests are the
  `test/test_*.rb` files. The wiring inside `HeatingController` has no
  permanent test.

## Heat pump register logger (diagnostic, on both branches)

- **Result (6 Dec 2026): no register of the heat pump tells a defrost.** The
  logger ran on deimos from 09:39 to 20:03 through ten defrosts.
  - Discrete inputs 0 to 126: only input 4 changed, from 0 to 1 at every start
    of the controller, together with the operating mode (input register 10,
    holding register 95). It follows the switch-on, not a defrost.
  - Coils 0 to 126: none changed. Nine are set (1, 7, 13 to 16, 22, 34, 36).
  - Input registers 35 to 126: all read zero.
  - Input registers 10 to 34 and holding registers 0 to 126 (logged from
    10:51): only the mode, the setpoint the controller writes (holding
    register 2), the exchanger temperature (input register 32), the indoor
    temperature (input register 33) and the pump settings changed by hand.
  - Nothing answers above address 126.
  - A bit set for less than about 5 seconds could have been missed; a state
    lasting through a defrost could not.
- **Purpose:** find out whether a register of the heat pump tells that it is
  defrosting. The published register tables
  ([aerona-chofu-ashp/modbus](https://github.com/aerona-chofu-ashp/modbus))
  name no such register, but most discrete inputs and coils have no known
  meaning.
- **Where:** written on `RefineHP`, as that is the branch in production, and
  merged into `CombinedHeating`.
- **What it does:** every 5 seconds it reads the registers listed in
  `hp_register_log_blocks` and logs each change together with the fan speed,
  the compressor speed and the temperatures read in the same pass.
- **Switch:** `hp_register_log_enabled`, off as shipped and off on deimos
  since the install of 6 Dec 20:03. It and the list of
  registers take effect on reload (`boilercontrol_reload`), no restart is
  needed. Install overwrites the config file, so set the switch in the repo
  before installing or in `/etc/boiler_controller/boiler_controller.yml`
  after it. Switching it off and on starts the logger afresh.
- **Log:** `/var/log/boiler_controller/boiler_hp_registers.log`, rotated like
  the other logs.
- **A line:** the phase and the readings, then what changed, for example
  `phase=compressor_only fan=0 comp=50 ... | phase:running>compressor_only | DI17:0>1`.
  DI = discrete input, C = coil, IR = input register, HR = holding register.
- **Phases:** `running`, `fan_only`, `compressor_only`, `stopped`. The fan
  stopped with the compressor running (`compressor_only`) is the middle of a
  defrost. Every phase change is logged, also when no register changed.
- **Finding a candidate:** count the changes per register with
  `grep -o '[A-Z]*[0-9]*:[0-9]*>[0-9]*' boiler_hp_registers.log | sort | uniq -c`,
  then grep for a register to see the phases its changes come with.
- **It must not disturb the controller:** a failing read is logged and never
  raised, and it is not repeated when the heat pump does not answer (1 s at
  most). A line of `hp_register_log_blocks` that fails three times in a row
  is given up as a whole; the log tells which, and the line can then be
  narrowed in the config.
- **Measurements are muted:** a register that takes more than 8 different
  values is no longer logged.
- **Test:** `ruby test/test_hp_register_logger.rb`, it needs no other file of
  the controller.

## Heat pump phase and defrost detection (on both branches)

- **Why:** the register logger found no register that tells a defrost. The
  old flag, fan and compressor stopped with the relay on, was true for about a
  quarter of a defrost and during every start of the heat pump.
- **What it does:** `HPBase::DefrostDetector` in
  [hp_base.rb](../lib/boiler_controller/hp_base.rb) follows the phase of the
  heat pump. [heatpump.rb](../lib/boiler_controller/heatpump.rb) feeds it every
  5 seconds with the relay state and input registers 0 to 9 read in one
  request. It is started from `HeatingController#initialize`.
- **Phases:** `off` (relay off), `starting`, `heating` (fan and compressor
  run), `paused` (the heat pump stopped by itself), `defrosting`,
  `recovering` (after every compressor start, until the outgoing water is
  2 °C above the return, 5 minutes at most), `unknown` (no reading for 20 s).
- **A defrost:** compressor stops, fan stops about 25 s later, the compressor
  runs against the stopped fan for about 3 minutes from about 50 s, a stop of
  about 50 s, then heating restarts. The stop shows as `paused` at once and
  becomes `defrosting` when the compressor has run against the stopped fan for
  30 s. A defrost cannot be told from another stop any earlier.
- **What the rule rests on:**
  - Ten defrosts read every 5 s on 6 Dec 2026: the compressor ran against the
    stopped fan for 162 to 208 s, starting 46 to 58 s after it had stopped.
    In ten normal starts it did so for 12 s at most.
  - Ten days of Home Assistant history at 30 s: 60 s of it in a row occurred
    in all 221 defrosts and in none of the 35 other stops.
- **Other stops:** the heat pump also stops by itself for about 3 minutes
  without defrosting, mostly in mild weather. Those stay `paused`.
- **For the heating logic:** `heatpump.defrost_detector` gives `phase`,
  `since`, `defrosting?`, `delivering_heat?` (heating or recovering),
  `disturbed?` (paused, defrosting or recovering), `defrost_started` and
  `defrost_ended`. Nothing in the heating logic uses it yet; `hp_outputs_power`
  still works from the fan speed.
- **REST:** `hp_defrost` is DEFROST only in the `defrosting` phase, `hp_phase`
  gives the phase. Home Assistant's "HP Defrost State" reads `hp_defrost` and
  now shows one spell of about 3.5 minutes per defrost. It had no sensor for
  `hp_phase` on 6 Dec.
- **Log:** every change of the phase goes into the controller log as
  `HP phase: heating > paused after 2250 s | fan=... comp=...`.
- **Settings:** `hp_phase_poll_period`, `hp_defrost_confirm_time`,
  `hp_defrost_restart_time`, `hp_recovery_delta_t`, `hp_recovery_max_time`,
  `hp_phase_stale_time`. They take effect on reload.
- **Test:** `ruby test/test_hp_defrost_detector.rb`, it needs no other file of
  the controller.
- **In production since 6 Dec 2026 20:03:57.** Until 7 Dec 08:50 the heat
  pump stopped 16 times and each stop was reported as a defrost: `paused` at
  the stop, `defrosting` 66 to 86 s later, held for 192 to 222 s. The one
  start of the heat pump was not taken for a defrost and no read failed. The
  first two defrosts were compared with the readings in Home Assistant; the
  others have not been scored against anything independent.

## What a defrost does to the water

The controller does not react to a defrost. What happens depends on what it
is producing at that moment. The figures are from the 230 defrosts in the
Home Assistant history of 26 Nov to 6 Dec 2026; the temperatures are the heat
pump's own, on its loop.

| | Heating | Hot water |
|---|---|---|
| Defrosts | 204 | 26 |
| Radiator and floor pumps | Keep running | Off, zone valves closed |
| Hot water pump | Off | Stops for the defrost |
| 30-litre buffer | In the heat pump's loop | Switched out |
| Return before the stop | 26 to 39 °C | 32 to 53 °C |
| Drop of the return | 3 to 10 °C, median 7 | 27 to 38 °C, median 34 |
| Coldest return | 23 °C | 5 °C |

- **Heating:** nothing is switched. The house water and the 30-litre buffer
  give the heat for the defrost, and the heating circuits get the cooler
  water for about four minutes.
- **Hot water by the heat pump alone:** the heat pump defrosts on its own
  loop alone. The hot water pump only runs while the fan runs and the heat
  pump's return is more than 2 °C above the tank (`control_hp_only_hw` in
  [buffer_heat.rb](../lib/boiler_controller/buffer_heat.rb); on `RefineHP`
  the same lines are in `evaluate_heater_state_change`). The rule keeps
  cool water out of the tank; that it stops the pump in a defrost is a side
  effect of the fan test. On 6 Dec the pump was off from 08:01:02 to 08:09:25
  around one defrost. In boiler-assisted hot water, the controller keeps the
  hot water pump on; it does not apply this fan-based pump rule.
- **The drop in hot water is about the same whatever the temperature before
  it,** so the coldest point is that temperature minus about 34 °C.
- **Coldest case: a defrost right after the switch from heating to hot
  water,** when the loop is still at heating temperature. All four defrosts
  that took the return under 10 °C (1, 2, 3 and 6 Dec) began within 30 s of
  the switch. On 6 Dec at 20:48 the return fell to 5 °C, the outgoing water to
  3 °C and the exchanger sensor to 0 °C. The limits of the heat pump are not
  known here.
- **Possible reactions, none implemented:** the detector reports `paused`
  about 50 s before the compressor starts running against the stopped fan,
  and the valves need 10 s to move.
  - Switch `hw_valve` off for the defrost: the 30-litre buffer is back in the
    loop. With the heat pump alone the other valve on that contact is not in
    the path of the water, so the hot water is not led elsewhere. With the gas
    boiler in hot water production it would send the water to the 800 l
    buffer. The cooler water of the 30-litre buffer then mixes into the loop,
    which is what the wiring was made to avoid.
  - Keep the hot water pump running: the heat is taken from the tank.
- **The only effect a defrost has on the controller today** is on timing:
  while the heat pump heats alone, the basement and cold-outside thermostats
  do not count their on-time with the fan stopped.

## Logic on `CombinedHeating`

- **Heat source:** a thermostat of its own on the outside sensor. Combined
  below `combined_heating_threshold` (-5), back to heat pump only above the
  threshold plus `combined_heating_hysteresis` (1).
- **Heat pump only:** heating uses the `hpdirect` configuration and bypasses
  the gas boiler and buffer.
- **Fill:** buffer valves and boiler path valve on, shift pump on, 8 s wait,
  then heater relay and heat pump on. Both sources get the same target
  (target plus 3 °C for floor or combined radiator/floor demand, without
  that overshoot for radiator-only demand; the result has a minimum of
  34.5 °C and is rounded up to 0.5 °C). The heat pump target is capped at
  60 °C.
- **Fill ends** when the boiler forward sensor exceeds the setpoint plus
  `forward_above_target` (3.3) after the 180 s relaxation time. This is the
  `bbf5321` rule.
- **Feed:** both sources off. It ends when the buffer sensor is below the
  target minus `buffer_expiry_threshold` (2.5) after 180 s. Combined mode is
  only left at the end of a feed.
- **Hot water:** requested when the filtered tank temperature falls more than
  2 °C below the curve target (48 °C in cold and mild weather); demand ends
  when it rises above the target. The heat pump works alone unless the tank
  is more than 4 x 2 = 8 °C below the plain target. Then the gas boiler
  joins and the target is raised by 3 °C (typically to 51 °C). This assist
  decision is independent of the outside-temperature selector for combined
  space heating; it can also join during a run. Once joined, the assist
  selection stays latched until the run ends, although boiler production can
  be suspended by the return-temperature cutoff.
- **Assisted hot water:** the heat pump is given the 60 °C target and switched
  on. With the boiler stopped, the valves move through the boiler to the
  tank, the hot water pump starts, and after 8 s the boiler's HW wiper is
  given the measured tank temperature. While boiler HW production is active,
  the wiper continues to follow the tank sensor.
- **Assisted hot water during a fill:** the gas boiler keeps firing. Only the
  hot water valve turns, with both pumps running meanwhile.
- **Heat pump protection in assisted hot water:** at 50 °C return water the
  gas boiler heating relay is switched off and the HW wiper is set to the
  65 °C idle value; the heat pump and hot water pump are left on. Boiler HW
  production resumes by restoring the measured tank temperature to the
  wiper when the return falls below 50 °C. There is no separate hysteresis
  band, so it can cycle around the threshold. On entering assisted HW, the
  boiler is started before the next control evaluation checks this cutoff.
  The threshold is `hp_max_watertemp - hp_hw_cutoff_margin` (60 - 10 °C).
  It is an on/off response, not gradual derating, and there is no separate
  outlet-temperature hard limit or warning in this logic. The HP return
  sensor is cached for `hp_bus_values_read_period` (10 s); a read failure
  logs a fatal error, requests shutdown and returns the last reading.
- **End of hot water:** the HW wiper is set to 65 °C and the controller waits
  8 s before the next buffer state. If heating resumes, it resumes filling
  or uses the buffer as appropriate; when entering `frombuffer` after
  boiler-assisted HW, the shift pump is scheduled off after 80 s to carry
  residual heat into the buffer.
- **End of all demand after boiler-assisted hot water:** in heat-and-HW mode
  the controller circulates through the boiler into the buffer until boiler
  forward minus return is below 5 °C. In HW-only mode it circulates through
  the tank until that difference is below 5 °C or boiler forward is below
  tank temperature plus 4 °C. These are temperature-based, not fixed-duration
  post-circulation states. On transition to off, the pumps remain on during
  the configured 10 s shutdown delay. New demand can also affect these
  transitions, subject to the heating state-machine relaxation timer.
- **Shutdown:** the valves are put to rest, because `RefineHP` never drives the
  boiler path valve.

## Rules for this code

- `set_relays` only manipulates the hydraulic circuit and never the heat
  production. Its callers keep water flowing through a firing gas boiler or
  stop it first.
- No read-back or extra logging of valve positions.
- There is no cross-sensor plausibility check; the bus temperature sensor
  rejects readings outside -55 to 125 °C and retains the last valid value.
- The `bbf5321` "buffer full" rule stays until it is reconsidered (see below).
- On production: read only unless asked, and never fire the gas boiler in an
  experiment.
- finite_machine runs the exit and enter actions again on a transition into
  the current state, so only fire an event when the state changes.

## Pilot findings (4 Dec 2026, threshold set to 0, -1 °C outside)

- **Hardware faults found and fixed:** the buffer sensor had no 5 V (it read a
  constant 85.0 °C), the flow sensor of the gas boiler was stuck, the boiler
  return sensor was not attached.
- **Worked:** start and stop sequences, valve positions, the same target to
  both sources, the gas boiler steady at its minimum output adding about 8 °C.
- **A heat pump defrost ends the fill.** The boiler inlet drops about 10 °C,
  the gas boiler overshoots, and the "buffer full" limit trips about four
  minutes later. The fills lasted 7 and 38 minutes.
- **The feeds lasted only the 180 s timer.** The buffer sensor was still under
  the "empty" level at each trip.
- **Supply dip:** the supply to the heating holds for about two minutes into a
  feed, then falls about 4 °C until the gas boiler is back.
- **Sensor offset:** the boiler forward sensor reads about 1.6 °C above the
  display of the gas boiler.
- **Start-up overshoot:** about +3 °C, four to five minutes after ignition.
- **Shift pump flow:** lowering it raises the temperature rise across the gas
  boiler.
- **Setpoint flips by 0.5 °C** when target + 3 sits on a rounding boundary.
- **The buffer does not charge** while radiators and floor both draw.

## Open

- Reconsider the "buffer full" rule now that two sources feed the loop. Ideas:
  a sensor low in the buffer, or a sensor on the buffer return.
- As of the 7 Dec pilot notes, assisted hot water, post-heating and the return
  to heat-pump-only heating had not been run on the installation. The later
  return-temperature boiler cutoff has not been validated by those pilot
  observations either.
- Check the valves on the installation: which valves move with which contact,
  and which port is open when the contact is on. The drawing and the code
  agree with each other, but neither has been compared with the pipes since
  the names were added, and port A as the "on" port is an assumption.
  Assisted hot water depends on it: with the valves the other way round the
  gas boiler would fire without flow.
- Decide what to do about the near-freezing water in defrosts during hot
  water production (see "What a defrost does to the water").
- Defrost detection: score a week of production against the readings in Home
  Assistant, then let the heating logic use it in place of `hp_outputs_power`
  and for the "buffer full" rule. Add a Home Assistant sensor for `hp_phase`.
- Seen once on 6 Dec after the 20:03 restart and to be watched: the hot water
  tank read 36.6 °C for one log block at 20:10 between 48.8 °C before and
  after, which started a hot water run of 12 seconds, and two wiper
  mismatches of the main panel were logged at 20:13 and 20:14. The cause is
  not known.
- The living room has a wood fired tiled stove, typically fired once a day,
  which stores heat for a long time. Readings of 28 to 31 °C there are real
  and say nothing about the heating; the living room thermostat rarely calls
  for the radiators.
