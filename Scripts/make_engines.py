#!/usr/bin/env python3
"""Writes the Engine definitions in Engines/.

Each definition is plain JSON and can be edited by hand afterwards; this script only saves typing the
repetitive parts (one runner and one primary per cylinder). Units: metres, cubic metres, kelvin, crank degrees.

Every engine is a specific real car or motorcycle. Figures come from the research reports on the local
branches research/<name> where they exist; where a figure is not published it is an estimate, and the
definition's notes say so.
"""
import json, math, os

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Engines")
MODES = dict(hz=[420, 640, 910, 1250, 1700, 2300, 3000, 3900, 5000, 6400], q=[14, 16, 18, 20, 22, 22, 20, 18, 16, 14],
             gain=[0.6, 0.8, 1.0, 1.0, 0.9, 0.8, 0.7, 0.55, 0.4, 0.3])
JUNCTION = 0.00006      # volume of a junction: small, so that it passes high frequencies as a real merge does


def area(d):
    return math.pi * d * d / 4


def firing_from_order(order, interval=None, intervals=None):
    """Crank angle at which each cylinder fires, from the firing order (1-based cylinder numbers)."""
    n = len(order); out = [0.0] * n; t = 0.0
    for k, c in enumerate(order):
        out[c - 1] = t
        t += intervals[k] if intervals else (interval or 720.0 / n)
    return out


def engine(name, summary, layout, notes, cyl, bore, stroke, rod, cr, firing, bank, idle, redline, inertia, friction,
           iv, ev, spark=28, burn=55, afr=13.2, eff=0.74, ccv=(0.10, 0.025), spread=0.03, wall=420,
           port_in=None, port_ex=None, high_cam=None, carburettor=False, pops=0.0):
    disp = area(bore) * stroke
    d = dict(name=name, summary=summary, layout=layout, notes=notes,
                engine=dict(cylinders=cyl, bore=bore, stroke=stroke, rod=rod, compression=cr, firingDeg=firing, bankDeg=bank,
                            idleRpm=idle, redlineRpm=redline, inertia=inertia, friction=friction,
                            intakeValve=dict(diameter=iv[0], lift=iv[1], open=iv[2], close=iv[3], count=iv[4]),
                            exhaustValve=dict(diameter=ev[0], lift=ev[1], open=ev[2], close=ev[3], count=ev[4]),
                            portVolumeIn=port_in or 0.12 * disp, portVolumeEx=port_ex or 0.10 * disp,
                            sparkAdvance=spark, burnDuration=burn, afr=afr, combustionEfficiency=eff,
                            ccvIdle=ccv[0], ccvLoad=ccv[1], cylinderSpread=spread, wallTemp=wall),
                nodes=[], outlets=[], pipes=[], orifices=[])
    if high_cam:
        d["engine"]["highCam"] = high_cam
    if carburettor:
        d["engine"]["carburettor"] = True
    if pops:
        d["engine"]["overrunPops"] = pops
    return d


def node(d, id, volume, wall, rate=3.0):
    d["nodes"].append(dict(id=id, volume=volume, wallTemp=wall, wallRate=rate))


def junction(d, id, wall):
    node(d, id, JUNCTION, wall)


def pipe(d, a, b, length, dia, wall, kind="linear", lining=None, noise=None):
    p = {"from": a, "to": b, "kind": kind, "length": length, "diameter": dia, "wallTemp": wall}
    if lining:
        p["lining"] = lining
    if noise:
        p["noise"] = noise
    d["pipes"].append(p)


def orifice(d, kind, a, b, ar, noise=None):
    o = {"kind": kind, "from": a, "to": b, "area": ar}
    if noise:
        o["noise"] = noise
    d["orifices"].append(o)


def outlet(d, id, source, pos):
    d["outlets"].append(dict(id=id, source=source, position=pos))


def chamber(d, id, length, dia, wall):
    """An expansion chamber: a wide pipe between two junctions, id_in and id_out. A pipe and not one lumped
    volume, so that it has pass bands as a real silencer does."""
    junction(d, id + "_in", wall); junction(d, id + "_out", wall)
    pipe(d, id + "_in", id + "_out", length, dia, wall)


def catalyst(d, id, length, dia, wall, lining=0.06):
    """A catalyst: gas passes through a block of fine straight channels. To sound it is a slightly wider, slightly
    lossy stretch of pipe, not an empty chamber: its channels leave no open volume for the gas to swell into, so it
    does not swallow the higher harmonics the way an expansion chamber does. dia is the open bore it is equal to."""
    junction(d, id + "_in", wall); junction(d, id + "_out", wall)
    pipe(d, id + "_in", id + "_out", length, dia, wall, lining=lining)


def muffler(d, id, litres, length, wall, tube_len, tube_dia, lining=0.22):
    """A road-car silencer: a chamber of the given volume, then the long narrow tube the gas leaves through, which is
    perforated and packed (the lining). Together they pass the low rumble only weakly and do not ring. Use id_in and id_out."""
    dia = math.sqrt(4 * litres / 1000.0 / (math.pi * length))
    junction(d, id + "_in", wall); junction(d, id + "_mid", wall); junction(d, id + "_out", wall)
    pipe(d, id + "_in", id + "_mid", length, dia, wall)
    pipe(d, id + "_mid", id + "_out", tube_len, tube_dia, wall, lining=lining, noise="exhaustRestrictions")


def tail(d, a, out_id, pos, length, dia, wall, lining=None):
    """A tailpipe to the outside. Gas squeezing into it from the silencer makes Flow noise that nothing downstream muffles."""
    outlet(d, out_id, "exhaust", pos)
    pipe(d, a, out_id, length, dia, wall, lining=lining, noise="exhaustRestrictions")


def mech(d, pos, combustion=1.0, slap=1.0, valve=1.0, bay=2500, fan=None, scale=1.0):
    m = dict(modesHz=[h * scale for h in MODES["hz"]], modesQ=MODES["q"], modesGain=MODES["gain"], combustionLevel=combustion,
             slapLevel=slap, valveLevel=valve, position=pos, bayLowpassHz=bay)
    fan = fan or (9, 2.6, 0.05)        # with no engine-driven fan: the alternator, pump and belt
    m.update(fanBlades=fan[0], fanRatio=fan[1], fanLevel=fan[2])
    d["mechanical"] = m


def car(d, name, mass, gears, final, tyre, cda, crr, clutch, length, width, grip=1.0, driven=0.55, wheel_inertia=2.5, source=None, gearbox=None):
    d["car"] = dict(name=name, mass=mass, gears=gears, finalDrive=final, tyreRadius=tyre, cda=cda, crr=crr, clutchTorque=clutch,
                    length=length, width=width, grip=grip, drivenFraction=driven, wheelInertia=wheel_inertia)
    if source:
        d["car"]["source"] = source
    if gearbox:
        d["car"]["gearbox"] = gearbox


def exhaust_nonlinear(d):
    """Every pipe on the exhaust side is solved as full compressible flow, from the ports to the tailpipe rims, so that
    pressure pulses can steepen on their way out as they do in a real pipe. The intake side keeps travelling waves."""
    seen = set("ex:%d" % c for c in range(d["engine"]["cylinders"])); grew = True
    while grew:
        grew = False
        for p in d["pipes"]:
            if (p["from"] in seen) != (p["to"] in seen):
                seen.update((p["from"], p["to"])); grew = True
        for o in d["orifices"]:
            if o["kind"] in ("fixed", "wastegate") and (o["from"] in seen) != (o["to"] in seen):
                seen.update((o["from"], o["to"])); grew = True
        t = d.get("turbo")
        if t and t["turbineFrom"] in seen and t["turbineTo"] not in seen:
            seen.add(t["turbineTo"]); grew = True
    for p in d["pipes"]:
        if p["from"] in seen and p["to"] in seen:
            p["kind"] = "nonlinear"


def save(d, id, gain_db=0.0, cell_scale=1.0):
    exhaust_nonlinear(d)
    d["cellScale"] = cell_scale        # finite-volume cell size relative to about 13 mm; smaller is finer and costs more
    d["outputGainDb"] = gain_db        # recording level: how far this car is turned down so its loudest moments fit
    os.makedirs(OUT, exist_ok=True)
    with open(os.path.join(OUT, id + ".json"), "w") as f:
        json.dump(d, f, indent=1)
    print("wrote", id)


# ------------------------------------------------------------------ Volkswagen Beetle 1300 (1972), Type 1 engine code AB
def vw1300():
    d = engine("Volkswagen Beetle 1300", "1972 Beetle. Air-cooled flat four, 1285 cc, 44 PS.", "Flat four",
               ["Bore, stroke, compression, cam timing and firing order are from workshop manuals.",
                "Every pipe length and bore, the silencer's inside and the valve lift are estimates: none is published.",
                "Compared by measurement with two real recordings at idle."],
               4, 0.077, 0.069, 0.137, 7.5, firing_from_order([1, 4, 3, 2]), [90, 90, -90, -90], 880, 4800, 0.16, [70e3, 16.0, 0.0018],
               (0.0355, 0.0082, 7.5, 37, 1), (0.032, 0.0080, 44.5, 4, 1), spark=24, burn=62, afr=12.8, eff=0.6565,
               ccv=(0.14, 0.035), spread=0.05, wall=440, carburettor=True)
    # intake: oil-bath air cleaner -> one small carburettor -> long centre riser and cross tube -> two end castings
    node(d, "aircleaner", 0.0030, 320)
    node(d, "manifold_l", 0.00010, 330); node(d, "manifold_r", 0.00010, 330); node(d, "riser", 0.00008, 330)
    outlet(d, "inlet", "intake", [-1.55, 0.0, 0.80])
    pipe(d, "aircleaner", "inlet", 0.12, 0.040, 315, lining=0.18)
    orifice(d, "throttle", "aircleaner", "riser", area(0.0255), "throttleIntake")   # 25.5 mm venturi
    pipe(d, "riser", "manifold_r", 0.36, 0.026, 335); pipe(d, "riser", "manifold_l", 0.36, 0.026, 335)
    pipe(d, "manifold_r", "in:0", 0.09, 0.030, 350); pipe(d, "manifold_r", "in:1", 0.09, 0.030, 350)
    pipe(d, "manifold_l", "in:2", 0.09, 0.030, 350); pipe(d, "manifold_l", "in:3", 0.09, 0.030, 350)
    # exhaust: one transverse box, modelled as three wide pipe sections in a row. Front cylinders (1 right, 3 left) arrive
    # at the ends through the heat exchangers. Rear cylinders (2 right, 4 left) enter through pipes that cross inside the
    # box and end beside the opposite tailpipe.
    for nid in ("end_r", "sock_r", "sock_l", "end_l"):
        node(d, nid, 0.0003, 520)
    pipe(d, "end_r", "sock_r", 0.19, 0.090, 520); pipe(d, "sock_r", "sock_l", 0.37, 0.090, 520); pipe(d, "sock_l", "end_l", 0.19, 0.090, 520)
    pipe(d, "ex:0", "end_r", 0.55, 0.032, 650, "nonlinear")      # cylinder 1, right front
    pipe(d, "ex:2", "end_l", 0.55, 0.032, 650, "nonlinear")      # cylinder 3, left front
    pipe(d, "ex:1", "sock_l", 0.62, 0.032, 600, "nonlinear")     # cylinder 2, right rear, crosses to the left
    pipe(d, "ex:3", "sock_r", 0.62, 0.032, 600, "nonlinear")     # cylinder 4, left rear, crosses to the right
    tail(d, "sock_r", "tail_r", [-2.02, -0.22, 0.27], 0.26, 0.0205, 450, lining=0.20)   # the narrow perforated inserts in their packing
    tail(d, "sock_l", "tail_l", [-2.02, 0.22, 0.27], 0.26, 0.0205, 450, lining=0.20)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0)
    mech(d, [-1.60, 0.0, 0.55], combustion=1.2, slap=1.5, valve=2.5, bay=3500, fan=(28, 1.8, 0.3))
    car(d, "Volkswagen Beetle 1300 (1972)", 900, [3.80, 2.06, 1.26, 0.89], 4.375, 0.31, 0.75, 0.016, 130, 4.03, 1.55,
        grip=0.85, driven=0.60, wheel_inertia=1.6, source="research/volkswagen-flat-four-engine-data")
    save(d, "vw-type1-1300", -4, 0.5)


# ------------------------------------------------------------------ Yamaha SR500
def sr500():
    # Figures from the research report research/yamaha-sr500.md (written, not committed: its agent was stopped).
    d = engine("Yamaha SR500", "1978 to 1999. Air-cooled 499 cc single, two valves, kick start, 23.5 kW at 6,500 rpm.", "Single cylinder",
               ["From Yamaha's service data: bore, stroke, compression, valve sizes, cam duration and overlap, carburettor, gear ratios.",
                "Valve lift, the header and the silencer are estimates.",
                "No openly licensed recording of a 500 cc single was found, so this one has not been compared with a real bike."],
               1, 0.087, 0.084, 0.1452, 9.0, [0], [0], 1100, 7000, 0.035, [60e3, 14.0, 0.0012],
               (0.047, 0.0094, 30, 62, 1), (0.039, 0.0094, 62, 30, 1), spark=30, burn=52, eff=0.7843, ccv=(0.10, 0.03), spread=0.0, carburettor=True)
    node(d, "airbox", 0.0040, 310)
    outlet(d, "inlet", "intake", [-0.25, 0.0, 0.75])
    pipe(d, "airbox", "inlet", 0.08, 0.050, 305, lining=0.18)
    orifice(d, "throttle", "airbox", "in:0", area(0.034), "throttleIntake")           # 34 mm Mikuni VM34SS
    junction(d, "header_end", 600)
    pipe(d, "ex:0", "header_end", 0.85, 0.038, 700, "nonlinear")
    muffler(d, "silencer", 4.5, 0.42, 500, 0.30, 0.030, lining=0.18)
    pipe(d, "header_end", "silencer_in", 0.10, 0.040, 560)
    tail(d, "silencer_out", "tail", [-0.95, -0.18, 0.38], 0.08, 0.032, 450)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0)
    mech(d, [0.10, 0.0, 0.55], combustion=1.2, slap=1.4, valve=1.3, bay=9000)
    car(d, "Yamaha SR500 with rider", 253, [2.357, 1.556, 1.190, 0.917, 0.778], 2.567 * 2.625, 0.33, 0.36, 0.018, 90, 2.1, 0.75,
        grip=1.0, driven=0.55, wheel_inertia=0.7, source="research/yamaha-sr500.md")
    save(d, "yamaha-sr500", -8, 0.4)


# ------------------------------------------------------------------ Honda S2000 (AP1), F20C
def s2000():
    # Figures from research/honda-s2000-ap1.md (branch research/mustang-gt-and-s2000).
    d = engine("Honda S2000", "AP1, 1999 to 2003. F20C, 1997 cc twin-cam inline four, 240 hp at 8,300 rpm.", "Inline four",
               ["From Honda's own papers and press data: bore, stroke, compression, valve sizes, throttle, manifold volume, catalyst, gear ratios, weight.",
                "The cam changes profile at 5,850 rpm (VTEC). High-cam lift and timing are from an owners' reference; the low cam's timing is an estimate.",
                "Below the change one intake valve of each pair barely opens (Honda's swirl lobe); the low cam's lift is set to give the same total area.",
                "Pipe lengths and silencer volumes are estimates: Honda does not publish them.",
                "The openly licensed S2000 clips are a modified car and an engine-bay microphone, so this car is matched to its specifications, not to a recording."],
               4, 0.087, 0.084, 0.153, 11.0, firing_from_order([1, 3, 4, 2]), [0, 0, 0, 0], 850, 9000, 0.15, [75e3, 9.0, 0.0011],
               # Low cam: the two intake valves have different lobes for swirl, one about 8 mm and one only about 3 mm. Both are
               # given 5.3 mm here, which opens the same total area.
               (0.036, 0.0053, 0, 25, 2), (0.031, 0.0078, 30, -5, 2), spark=30, burn=50, eff=0.9208, ccv=(0.08, 0.02),
               high_cam=dict(switchRpm=5850, intakeLift=0.01215, intakeOpen=25.5, intakeClose=41.5, exhaustLift=0.0111, exhaustOpen=41.5, exhaustClose=21.5))
    node(d, "airbox", 0.0055, 310); node(d, "pre_throttle", 0.0003, 310); node(d, "plenum", 0.0012, 320)
    outlet(d, "inlet", "intake", [1.75, 0.0, 0.62])
    pipe(d, "airbox", "inlet", 0.25, 0.075, 305, lining=0.18); pipe(d, "airbox", "pre_throttle", 0.30, 0.070, 310)
    orifice(d, "throttle", "pre_throttle", "plenum", area(0.0625), "throttleIntake")
    for c in range(4):
        pipe(d, "plenum", "in:%d" % c, 0.18, 0.046, 330)
    junction(d, "y14", 800); junction(d, "y23", 800); junction(d, "merge", 720)
    for c, y, extra in ((0, "y14", 0.02), (3, "y14", 0.0), (1, "y23", 0.01), (2, "y23", -0.01)):
        pipe(d, "ex:%d" % c, y, 0.40 + extra, 0.042, 850, "nonlinear")
    pipe(d, "y14", "merge", 0.30, 0.048, 760); pipe(d, "y23", "merge", 0.31, 0.048, 760)
    catalyst(d, "cat", 0.15, 0.065, 680)                                              # one-litre metal catalyst straight after the manifold
    pipe(d, "merge", "cat_in", 0.12, 0.055, 720)
    muffler(d, "front_silencer", 6.0, 0.40, 560, 0.25, 0.060, lining=0.12)           # the pre-chamber in the centre pipe
    pipe(d, "cat_out", "front_silencer_in", 0.85, 0.060, 620, noise="exhaustRestrictions")
    junction(d, "split", 500)
    pipe(d, "front_silencer_out", "split", 0.55, 0.060, 520)
    for side, y in (("l", 0.52), ("r", -0.52)):
        muffler(d, "muffler_" + side, 11.0, 0.45, 460, 0.55, 0.042, lining=0.25)     # gas turns back on itself inside
        pipe(d, "split", "muffler_%s_in" % side, 0.80, 0.045, 480)
        tail(d, "muffler_%s_out" % side, "tail_" + side, [-1.98, y, 0.30], 0.10, 0.060, 430)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0)
    mech(d, [1.05, 0.0, 0.50], combustion=1.0, slap=0.8, valve=0.9, bay=2200)
    car(d, "Honda S2000 (AP1)", 1349, [3.133, 2.045, 1.481, 1.161, 0.971, 0.811], 4.100 * 1.160, 0.316, 0.72, 0.013, 300, 4.12, 1.75,
        grip=1.0, driven=0.51, wheel_inertia=2.4, source="research/honda-s2000-ap1.md")
    save(d, "honda-s2000", -8, 0.65)


# ------------------------------------------------------------------ Ford Mustang GT (S550, 2018 on), 5.0 Coyote
def mustang():
    # Figures from research/ford-mustang-gt-s550.md (branch research/mustang-gt-and-s2000).
    # Ford numbering: cylinders 1-4 on the right bank front to back, 5-8 on the left. Firing order 1-5-4-8-6-3-7-2.
    d = engine("Ford Mustang GT", "S550, 2018 on. 5.0 litre Coyote V8, cross-plane crank, 460 hp, six-speed manual.", "V8, 90 degrees",
               ["From Ford Performance and road tests: bore, stroke, rod, compression, valve sizes and lift, throttle, firing order, weight, tyres.",
                "Valve timing, runner and pipe lengths and silencer volumes are estimates: Ford does not publish them.",
                "Each bank fires at uneven gaps into its own manifold, and the crossover mixes the banks only partly: that is the burble.",
                "Exhaust set as in the car's Normal mode. The openly licensed clips have music over them or are a Mach 1, so matching is by band balance only."],
               8, 0.0930, 0.0927, 0.1507, 12.0, firing_from_order([1, 5, 4, 8, 6, 3, 7, 2]), [45] * 4 + [-45] * 4, 700, 7500, 0.28, [70e3, 10.0, 0.0012],
               (0.0377, 0.0140, 5, 45, 2), (0.0320, 0.0140, 45, 5, 2), spark=28, burn=52, eff=0.8839, ccv=(0.09, 0.02), spread=0.03, pops=0.35)
    node(d, "airbox", 0.010, 310); node(d, "pre_throttle", 0.0004, 310); node(d, "plenum", 0.0055, 320)
    outlet(d, "inlet", "intake", [1.95, 0.45, 0.70])
    pipe(d, "airbox", "inlet", 0.25, 0.10, 305, lining=0.18); pipe(d, "airbox", "pre_throttle", 0.40, 0.10, 310)
    orifice(d, "throttle", "pre_throttle", "plenum", area(0.080), "throttleIntake")
    for c in range(8):
        pipe(d, "plenum", "in:%d" % c, 0.35, 0.046, 330)
    for bank, cyls, side in (("r", range(0, 4), -1), ("l", range(4, 8), 1)):
        junction(d, "col_" + bank, 840)
        for c in cyls:
            pipe(d, "ex:%d" % c, "col_" + bank, 0.16 + 0.06 * (c % 4), 0.041, 880, "nonlinear")     # short, unequal cast-style manifold
        catalyst(d, "cat_" + bank, 0.15, 0.065, 760)                                  # close-coupled catalyst
        pipe(d, "col_" + bank, "cat_%s_in" % bank, 0.10, 0.057, 800)
        junction(d, "res_in_" + bank, 620); junction(d, "res_out_" + bank, 600)
        pipe(d, "cat_%s_out" % bank, "res_in_" + bank, 1.20, 0.057, 680, noise="exhaustRestrictions")
        pipe(d, "res_in_" + bank, "res_out_" + bank, 0.50, 0.138, 600, lining=0.12)    # this bank's half of the flat resonator box
        junction(d, "muffler_%s_in" % bank, 470); junction(d, "muffler_%s_out" % bank, 450)
        pipe(d, "muffler_%s_in" % bank, "muffler_%s_out" % bank, 0.60, 0.0635, 470, lining=0.10)   # valves open: straight through the packed silencer
        pipe(d, "res_out_" + bank, "muffler_%s_in" % bank, 1.60 + 0.05 * side, 0.0635, 540)
        junction(d, "tips_" + bank, 440)
        pipe(d, "muffler_%s_out" % bank, "tips_" + bank, 0.10, 0.0635, 440)
        tail(d, "tips_" + bank, "tail_%s_in" % bank, [-2.36, 0.60 * side, 0.30], 0.15, 0.090, 430)
        tail(d, "tips_" + bank, "tail_%s_out" % bank, [-2.36, 0.72 * side, 0.30], 0.15, 0.090, 430)
    pipe(d, "res_in_r", "res_in_l", 0.30, 0.040, 620)                                # the crossover inside the resonator box mixes the banks only partly
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0)
    mech(d, [1.30, 0.0, 0.60], combustion=1.0, slap=1.0, valve=1.1, bay=2000, scale=0.9)
    car(d, "Ford Mustang GT (S550)", 1834, [3.237, 2.104, 1.422, 1.000, 0.814, 0.622], 3.73, 0.351, 0.77, 0.013, 650, 4.79, 1.92,
        grip=1.05, driven=0.47, wheel_inertia=3.4, source="research/ford-mustang-gt-s550.md")
    save(d, "ford-mustang-gt", -12, 0.8)


# ------------------------------------------------------------------ Lamborghini Aventador SVJ, L539
def svj(variant="stock"):
    """variant "straight": the same car with a straight-through exhaust: no catalysts and no silencer, each bank in one
    open pipe of the same bore all the way to its own tip, as the aftermarket 'straight pipe' systems are built.
    variant "equal": an equal-length race exhaust built for the highest pitch (the idea behind the F1-style aftermarket
    systems for this car): twelve primaries of one length, all twelve merged in one collector so the pulses arrive
    evenly every 60 degrees of crank, then a short open pipe to the tips."""
    straight, equal = variant == "straight", variant == "equal"
    # Figures from research/lamborghini-aventador-svj.md.
    # Cylinders 1-6 on one bank, 7-12 on the other. Firing order 1-12-4-9-2-11-6-7-3-10-5-8: each bank fires every 120 degrees.
    name = "Lamborghini Aventador SVJ" + (" (straight pipe)" if straight else " (equal-length race exhaust)" if equal else "")
    summary = "LP 770-4, 2018 to 2021. 6.5 litre V12, 770 CV at 8,500 rpm, all-wheel drive." + (
        " Catalysts and silencer removed: two open pipes from the collectors to the tips." if straight else
        " Equal-length headers, all twelve cylinders into one collector, no catalysts or silencer." if equal else "")
    d = engine(name, summary, "V12, 60 degrees",
               ["From Lamborghini's own data: bore, stroke, compression, firing order, idle and limit, gear ratios, weight, tyres.",
                "The gearbox has a 1.24 transfer gear on top of the published final drive; without it top speed would be 470 km/h.",
                "Valve sizes and timing and every pipe and silencer dimension are estimates: Lamborghini does not publish them.",
                "The cams are phased as the real engine's variable timing would do it: almost no overlap at idle, full overlap above 2,300 rpm.",
                "Exhaust set as in Corsa mode, valves open. Only four seconds of real SVJ idle exist in an open recording.",
                "The heaviest Gas path here; watch the load meter."] + ([
                "Straight pipe: every catalyst and the silencer are replaced by plain pipe of the bore around them, and the two banks no",
                "longer meet: each bank of six runs alone to its own tip. Nothing damps the pulses, so the overrun crackle is louder too.",
                "Measured against the stock car here: about 7 dB louder revving, 9 dB driving, 12 to 20 dB more above 2.5 kHz.",
                "No open recording of a straight-piped SVJ was found to check it against."] if straight else [
                "Equal-length race exhaust, designed here for the highest pitch; not a copy of any maker's system.",
                "Twelve 720 mm primaries of 44 mm bore, equal to the millimetre. Each bank's six meet in a collector, and both banks' 350 mm",
                "secondaries meet again in one: every pulse arrives 60 degrees of crank after the last, so the exhaust sings at six times",
                "crank speed (850 Hz at 8,500 rpm) with the low burbling orders of unequal headers almost gone.",
                "Then 300 mm of 110 mm pipe and two 610 mm tips of 85 mm bore. No catalysts, no silencer."] if equal else []),
               12, 0.0950, 0.0764, 0.1453, 11.8, firing_from_order([1, 12, 4, 9, 2, 11, 6, 7, 3, 10, 5, 8]), [30] * 6 + [-30] * 6, 900, 8700, 0.14,
               [80e3, 8.5, 0.0010], (0.037, 0.0115, -2, 92, 2), (0.031, 0.0105, 86, 0, 2), spark=30, burn=48, eff=0.9052, ccv=(0.04, 0.02), spread=0.03, pops=1.0,
               # Variable valve timing: parked with almost no overlap at idle, swung to the full-power timing once the engine is working
               high_cam=dict(switchRpm=2300, intakeLift=0.0115, intakeOpen=28, intakeClose=66, exhaustLift=0.0105, exhaustOpen=62, exhaustClose=26))
    node(d, "plenum", 0.013, 325)                                                   # one housing over the vee
    for bank, base, side in (("r", 0, -1), ("l", 6, 1)):
        node(d, "airbox_" + bank, 0.008, 315); node(d, "pre_throttle_" + bank, 0.0005, 315)
        outlet(d, "inlet_" + bank, "intake", [-0.55, 0.80 * side, 1.00])            # on the roof pillar behind the side window
        pipe(d, "airbox_" + bank, "inlet_" + bank, 0.40, 0.090, 310, lining=0.18)
        pipe(d, "airbox_" + bank, "pre_throttle_" + bank, 0.25, 0.090, 315)
        orifice(d, "throttle", "pre_throttle_" + bank, "plenum", 2 * area(0.065), "throttleIntake")   # two 65 mm throttles a side
        for k in range(6):
            pipe(d, "plenum", "in:%d" % (base + k), 0.33 + 0.006 * k, 0.048, 335)
    if equal:
        junction(d, "merge", 760)
        for bank, base in (("r", 0), ("l", 6)):
            junction(d, "col_" + bank, 860)
            for k in range(6):
                pipe(d, "ex:%d" % (base + k), "col_" + bank, 0.72, 0.044, 880, "nonlinear")
            pipe(d, "col_" + bank, "merge", 0.35, 0.076, 800)
        junction(d, "split", 680)
        pipe(d, "merge", "split", 0.30, 0.110, 720)
        # 610 mm tips: at true lengths the headers, secondaries and the 300 mm pipe put the split near (-1.85, 0, 0.30),
        # 0.61 m short of the tip positions, and the tips have to reach them
        tail(d, "split", "tail_r", [-2.30, -0.29, 0.60], 0.61, 0.085, 640)
        tail(d, "split", "tail_l", [-2.30, 0.29, 0.60], 0.61, 0.085, 640)
    elif straight:
        for bank, base, extra, side in (("r", 0, 0.0, -1), ("l", 6, 0.04, 1)):
            junction(d, "merge_" + bank, 800)
            for grp, lo in (("a", 0), ("b", 3)):
                junction(d, "col_%s_%s" % (bank, grp), 860)
                for k in range(lo, lo + 3):
                    pipe(d, "ex:%d" % (base + k), "col_%s_%s" % (bank, grp), 0.27 + 0.08 * (k % 3), 0.042, 880, "nonlinear")
                # where the pre-catalyst was: plain 60 mm pipe of the same overall length
                pipe(d, "col_%s_%s" % (bank, grp), "merge_" + bank, 0.06 + 0.09 + 0.14 + (0.03 if grp == "b" else 0.0), 0.060, 830)
            # where the catalyst, the pipe to the silencer and the silencer were: one 76 mm pipe to this bank's tip
            junction(d, "pre_tip_" + bank, 650)
            pipe(d, "merge_" + bank, "pre_tip_" + bank, 0.08 + 0.12 + 0.12 + 0.32 + 2 * extra, 0.076, 720)
            tail(d, "pre_tip_" + bank, "tail_" + bank, [-2.30, 0.29 * side, 0.60], 0.20, 0.090, 600)
    else:
        junction(d, "silencer_in", 700)
        for bank, base, extra in (("r", 0, 0.0), ("l", 6, 0.04)):
            junction(d, "merge_" + bank, 800)
            for grp, lo in (("a", 0), ("b", 3)):
                junction(d, "col_%s_%s" % (bank, grp), 860)
                for k in range(lo, lo + 3):
                    pipe(d, "ex:%d" % (base + k), "col_%s_%s" % (bank, grp), 0.27 + 0.08 * (k % 3), 0.042, 880, "nonlinear")   # 250 to 450 mm, unequal
                catalyst(d, "precat_%s_%s" % (bank, grp), 0.09, 0.066, 840, lining=0.04)
                pipe(d, "col_%s_%s" % (bank, grp), "precat_%s_%s_in" % (bank, grp), 0.06, 0.060, 850)
                pipe(d, "precat_%s_%s_out" % (bank, grp), "merge_" + bank, 0.14 + (0.03 if grp == "b" else 0.0), 0.060, 820)
            catalyst(d, "cat_" + bank, 0.12, 0.084, 760)
            pipe(d, "merge_" + bank, "cat_%s_in" % bank, 0.08 + extra, 0.076, 780)
            pipe(d, "cat_%s_out" % bank, "silencer_in", 0.12 + extra, 0.076, 720, noise="exhaustRestrictions")
        junction(d, "silencer_out", 600)
        pipe(d, "silencer_in", "silencer_out", 0.32, 0.105, 620, lining=0.08)            # the silencer case: a packed, perforated through-pipe
        tail(d, "silencer_out", "tail_r", [-2.30, -0.29, 0.60], 0.20, 0.100, 560)
        tail(d, "silencer_out", "tail_l", [-2.30, 0.29, 0.60], 0.20, 0.100, 560)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0)
    mech(d, [-0.95, 0.0, 0.55], combustion=0.9, slap=0.7, valve=0.9, bay=2600)
    car(d, name, 1850, [3.909, 2.438, 1.810, 1.458, 1.185, 0.967, 0.844], 2.867 * 1.24, 0.3455, 0.78, 0.014, 900, 4.94, 2.10,
        grip=1.35, driven=1.0, wheel_inertia=6.5, source="research/lamborghini-aventador-svj.md",
        gearbox="paddle")                 # ISR: seven-speed automated single clutch, changed with paddles
    # Recording level. The straight pipe is about 7 dB louder revving and 9 dB driving, and its lift-off crackle peaks 7 dB
    # above the stock car's: 6 dB lower keeps it clearly louder in the app without the limiter ducking it after every pop.
    # The race exhaust peaks about 2 dB above stock.
    save(d, "lamborghini-aventador-svj" + ("-straight-pipe" if straight else "-equal-length" if equal else ""), -24 if straight else -21 if equal else -18,
         0.9 if equal else 0.72)        # the long primaries are twice the finite-volume pipe: a coarser grid keeps it real time


# ------------------------------------------------------------------ Subaru WRX STI (VA), EJ257
def wrxsti():
    # Figures from the research report research/subaru-wrx-sti-va.md (written, not committed: its agent was stopped).
    # Cylinders 1 (front) and 3 on the right bank, 2 and 4 on the left. Firing order 1-3-2-4: right, right, left, left.
    d = engine("Subaru WRX STI", "VA, 2015 to 2021. EJ257, 2.5 litre turbocharged flat four, 305 hp, all-wheel drive.", "Flat four, turbocharged",
               ["From Subaru's service data and press figures: bore, stroke, compression, valve lift, cam duration, idle, boost, turbo wheels, gear ratios.",
                "The unequal-length manifold's pipe lengths and the silencers are estimates.",
                "The left bank's pulses travel much further to the turbo than the right bank's, which gives the rumble.",
                "Forced induction sound is the least developed part: the whistle is a tone tied to shaft speed."],
               4, 0.0995, 0.0790, 0.1305, 8.2, firing_from_order([1, 3, 2, 4]), [90, -90, 90, -90], 700, 7000, 0.22, [75e3, 10.0, 0.0012],
               (0.036, 0.0094, 10, 50, 2), (0.032, 0.0094, 55, 5, 2), spark=20, burn=54, afr=11.8, eff=0.5765, ccv=(0.10, 0.025), pops=0.4)
    node(d, "airbox", 0.007, 310); node(d, "comp_in", 0.0006, 310); node(d, "charge", 0.0040, 330); node(d, "plenum", 0.0035, 330)
    outlet(d, "inlet", "intake", [1.95, 0.45, 0.60])
    pipe(d, "airbox", "inlet", 0.30, 0.075, 305, lining=0.18); pipe(d, "airbox", "comp_in", 0.60, 0.060, 310)
    orifice(d, "throttle", "charge", "plenum", area(0.060), "throttleIntake")
    orifice(d, "blowoff", "charge", "comp_in", area(0.028), "boostValves")          # recirculating bypass valve
    for c in range(4):
        pipe(d, "plenum", "in:%d" % c, 0.30, 0.040, 330)
    node(d, "up_pipe", 0.0006, 950); node(d, "downpipe", 0.0010, 820)
    for c, length in ((0, 0.28), (2, 0.36), (1, 0.78), (3, 0.86)):                  # right bank short, left bank long
        pipe(d, "ex:%d" % c, "up_pipe", length, 0.038, 920, "nonlinear")
    orifice(d, "wastegate", "up_pipe", "downpipe", area(0.030), "boostValves")
    catalyst(d, "cat", 0.30, 0.075, 720); junction(d, "split", 520)
    pipe(d, "downpipe", "cat_in", 0.55, 0.070, 740)
    pipe(d, "cat_out", "split", 2.0, 0.0635, 560, noise="exhaustRestrictions")
    for side, y in (("r", -0.50), ("l", 0.50)):
        muffler(d, "muffler_" + side, 13.0, 0.45, 470, 0.45, 0.050, lining=0.22)
        pipe(d, "split", "muffler_%s_in" % side, 0.50, 0.055, 500)
        tail(d, "muffler_%s_out" % side, "tail_" + side, [-2.25, y, 0.30], 0.12, 0.070, 430)
    d["turbo"] = dict(turbineFrom="up_pipe", turbineTo="downpipe", turbineArea=0.00050, compressorFrom="comp_in", compressorTo="charge",
                      compressorDiameter=0.060, compressorBlades=12, inertia=2.6e-5, wastegateBar=1.0, efficiency=0.50)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0, boostValves=0)
    mech(d, [1.45, 0.0, 0.50], combustion=1.1, slap=0.9, valve=0.9, bay=2000)
    car(d, "Subaru WRX STI (VA)", 1616, [3.636, 2.235, 1.521, 1.137, 0.971, 0.756], 3.900, 0.327, 0.74, 0.013, 520, 4.60, 1.80,
        grip=1.0, driven=1.0, wheel_inertia=4.8, source="research/subaru-wrx-sti-va.md")
    save(d, "subaru-wrx-sti", -10, 0.65)


if __name__ == "__main__":
    for old in ("single-500", "inline4-2000", "v8-crossplane-5000", "v12-6000", "turbo4-2000"):
        p = os.path.join(OUT, old + ".json")
        if os.path.exists(p):
            os.remove(p)
    vw1300(); sr500(); s2000(); mustang(); svj(); svj("straight"); svj("equal"); wrxsti()
