<img src="assets/icon.svg" width="64" height="64" alt="">

# EngineSound

A drivable Mac app that produces the sound of a combustion engine from physics. Pick an engine, start it, and drive it with throttle, clutch and gears; listen from anywhere around the car.

No recording of a running engine is played back. The sound is computed: gas flowing through cylinders, valves, pipes and silencers, the knocks of the moving parts, and the path from the car to your ears.

## Run it

Needs macOS 14 or later on Apple Silicon and the Command Line Tools (`xcode-select --install`). Xcode is not needed.

```
Scripts/make_app.sh          # builds build/EngineSound.app
open build/EngineSound.app
```

To render a WAV file without the app:

```
swift build -c release
.build/release/esrender --list
.build/release/esrender lamborghini-aventador-svj rev svj.wav --listener -4,1,1.4
```

`esrender <engine> idle|rev|drive|pull [file.wav] [--listener x,y,z] [--mix exhaust,intake,mechanical] [--raw] [--no-road] [--mic] [--threads 6] [--rate 96000]`

## The cars

Each definition is a real car, from published figures where they exist and estimates where they do not (pipe and silencer sizes, mostly). Sources are in `.scratch/engine-sound-simulator/assets/vehicle-research/`.

| Engine definition | Car |
|---|---|
| `vw-type1-1300` | Volkswagen Beetle 1300, 1972, carburettor |
| `yamaha-sr500` | Yamaha SR500 single |
| `honda-s2000` | Honda S2000 (F20C, VTEC) |
| `ford-mustang-gt` | Ford Mustang GT 5.0 (Coyote V8), active exhaust open |
| `lamborghini-aventador-svj` | Lamborghini Aventador SVJ (6.5 litre V12) |
| `lamborghini-aventador-svj-straight-pipe` | The same SVJ with catalysts and silencer removed: each bank in one open pipe to its own tip |
| `lamborghini-aventador-svj-equal-length` | The same SVJ with an equal-length race exhaust designed here for the highest pitch: twelve 720 mm primaries, all twelve cylinders into one collector, no catalysts or silencer |
| `subaru-wrx-sti` | Subaru WRX STI (EJ257, turbocharged flat four) |
| `lexus-lfa` | Lexus LFA (1LR-GUE, 4.8 litre 72 degree V10, ten throttles) |
| `chevrolet-corvette-z06-c8` | Chevrolet Corvette Z06, C8 (LT6, 5.5 litre flat-plane V8) |
| `chevrolet-corvette-zr1-c7` | Chevrolet Corvette ZR1, C7 (LT5, 6.2 litre V8 with its Eaton R2650 supercharger) |
| `ferrari-458-italia` | Ferrari 458 Italia (F136 FB, 4.5 litre flat-plane V8) |
| `ferrari-812-superfast` | Ferrari 812 Superfast (F140 GA, 6.5 litre 65 degree V12), silencer valves open |
| `ferrari-812-superfast-novitec` | The same 812 with Novitec's race exhaust: 100-cell sport catalysts, a crossover, straight-through boxes, no flaps |
| `toyota-supra-2jz-1000hp` | A typical 1,000 hp Supra: built 2JZ-GTE, one 92 mm turbo at 2.7 bar, no blow-off valve (it flutters), screamer pipe |

`pull` is three full-throttle pulls in second gear, each ended by snapping the throttle shut at boost: the test for surge.


## What is inside

| Folder | What it holds |
|---|---|
| `Sources/EngineCore` | The simulation core, in C. One file, `core.c`; the interface is `include/enginecore.h` |
| `Sources/EngineKit` | The Engine definition format and a thin Swift wrapper around the core |
| `Sources/EngineSound` | The app: audio output, controls, gauges, the animated engine, the Listening position |
| `Sources/esrender` | Offline renderer |
| `Engines` | Engine definitions, one JSON file per engine. `Scripts/make_engines.py` writes them |
| `CONTEXT.md` | The project's vocabulary |

### How the sound is made

1. **Gas path.** Every cylinder, port, plenum, collector and silencer chamber is a volume of gas. Valves, throttles and restrictions are orifices between volumes. Pipes join them. Everything advances together 96,000 times a second.
2. **Two kinds of pipe.** Every pipe on the exhaust side, from the ports to the tailpipe rims, is solved as full compressible flow (finite volume, second order, 5 to 10 mm cells per car), so pulses steepen on their way out as they do in a real pipe. Intake pipes carry travelling waves in delay lines, with their temperature and delays following the gas. What the gas is made of (unburned air, unburned fuel) travels cell by cell with the flow, and exhaust walls warm and cool with use. The pipes are shared across several processor cores; the result is the same whatever the number of cores. Mass is conserved through the whole Gas path: what leaves the tailpipes is the air that came in plus the fuel.
3. **Combustion and fuel.** Valves pass gas by a discharge coefficient that falls with lift, from Honda's measured valve data. In the cylinder the gas's ratio of specific heats follows its temperature and how much has burned, and heat goes to the walls by the Woschni correlation. Each cylinder burns the air and fuel it actually trapped; unburned fuel and air are tracked through every volume and pipe. Part of each injection wets the port wall and evaporates over the next cycles, and the engine computer's allowance for it is close but not exact, so a sudden blip runs lean for a moment and a lift-off rich. The mixture sets the flame speed, so lean charges burn slower, vary more and finally misfire. Every cycle differs a little from the last and every cylinder from its neighbours (including about a degree of valve-timing spread); a burn still going when the exhaust valve opens quenches. Unburned fuel meeting air in hot exhaust gas lights up, in the passages and inside the pipes, where it is: that is the crackle on lift-off and the crack of a paddle upshift. The end gas can self-ignite (knock, Douaud and Eyzat's delay correlation); injected engines take the spark back when they knock, and the chamber rings near 6 kHz when one does. Each car's heat release is fitted on a simulated dynamometer to its published peak torque.
4. **The engine computer.** Idle is held by spark and an idle air valve that learns the engine's idle air, with a quick catch if the speed sags. An oxygen-sensor loop swings the mixture a few per cent about once a second at part load, one loop per bank on a V engine, each at its own pace; near full load it runs rich. The two banks of a V also differ a little in cam phasing and in how much heat they lose, so the half-firing-rate tones of each bank come through as they do on a real V12. On lift-off it first winds the spark back for most of a second, then cuts the fuel, and gives it back about a thousand rpm above idle. Sports cars first keep firing very late for a moment (the crackle). The rev limiter cuts cylinders in a random pattern with a bounce; on sports cars it cuts the spark and the unburned charge bangs.
5. **Flow noise.** The pressure difference across each exhaust valve, throttle and restriction fluctuates by a share of itself that grows with the speed of the gas through it, and so does the flow in each exhaust pipe, so hiss and rasp are made inside the pipes and take on their resonances. The jet leaving each tailpipe roars by Lighthill's eighth-power law, centred where its Strouhal number is a quarter. The overall amount is fitted to a recording of an Aventador SV.
6. **Mechanical sound.** Pressure rise in the cylinders, pistons crossing the bore and valves landing on their seats knock a set of resonances, each knock a little different from the last. A belt-driven fan or ancillaries add a steady layer, the starter whines on its ring gear, and the gearbox and final drive whine with load. Tyres roar with road speed, and wind noise grows with the sixth power of it.
7. **Radiation.** Each tailpipe, the air inlet and the engine radiate from their own place on the car. Each reaches each ear directly and by one reflection off the road, and is dulled when the body is in the way. An open pipe beams its treble along its axis, and by ear the head shades the far ear. The **Camera microphone** switch replaces the ears with one phone or camera microphone: no deep bass, automatic level, overload.
8. **Drivetrain.** Torque comes from cylinder pressure on the crank, sample by sample. A friction clutch, gearbox, drive shafts that twist (so the car shunts when the throttle snaps open or shut in gear), wheels with their own inertia and tyre grip, and the car's mass, drag and brakes load the engine. With **Paddle shift** on (the default for the SVJs, whose real gearbox works that way) there is no clutch to work: going up, the gearbox cuts the spark for an instant and swaps gear in about a tenth of a second; going down, it blips the throttle to the lower gear's speed, and refuses a change that would over-rev.

### Engine definitions

An Engine definition lists the engine's dimensions and valve timing, then the Gas path as nodes, pipes, orifices and outlets, then the Mechanical modes and the car. Copy one in `Engines/`, edit it, and it appears in the app. Files in `~/Library/Application Support/EngineSound/Engines` are found too.

## What is not finished

This was built before the planning behind it was complete. The open questions are recorded in `.scratch/engine-sound-simulator/map.md`.

- **It has not passed a Realism test.** Three cars are compared with real clips by `.scratch/core-dev/sidebyside.py` (the simulated car follows the real engine's speed, heard through the camera-microphone model, with the clip's own background under it); results are in `build/side-by-side/`. Nobody has listened blind.
- **The open clips are poor references above 1 to 3 kHz.** In the SVJ showroom clip and the Mustang clip, background noise is about as loud as the engine there, so those bands say little about the simulation.
- **Most pipe dimensions are estimates.** Only the Volkswagen's bore, stroke, compression and cam timing come from a manual.
- **Mechanical levels are set by judgement,** aimed at published overall levels, not derived.
- **Small high-frequency waves lose a few dB in the finite-volume pipes** above about 2.5 kHz compared with a grid twice as fine, which cannot run in real time.
- **The S2000 is too strong at low speed**, by up to about 40% below 4,000 rpm against Honda's measured curve; the other cars' torque curves follow their published figures. Its intake, exhaust and low-cam dimensions are estimates.
- **Forced induction is partly rough.** Boost, wastegate and blow-off behave. A compressor given a duct (`ductLength`, `ductArea`) follows a map with a surge line and can surge (the Supra's flutter); one without keeps the older instant model (the STI). The supercharger moves a fixed volume per rotor turn and whines at its pocket rate. The turbo whistle is still a tone tied to shaft speed.
- **The car body is a box.** The computed response around a real car shape is not built.
