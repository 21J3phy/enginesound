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
2. **Two kinds of pipe.** Every pipe on the exhaust side, from the ports to the tailpipe rims, is solved as full compressible flow (finite volume, second order, 5 to 10 mm cells per car), so pulses steepen on their way out as they do in a real pipe. Intake pipes carry travelling waves in delay lines, with their temperature and delays following the gas. The pipes are shared across several processor cores; the result is the same whatever the number of cores.
3. **Combustion.** Each cylinder burns the air it actually trapped. Every cycle differs a little from the last, and every cylinder from its neighbours; too much leftover exhaust in the charge makes it misfire. Idle is held by spark timing and an idle air valve, as a real control unit does. On overrun, injected engines cut fuel; sports cars first keep firing with the spark far retarded and unburned fuel burns in the hot exhaust (the crackle); carburettor engines keep getting fuel.
4. **Flow noise.** The pressure difference across each exhaust valve, throttle and restriction fluctuates by a share of itself, so hiss and rasp are made inside the pipes and take on their resonances.
5. **Mechanical sound.** Pressure rise in the cylinders, pistons crossing the bore and valves landing on their seats knock a set of resonances. A belt-driven fan or ancillaries add a steady layer, and the starter whines on its ring gear. Tyres roar with road speed.
6. **Radiation.** Each tailpipe, the air inlet and the engine radiate from their own place on the car. Each reaches each ear directly and by one reflection off the road, and is dulled when the body is in the way. An open pipe beams its treble along its axis, and by ear the head shades the far ear. The **Camera microphone** switch replaces the ears with one phone or camera microphone: no deep bass, automatic level, overload.
7. **Drivetrain.** Torque comes from cylinder pressure on the crank, sample by sample. A friction clutch, gearbox, wheels with their own inertia and tyre grip, and the car's mass, drag and brakes load the engine.

### Engine definitions

An Engine definition lists the engine's dimensions and valve timing, then the Gas path as nodes, pipes, orifices and outlets, then the Mechanical modes and the car. Copy one in `Engines/`, edit it, and it appears in the app. Files in `~/Library/Application Support/EngineSound/Engines` are found too.

## What is not finished

This was built before the planning behind it was complete. The open questions are recorded in `.scratch/engine-sound-simulator/map.md`.

- **It has not passed a Realism test.** Three cars are compared with real clips by `.scratch/core-dev/sidebyside.py` (the simulated car follows the real engine's speed, heard through the camera-microphone model, with the clip's own background under it); results are in `build/side-by-side/`. Nobody has listened blind.
- **The open clips are poor references above 1 to 3 kHz.** In the SVJ showroom clip and the Mustang clip, background noise is about as loud as the engine there, so those bands say little about the simulation.
- **Most pipe dimensions are estimates.** Only the Volkswagen's bore, stroke, compression and cam timing come from a manual.
- **Mechanical levels are set by judgement,** aimed at published overall levels, not derived.
- **Small high-frequency waves lose a few dB in the finite-volume pipes** above about 2.5 kHz compared with a grid twice as fine, which cannot run in real time.
- **Forced induction is partly rough.** Boost, wastegate and blow-off behave. A compressor given a duct (`ductLength`, `ductArea`) follows a map with a surge line and can surge (the Supra's flutter); one without keeps the older instant model (the STI). The supercharger moves a fixed volume per rotor turn and whines at its pocket rate. The turbo whistle is still a tone tied to shaft speed.
- **The car body is a box.** The computed response around a real car shape is not built.
