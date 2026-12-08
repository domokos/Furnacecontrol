# Combined heating: logic and pilot notes

These notes describe the current working-tree logic and the installation as
understood on 8 Dec 2026. Configuration values below are the repository
defaults; check the installed code and configuration before a field test.
Simulations and observations are not independent safety validation.

On 8 Dec, deimos ran `CombinedHeating` during the DHW pilot. The normal DHW
target and delayed boiler bypass described below were changed locally after
that pilot; they were not part of the observed run and were not deployed by
these changes.

## Installation

The [hydraulic drawing](./hidraulika.pdf) shows the HP's own loop and the
house loop meeting at the heat exchanger. The HP loop has a 30-litre buffer
and the HP's internal water pump. The house loop has a gas boiler, an 800-litre
buffer, a DHW tank, and separate shift, DHW, radiator and floor pumps.

| Valve | Contact | Off | On |
|---|---|---|---|
| `boiler_path_valve` | Mixer controller 7 (SPA) | Bypass the gas boiler | Through the gas boiler |
| `hw_valve` | Main panel 6 | Towards shift pump and 800-litre buffer | Towards DHW pump and tank |
| Second valve on `hw_valve` contact | Main panel 6 | HP loop through 30-litre buffer | HP loop bypasses 30-litre buffer |
| `bufferbypass_valve` (two valves) | Mixer controller 8 (SPB) | Heating bypasses 800-litre buffer | Heating uses buffer |

Valve ports, positions and actual flow were verified during the pilot: they
match the drawing and worked as intended. Port A is the energized port.

The configurations in [buffer_heat.rb](../lib/boiler_controller/buffer_heat.rb)
are:

| Configuration | `hw_valve` | `bufferbypass_valve` | `boiler_path_valve` |
|---|---|---|---|
| `hpdirect` | off | off | off |
| `buffer` | off | on | on |
| `hw` (HP only) | on | on | off |
| `hw_boiler` | on | on | on |

`set_relays` writes all three contacts on a configuration change and waits
for valve movement; it does not change heat production. Callers must stop
the boiler or maintain flow before moving valves. Switch consistency checks
read back device state and rewrite mismatches.

The HP water-pump mode is controlled by holding register 41. Sniffing mode
was followed by a prolonged stop in a 6 Dec test; register 41 was returned to
0 (always on). Verify the setting rather than assuming it is still installed.

## Space heating

[heat_source_selector.rb](../lib/boiler_controller/heat_source_selector.rb)
selects combined heating below the filtered outside threshold, default
`combined_heating_threshold: -5 °C`. It returns to HP-only above the threshold
plus `combined_heating_hysteresis: 1 °C`. DHW assist selection is independent
of this decision.

- **HP-only:** the HP feeds the heating circuits using `hpdirect`.
- **Fill:** in combined heating the boiler path and buffer valves are on.
  The shift pump starts, circulation is given 8 s, and the boiler heating
  relay is enabled. Both sources are given the same rounded heating target,
  capped at 60 °C for the HP. Floor or combined radiator/floor demand adds
  3 °C before applying the 34.5 °C minimum.
- **Feed:** after the 180 s state relaxation time, fill ends when boiler
  forward exceeds the heating target by `forward_above_target` (3.3 °C).
  Both sources stop and heating is fed from the buffer. After another 180 s,
  feed ends when the buffer sensor falls below the uncorrected heating target
  minus `buffer_expiry_threshold` (2.5 °C). The controller then fills again
  or returns to HP-only heating.

The 4 Dec pilot found that defrost could end a fill through the forward
temperature rule and that the buffer sensor could remain below its empty
threshold throughout a feed. Reconsider the fill/empty criteria before
assuming effective buffer charging.

## Domestic hot water

DHW has priority over space heating. The filtered tank thermostat requests
heat when it is more than 2 °C below its weather-dependent target and stops
when it is above the target. The configured curve gives 48 °C at outside
temperatures of 25 °C and below. The target follows the curve during a run;
it is held between runs.

The gas boiler joins when the filtered tank is more than
`hw_boiler_join_multiplier` times the thermostat hysteresis band below the
curve target: defaults 4 × (2 + 0) = 8 °C. It may join during a run; once
selected, the assist decision stays latched until the run ends. The DHW
target is not raised for assistance.

### HP only

The HP is requested with a 60 °C water target. The DHW pump is on when the HP
return is more than 2 °C above the tank and the controller reports HP output
(`fan_rpm > 0` and HP relay on); otherwise it is off. There is no separate
pump hysteresis or minimum on/off time. The fan test is not a direct
measurement of heat production.

### Boiler-assisted DHW

The controller selects `hw_boiler`, starts the DHW pump, waits 8 s for
circulation, then sends the tank temperature to the boiler DHW wiper. If a
boiler was already firing for buffer fill, it is kept firing while the
changeover maintains circulation. The HP remains requested. The wiper follows
the tank while boiler DHW production is active.

At HP return **≥ 50 °C**, the boiler heating relay is switched off and the
DHW wiper is set to the 65 °C idle value. The HP and DHW pump remain on.
This threshold is `hp_max_watertemp - hp_hw_cutoff_margin` (60 − 10 °C).
After 60 s of continuous suspension during DHW, the boiler path is bypassed.
If return falls below 50 °C before that, bypass is cancelled and assistance
resumes. If the path has already been bypassed, it is restored and return is
checked again before the tank temperature is sent to the wiper.

The operator reports a manufacturer HP temperature limit of 65 °C and that
the HP has reasonable self-protection. The operator's assessment is that the
HP limit is not a concern once boiler heat input is cut off: the controller
commands both the boiler heating relay off and the DHW wiper to its 65 °C
idle value. The HP itself remains requested. These commands do not independently
prove that the burner has stopped or that residual boiler heat cannot reach
the HP; the controller also does not directly enforce an HP-outlet limit.

There is no separate cutoff hysteresis, so the boiler can cycle around the
threshold. On initial entry to assisted DHW the boiler is requested before
the next control evaluation checks the cutoff. The HP return reading is
cached for `hp_bus_values_read_period` (10 s); a read failure logs a fatal
error, requests shutdown and returns the last reading. There is no separate
HP-outlet hard limit or warning in this logic.

### End of demand

At the end of DHW the boiler wiper is set to 65 °C and the controller waits
8 s before the next buffer state. If heating resumes, the controller returns
to direct heating, fill or buffer feed as appropriate. After assisted DHW
into buffer feed, the shift pump is scheduled off after 80 s.

If all demand ends after boiler-assisted DHW, post-circulation is
temperature-based:

- In heat-and-DHW mode, circulate through the boiler into the buffer until
  boiler forward minus return is below 5 °C.
- In DHW-only mode, circulate through the tank until that difference is below
  5 °C or boiler forward is below tank temperature plus 4 °C.

New demand can affect these transitions, subject to the heating state-machine
relaxation timer. The transition to off includes a 10 s pump shutdown delay.

## Defrost

[hp_base.rb](../lib/boiler_controller/hp_base.rb) detects HP phases from
periodic fan and compressor readings. The detector reports `paused` first and
confirms `defrosting` after 30 s of compressor operation with the fan stopped.
Phase changes are logged and exposed through `hp_phase` and `hp_defrost`;
Home Assistant displays both phase and defrost state. The detection is
inferred, not a dedicated HP defrost register.

The heating logic does not react directly to the detected phase:

- In HP-only DHW, the fan-based pump rule normally stops the DHW pump during
  defrost. The actual valve configuration depends on the transition timing.
- In boiler-assisted DHW, the DHW pump remains on and the boiler follows the
  return-temperature cutoff; defrost alone does not stop assistance.
- In space heating, the heating circuits remain in their selected path.

Historical HA data showed especially cold HP-loop water when defrost followed
the heating-to-DHW transition. On 6 Dec one observed case reached 5 °C return
and 3 °C outlet. Monitor the HP's forward and return water temperatures and
verify the manufacturer's lower-temperature limits; neither the phase
detector nor the current control logic is an independent freeze-protection
system. The exchanger sensor is a manufacturer-only sensor and is not used
for this water-temperature assessment.

## Pilot observations

These are observations of the then-deployed software, not guarantees about
the current working tree.

- **4 Dec, space heating:** valve and start/stop sequences were observed.
  Buffer fill and feed behavior need further investigation, particularly
  under defrost and concurrent house demand.
- **Assisted space heating:** boiler flame control was observed and verified
  to work as intended.
- **8 Dec, HP-only DHW:** demand ran 19:15:57–19:29:33. The boiler stayed
  unselected; the DHW pump cycled briefly at startup, then remained on until
  19:29:43. The tank reached the 48 °C target and house heating resumed.
- **8 Dec, assisted DHW:** demand ran 19:45:46–20:22:18. Defrost was
  detected before assistance joined. Assistance joined at 19:50:06 and the
  DHW pump started at 19:50:16.
  At 19:52:52, HP return was logged at 51 °C and the controller sent the
  65 °C idle value to the boiler wiper. Boiler forward subsequently fell
  from an observed 68 °C to about 50 °C. Boiler flame control during the run
  was observed and verified to work as intended. HP outlet was later logged
  at 61 °C against a 60 °C target. The
  then-deployed logic raised the DHW target to 51 °C; the tank reached it and
  the DHW pump stopped at 20:22:28. House heating resumed.

Both DHW runs returned to house heating. The observations confirm those
specific operating cases, not the exact threshold boundaries or all starting
conditions. Defrost occurred before boiler assistance joined.

## Operation and diagnostics

- The service is `boilercontrol`. The [install script](../install) overwrites
  `/etc/boiler_controller/boiler_controller.yml` and installs code, but does
  not restart the service. Check the installed revision and settings; do not
  infer deployment from the local working tree.
- Controller and heating logs are in `/var/log/boiler_controller/`; heating
  blocks are normally logged every 15 s. Logs rotate, so preserve pilot
  evidence before it is lost.
- Home Assistant polls controller REST values and also displays HP readings.
  The optional HP register logger is disabled by default; its settings and
  `hp_register_log_blocks` are in
  [boiler_controller.yml](../etc/boiler_controller/boiler_controller.yml).
- Run controller tests with `bundle exec rake test`. The simulated safety
  rules in [sim_helper.rb](../test/sim_helper.rb) check command sequences,
  not actual valve positions, flow or burner operation.
- The living-room wood-fired tiled stove can produce real readings of
  28–31 °C independently of the central heating.

## Open checks

- Verify the unchanged assisted-DHW target with the updated code.
- Verify the 60 s bypass, its cancellation if assistance resumes during the
  delay, and path restoration before boiler restart after bypass.
- Verify boiler assistance resumes when HP return falls below 50 °C. This may
  be uncommon after cutoff during stable, ramped-up HP operation, but a
  defrost, HP pause or changed load could cause the return to fall.
- Observe defrost while boiler assistance is active.
- Verify post-circulation when all demand ends after assisted DHW; the two
  observed runs instead returned to house heating.
- Verify threshold boundaries and other starting conditions not covered by
  the two DHW runs. Tests do not establish physical burner or flow behavior.
- Determine acceptable HP forward and return water temperatures during defrost
  and whether the controller should respond to detected defrost.
- Reconsider buffer fill and expiry criteria with both heat sources operating.
