# Engine Sound Simulator

A drivable Mac app that produces the sound of a combustion engine from physics, judged against recordings of real engines.

## Language

### What is heard

**Sound source**:
One physical origin of engine noise that is simulated separately; there are three: **Exhaust**, **Intake** and **Mechanical**.
_Avoid_: Channel, layer, track

**Exhaust**:
The **Sound source** at the tailpipe outlet.

**Intake**:
The **Sound source** at the air inlet, including forced-induction noise.
_Avoid_: Induction (as a noun for the source)

**Mechanical**:
The **Sound source** radiated by moving parts and the engine structure rather than by gas leaving a pipe.
_Avoid_: Engine noise, block noise

**Listening position**:
The point outside the car, movable around it, from which the mix of **Sound sources** is heard.
_Avoid_: Camera, microphone, perspective

**Surroundings**:
What stands around the car and road at the **Listening position**: open ground, a wall, a street or a garage.
_Avoid_: Environment, room, reverb

**Measured acoustics**:
Recorded passive responses (of a muffler, a body, a space) used to shape simulated sound; never recordings of a running engine.
_Avoid_: Samples, impulse responses (as a blanket term)

### What it is judged by

**Reference engine**:
A specific real engine chosen as a target, for which a **Reference recording** exists.
_Avoid_: Target, benchmark engine

**Reference recording**:
A recording of a **Reference engine** running, used only for comparison and never played in the output.
_Avoid_: Sample

**Realism test**:
The pass/fail check that the simulator matches a **Reference recording** on measurable features and cannot be reliably told apart from it in a blind A/B.
_Avoid_: Quality bar, ear test

**Order**:
A multiple of crank rotation frequency: order 2 happens twice per revolution, order 0.5 once per engine cycle.
_Avoid_: Harmonic (ambiguous between crank, cycle and firing frequency)

### What is simulated

**Engine definition**:
The data describing one engine (geometry, valve timing, intake and exhaust plumbing, firing order) from which its sound is produced.
_Avoid_: Engine script, preset, config

**Car description**:
The data describing the car around the engine for sound purposes: coarse body shape, ground clearance, and the positions of the tailpipe outlets, air inlet and engine-bay openings.
_Avoid_: Vehicle model, body mesh

**Forced induction**:
A turbocharger or supercharger fitted to an engine, with the noises it adds.
_Avoid_: Boost

**Gas path**:
Everything gas flows through, from the air inlet through the cylinders to the tailpipe outlet, simulated as one connected system.
_Avoid_: Fluid system, plumbing

**Nonlinear section**:
The part of the **Gas path** where pressure waves are large (cylinders, valves, and the pipes nearest them), solved as full compressible flow.
_Avoid_: Hot end, hot zone (intake runners are in it and are cold)

**Linear section**:
The rest of the **Gas path**, where waves are small enough to be carried as travelling waves in a network of delays and junctions.
_Avoid_: Cold end, waveguide (as a name for the section)

**Handover**:
The point in a pipe where the **Nonlinear section** meets the **Linear section**.
_Avoid_: Cut, interface

**Flow noise**:
Broadband sound made by turbulence where gas is forced through a restriction or a valve, produced by its own source model because the **Gas path** simulation does not predict it.
_Avoid_: Hiss layer, noise layer

**Source gain**:
The one fitted number per group of **Flow noise** sources in an **Engine definition**; the only quantity tuned against a **Reference recording**.
_Avoid_: Mix level, EQ

**Cycle-to-cycle variation**:
The differences between one engine cycle and the next, and between one cylinder and another, that keep a real engine from repeating exactly.
_Avoid_: Jitter, randomness, humanising

**Solver rate**:
The fixed number of steps per second at which the whole **Gas path** is advanced (96,000), independent of frame rate and of the audio device's rate.
_Avoid_: Simulation frequency, sample rate (that is the audio device's)

## Relationships

- An **Engine definition** produces all three **Sound sources**
- A **Listening position** hears a mix of the three **Sound sources**
- A **Reference engine** has one or more **Reference recordings** and exactly one **Engine definition**
- A **Realism test** compares the simulator's output for one **Engine definition** against the **Reference recordings** of its **Reference engine**
- **Measured acoustics** may shape a **Sound source**; a **Reference recording** may not
- A **Gas path** is made of one **Nonlinear section** and one **Linear section**, joined at one **Handover** per pipe that crosses between them
- An **Engine definition** sits in one **Car description** at a time; the same engine can be heard in different cars
- For a **Realism test** the **Listening position** is a microphone placed where the **Reference recording**'s microphone was, in matching **Surroundings**
- **Exhaust** and **Intake** are taken from the **Gas path** at its open ends; **Mechanical** is driven by cylinder pressure and event timing from it
- **Measured acoustics** may appear in the **Linear section** and after it, never in the **Nonlinear section**
- A **Reference recording** is usable only if its engine speed can be fixed, so that its **Orders** can be named

## Example dialogue

> **Dev:** "The muffler is hard to simulate. Can I convolve the **Exhaust** with something recorded?"
> **Domain expert:** "Yes, if it is **Measured acoustics**: the muffler's passive response. Not if it is a **Reference recording** of the engine running. That one exists only for the **Realism test**."
> **Dev:** "And the supercharger whine, is that **Mechanical**?"
> **Domain expert:** "The gear and rotor whine radiated by the casing is **Mechanical**. The air pulsing at the inlet is **Intake**."

## Flagged ambiguities

- "physics only" left open whether anything may be tuned against a recording — resolved: only the **Source gain** of **Flow noise**, at most five per **Engine definition**; unknown geometry is a physical input, not tuning.
- "sample" was used for both played-back engine audio and comparison recordings — resolved: no engine audio is played back; comparison material is a **Reference recording**, passive responses are **Measured acoustics**.
- "realistic" was used loosely — resolved: it means passing the **Realism test**.
