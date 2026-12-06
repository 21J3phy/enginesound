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
               [80e3, 8.5, 0.0010], (0.037, 0.0115, -2, 92, 2), (0.031, 0.0105, 86, 0, 2), spark=30, burn=48, eff=0.9237, ccv=(0.04, 0.02), spread=0.03, pops=1.0,
               # Variable valve timing: parked with almost no overlap at idle, swung to the full-power timing once the engine is working
               high_cam=dict(switchRpm=2300, intakeLift=0.0115, intakeOpen=28, intakeClose=66, exhaustLift=0.0105, exhaustOpen=62, exhaustClose=26))
    # The plenum (13 litres, one housing over the vee) and the airboxes (8 litres each) are boxes a few tenths of a metre
    # across, as long as half a wavelength of the firing tone at full speed: sound crosses them as waves. As single lumped
    # volumes they would swallow everything above a few hundred hertz, and the intake would be 40 dB too quiet.
    # The throttles feed a small centre volume (a real one: an orifice must not pour into a bare junction, but kept small,
    # since anything much bigger than a few centimetres is not one pressure at these frequencies); two 0.3 m sections run
    # from it to the ends of the vee, 6.4 litres each.
    junction(d, "plen_0", 325); node(d, "plen_1", 0.0004, 325); junction(d, "plen_2", 325)
    pipe(d, "plen_1", "plen_0", 0.30, 0.165, 325); pipe(d, "plen_1", "plen_2", 0.30, 0.165, 325)
    for bank, base, side in (("r", 0, -1), ("l", 6, 1)):
        chamber(d, "airbox_" + bank, 0.35, 0.170, 315); node(d, "pre_throttle_" + bank, 0.0005, 315)
        outlet(d, "inlet_" + bank, "intake", [-0.55, 0.80 * side, 1.00])            # on the roof pillar behind the side window
        pipe(d, "airbox_%s_in" % bank, "inlet_" + bank, 0.40, 0.090, 310, lining=0.18)
        pipe(d, "airbox_%s_out" % bank, "pre_throttle_" + bank, 0.25, 0.090, 315)
        orifice(d, "throttle", "pre_throttle_" + bank, "plen_1", 2 * area(0.065), "throttleIntake")   # two 65 mm throttles a side
        for k in range(6):
            pipe(d, "plen_%d" % (k // 2), "in:%d" % (base + k), 0.33 + 0.006 * k, 0.048, 335)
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
        # The silencer keeps each bank mostly to its own side and outlet, with a balance pipe between the two halves (as
        # twin-outlet silencers are built): the two tips carry different sounds, and the banks' differences reach the listener.
        for bank in ("r", "l"):
            junction(d, "silencer_in_" + bank, 700); junction(d, "silencer_out_" + bank, 600)
        pipe(d, "silencer_in_r", "silencer_in_l", 0.30, 0.055, 680)                   # balance pipe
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
            pipe(d, "cat_%s_out" % bank, "silencer_in_" + bank, 0.12 + extra, 0.076, 720, noise="exhaustRestrictions")
            # each half of the silencer case: a packed, perforated through-pipe, half the case's section
            pipe(d, "silencer_in_" + bank, "silencer_out_" + bank, 0.32, 0.074, 620, lining=0.08)
            tail(d, "silencer_out_" + bank, "tail_" + bank, [-2.30, 0.29 * (1 if bank == "l" else -1), 0.60], 0.20, 0.100, 560)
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


# ------------------------------------------------------------------ Lexus LFA, 1LR-GUE
def lfa():
    # Toyota numbering: cylinders 1-5 on one bank, 6-10 on the other. A 72 degree vee with even firing: one firing every 72 degrees.
    d = engine("Lexus LFA", "2010 to 2012. 1LR-GUE, 4.8 litre 72 degree V10, 412 kW (560 PS) at 8,700 rpm, 9,000 rpm limit.", "V10, 72 degrees",
               ["From Lexus and Toyota data: bore 88.0 mm, stroke 79.0 mm, 4,805 cc, compression 12.0:1, 72 degree vee, even firing,",
                "412 kW at 8,700 rpm, 480 N m at 7,000 rpm, 9,000 rpm limit, ten individual throttles, titanium rods and valves,",
                "six-speed ASG ratios (3.231, 2.188, 1.609, 1.233, 0.970, 0.795; 3.417 final drive behind a 1.259 counter gear), 1,480 kg dry.",
                "Not published, so estimated: rod length, valve sizes, lift and timing, the firing order (1-6-5-10-2-7-3-8-4-9, the usual",
                "even-fire V10 sequence), and every pipe and silencer dimension.",
                "Exhaust: equal-length five-into-one headers per bank, a catalyst per bank, the two banks meeting in the titanium silencer",
                "with its valves open, out through the three tips in a triangle at the centre of the diffuser.",
                "The crank and flywheel are the lightest here: idle to the limiter in well under a second, as the real car is known for.",
                "Measured in esrender's drive run: 496 N m at 5,600 rpm and 404 kW at 8,330 rpm, where the run shifts (Lexus: 480 and 412)."],
               10, 0.0880, 0.0790, 0.1380, 12.0, firing_from_order([1, 6, 5, 10, 2, 7, 3, 8, 4, 9], 72.0), [36] * 5 + [-36] * 5, 1050, 9000, 0.10,
               [72e3, 8.5, 0.0009], (0.0345, 0.0118, 0, 40, 2), (0.0290, 0.0108, 42, 2, 2), spark=30, burn=44, afr=12.8, eff=0.79,
               ccv=(0.05, 0.018), spread=0.025, wall=430, pops=0.55,
               high_cam=dict(switchRpm=2600, intakeLift=0.0118, intakeOpen=32, intakeClose=70, exhaustLift=0.0108, exhaustOpen=62, exhaustClose=28))
    # intake: two inlets beside the grille into one airbox and the surge tank; then a throttle and a short runner per cylinder
    node(d, "airbox", 0.012, 312); node(d, "tank", 0.0090, 320)
    for side, y in (("l", 0.48), ("r", -0.48)):
        outlet(d, "inlet_" + side, "intake", [2.05, y, 0.55])
        pipe(d, "airbox", "inlet_" + side, 0.55, 0.080, 308, lining=0.15)
    pipe(d, "airbox", "tank", 0.30, 0.095, 315)
    for c in range(10):
        node(d, "itb_%d" % c, 0.00012, 330)
        orifice(d, "throttle", "tank", "itb_%d" % c, area(0.045), "throttleIntake")
        pipe(d, "itb_%d" % c, "in:%d" % c, 0.13, 0.044, 335)
    junction(d, "silencer_in", 640)
    for bank, base, side in (("a", 0, -1), ("b", 5, 1)):
        junction(d, "col_" + bank, 880)
        for k in range(5):
            pipe(d, "ex:%d" % (base + k), "col_" + bank, 0.52, 0.040, 900, "nonlinear")     # equal length
        catalyst(d, "cat_" + bank, 0.13, 0.072, 780)
        pipe(d, "col_" + bank, "cat_%s_in" % bank, 0.22, 0.060, 840)
        pipe(d, "cat_%s_out" % bank, "silencer_in", 1.55 + (0.03 if side > 0 else 0.0), 0.0635, 680, noise="exhaustRestrictions")
    # the titanium silencer: a short packed through-pipe with the valves open
    junction(d, "silencer_out", 560)
    pipe(d, "silencer_in", "silencer_out", 0.34, 0.110, 600, lining=0.07)
    for i, (y, z) in enumerate(((-0.075, 0.40), (0.075, 0.40), (0.0, 0.52))):
        tail(d, "silencer_out", "tail_%d" % i, [-2.28, y, z], 0.12, 0.075, 540)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=1)
    mech(d, [0.95, 0.0, 0.55], combustion=0.9, slap=0.6, valve=0.8, bay=2600, scale=1.05)
    car(d, "Lexus LFA", 1555, [3.231, 2.188, 1.609, 1.233, 0.970, 0.795], 3.417 * 1.259, 0.3455, 0.61, 0.013, 720, 4.505, 1.895,
        grip=1.2, driven=0.52, wheel_inertia=3.0, source="Lexus LFA owner's manual and press data")
    save(d, "lexus-lfa", -20, 1.0)


# ------------------------------------------------------------------ Chevrolet Corvette Z06 (C8), LT6
def z06():
    # GM numbering: odd cylinders on the left bank front to back, even on the right. Flat-plane crank, firing order
    # 1-4-3-8-7-6-5-2: the banks take turns, so each bank fires evenly every 180 degrees.
    d = engine("Chevrolet Corvette Z06", "C8, 2023 on. LT6, 5.5 litre flat-plane V8, 670 hp at 8,400 rpm, 8,600 rpm limit, mid-engined.", "V8, 90 degrees, flat-plane",
               ["From GM: bore 104.25 mm, stroke 80 mm, compression 12.5:1, DOHC four valves, flat-plane crank, firing order 1-4-3-8-7-6-5-2,",
                "670 hp at 8,400 rpm, 460 lb ft at 6,300 rpm, 8,600 rpm limit, two 87 mm throttles, 5.56 final drive.",
                "The eight gear ratios are the Tremec TR-9080's as commonly listed; check them against GM's sheet.",
                "Not published, so estimated: rod length, valve sizes, lift and timing, and every pipe and silencer dimension.",
                "Each bank's four primaries meet in one collector, so each bank pulses evenly every 180 degrees: that is the shriek.",
                "Exhaust set as in Track mode: the valves open, out through the four centre tips.",
                "Measured in esrender's drive run: 613 N m at 6,450 rpm and 458 kW at 7,850 rpm, where the run shifts (GM: 624 and 500 at 8,400)."],
               8, 0.10425, 0.0800, 0.1500, 12.5, firing_from_order([1, 4, 3, 8, 7, 6, 5, 2]), [-45, 45] * 4, 800, 8600, 0.13,
               [75e3, 9.5, 0.0010], (0.0410, 0.0135, 4, 44, 2), (0.0340, 0.0125, 48, 6, 2), spark=28, burn=46, afr=12.8, eff=0.79,
               ccv=(0.06, 0.02), spread=0.025, wall=430, pops=0.6,
               high_cam=dict(switchRpm=2800, intakeLift=0.0145, intakeOpen=30, intakeClose=74, exhaustLift=0.0130, exhaustOpen=66, exhaustClose=26))
    node(d, "plenum", 0.0095, 322)
    for side, y in (("l", 1), ("r", -1)):
        node(d, "airbox_" + side, 0.007, 315); node(d, "pre_throttle_" + side, 0.0005, 315)
        outlet(d, "inlet_" + side, "intake", [-0.35, 0.98 * y, 0.70])                 # the scoops ahead of the rear wheels
        pipe(d, "airbox_" + side, "inlet_" + side, 0.45, 0.085, 310, lining=0.15)
        pipe(d, "airbox_" + side, "pre_throttle_" + side, 0.25, 0.087, 315)
        orifice(d, "throttle", "pre_throttle_" + side, "plenum", area(0.087), "throttleIntake")
    for c in range(8):
        pipe(d, "plenum", "in:%d" % c, 0.22, 0.050, 335)
    for bank, cyls, side in (("l", (0, 2, 4, 6), 1), ("r", (1, 3, 5, 7), -1)):
        junction(d, "col_" + bank, 880)
        for k, c in enumerate(cyls):
            pipe(d, "ex:%d" % c, "col_" + bank, 0.46 + 0.01 * k, 0.044, 900, "nonlinear")
        catalyst(d, "cat_" + bank, 0.14, 0.078, 780)
        pipe(d, "col_" + bank, "cat_%s_in" % bank, 0.15, 0.064, 840)
        junction(d, "muffler_%s_in" % bank, 600); junction(d, "muffler_%s_out" % bank, 560)
        pipe(d, "cat_%s_out" % bank, "muffler_%s_in" % bank, 0.55, 0.0635, 700, noise="exhaustRestrictions")
        pipe(d, "muffler_%s_in" % bank, "muffler_%s_out" % bank, 0.45, 0.120, 600, lining=0.10)
        for i, yy in enumerate((0.09, 0.22)):
            tail(d, "muffler_%s_out" % bank, "tail_%s_%d" % (bank, i), [-2.32, yy * side, 0.45], 0.12, 0.072, 540)
    pipe(d, "muffler_l_in", "muffler_r_in", 0.25, 0.050, 600)                       # the banks share the silencer case
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0)
    mech(d, [-0.55, 0.0, 0.55], combustion=1.0, slap=0.8, valve=0.9, bay=2500)
    car(d, "Chevrolet Corvette Z06 (C8)", 1640, [2.905, 1.759, 1.220, 0.878, 0.653, 0.508, 0.397, 0.320], 5.56, 0.353, 0.70, 0.013, 950, 4.685, 2.025,
        grip=1.3, driven=0.60, wheel_inertia=3.6, source="GM press data for the 2023 Z06")
    save(d, "chevrolet-corvette-z06-c8", -18, 0.8)


# ------------------------------------------------------------------ Chevrolet Corvette ZR1 (C7), LT5 with its supercharger
def zr1():
    # GM numbering: odd cylinders on the left bank, even on the right. Cross-plane crank, firing order 1-8-7-2-6-5-4-3.
    d = engine("Chevrolet Corvette ZR1", "C7, 2019. LT5, 6.2 litre supercharged V8 (Eaton R2650), 755 hp at 6,300 rpm, 715 lb ft, seven-speed manual.", "V8, 90 degrees, supercharged",
               ["From GM: bore 103.25 mm, stroke 92 mm, compression 10.0:1, pushrod two valves, titanium intake valves,",
                "755 hp at 6,300 rpm, 715 lb ft at 4,400 rpm, 6,500 rpm limit. Supercharger: Eaton R2650 TVS, 2.65 litres a turn,",
                "four-lobe twisted rotors, about 0.96 bar at 15,860 rotor rpm, which puts the belt at 2.44 rotor turns per crank turn.",
                "The throttle is ahead of the blower; a bypass valve lets the rotors idle off boost and shuts as the pedal goes down.",
                "Valve sizes are the LT4's 2.13 and 1.59 in; lift, timing, rod length and every pipe and silencer dimension are estimates.",
                "The seven-speed ratios are estimates for the Tremec TR-6070 in this car.",
                "The whine is the rotors: each turn opens eight pockets of inlet air to the boost, and boost rushes back into each one.",
                "Measured in esrender's drive run: 936 N m, 572 kW at 6,000 rpm, 0.93 bar (GM: 969 N m, 563 kW, about 0.96 bar)."],
               8, 0.10325, 0.0920, 0.1549, 10.0, firing_from_order([1, 8, 7, 2, 6, 5, 4, 3]), [-45, 45] * 4, 700, 6500, 0.30,
               [80e3, 11.0, 0.0013], (0.0541, 0.0128, 4, 58, 1), (0.0404, 0.0138, 66, 8, 1), spark=22, burn=50, afr=11.8, eff=0.71,
               ccv=(0.08, 0.02), spread=0.03, wall=440, pops=0.5)
    node(d, "airbox", 0.014, 310); node(d, "pre_throttle", 0.0006, 310); node(d, "sc_in", 0.0030, 320)
    node(d, "sc_out", 0.0070, 335, rate=120.0)                                       # the plenum under the rotors, with the intercooler bricks
    outlet(d, "inlet", "intake", [2.20, 0.0, 0.55])
    pipe(d, "airbox", "inlet", 0.35, 0.110, 305, lining=0.12); pipe(d, "airbox", "pre_throttle", 0.45, 0.100, 310)
    orifice(d, "throttle", "pre_throttle", "sc_in", area(0.095), "throttleIntake")
    orifice(d, "bypass", "sc_out", "sc_in", area(0.058))
    for c in range(8):
        pipe(d, "sc_out", "in:%d" % c, 0.20, 0.050, 345)
    for bank, cyls, side in (("l", (0, 2, 4, 6), 1), ("r", (1, 3, 5, 7), -1)):
        junction(d, "col_" + bank, 860)
        for k, c in enumerate(cyls):
            pipe(d, "ex:%d" % c, "col_" + bank, 0.18 + 0.07 * k, 0.044, 880, "nonlinear")     # short, unequal, cast-style
        catalyst(d, "cat_" + bank, 0.15, 0.072, 760)
        pipe(d, "col_" + bank, "cat_%s_in" % bank, 0.12, 0.064, 800)
        junction(d, "x_" + bank, 640)
        pipe(d, "cat_%s_out" % bank, "x_" + bank, 1.30, 0.0635, 680, noise="exhaustRestrictions")
        junction(d, "muffler_%s_in" % bank, 480); junction(d, "muffler_%s_out" % bank, 460)
        pipe(d, "x_" + bank, "muffler_%s_in" % bank, 1.15, 0.0635, 560)
        pipe(d, "muffler_%s_in" % bank, "muffler_%s_out" % bank, 0.55, 0.115, 470, lining=0.12)   # valves open: the straight route through the box
        for i, yy in enumerate((0.09, 0.22)):
            tail(d, "muffler_%s_out" % bank, "tail_%s_%d" % (bank, i), [-2.28, yy * side, 0.36], 0.12, 0.090, 440)
    pipe(d, "x_l", "x_r", 0.20, 0.0635, 640)                                         # the X-pipe
    d["supercharger"] = dict(**{"from": "sc_in", "to": "sc_out"}, displacement=0.00265, driveRatio=2.44, lobes=4, leakArea=0.00072,
                             efficiency=0.68, whineLevel=1.2)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0)
    mech(d, [1.30, 0.0, 0.62], combustion=1.0, slap=1.0, valve=1.2, bay=2200, scale=0.9)
    car(d, "Chevrolet Corvette ZR1 (C7)", 1675, [2.29, 1.61, 1.21, 1.00, 0.85, 0.69, 0.57], 3.42, 0.338, 0.78, 0.013, 1150, 4.49, 1.97,
        grip=1.15, driven=0.50, wheel_inertia=3.6, source="GM press data for the 2019 ZR1")
    save(d, "chevrolet-corvette-zr1-c7", -16, 1.0)


# ------------------------------------------------------------------ Ferrari 458 Italia, F136 FB
def f458():
    # Ferrari numbering: cylinders 1-4 on the right bank front to back, 5-8 on the left. Flat-plane, firing 1-5-3-7-4-8-2-6.
    d = engine("Ferrari 458 Italia", "2009 to 2015. F136 FB, 4.5 litre flat-plane V8, 570 CV at 9,000 rpm, mid-engined, seven-speed dual clutch.", "V8, 90 degrees, flat-plane",
               ["From Ferrari: bore 94 mm, stroke 81 mm, 4,497 cc, compression 12.5:1, flat-plane crank, 570 CV at 9,000 rpm,",
                "540 N m at 6,000 rpm, 9,000 rpm limit, direct injection, dry sump.",
                "Gear ratios 3.08, 2.18, 1.63, 1.29, 1.03, 0.84, 0.69 with a 5.14 final drive, as Wikipedia lists them: one source only.",
                "Not published, so estimated: the firing order (1-5-3-7-4-8-2-6, alternating banks), rod length, valve sizes, lift and",
                "timing, and every pipe and silencer dimension.",
                "Each bank's four primaries pair off and meet again (four into two into one), then a catalyst per bank and the silencer",
                "with its bypass valves open, out through the three tips stacked at the centre.",
                "Measured in esrender's drive run: 521 N m at 6,230 rpm and 413 kW at 8,350 rpm, where the run shifts (Ferrari: 540 and 419 at 9,000)."],
               8, 0.0940, 0.0810, 0.1430, 12.5, firing_from_order([1, 5, 3, 7, 4, 8, 2, 6]), [45] * 4 + [-45] * 4, 1000, 9000, 0.11,
               [72e3, 8.5, 0.0009], (0.0365, 0.0122, 2, 42, 2), (0.0300, 0.0112, 46, 4, 2), spark=30, burn=44, afr=12.8, eff=0.82,
               ccv=(0.05, 0.018), spread=0.025, wall=430, pops=0.7,
               high_cam=dict(switchRpm=2800, intakeLift=0.0125, intakeOpen=32, intakeClose=74, exhaustLift=0.0115, exhaustOpen=68, exhaustClose=30))
    node(d, "plenum", 0.0080, 322)
    for side, y in (("r", -1), ("l", 1)):
        node(d, "airbox_" + side, 0.006, 315); node(d, "pre_throttle_" + side, 0.0004, 315)
        outlet(d, "inlet_" + side, "intake", [-1.30, 0.72 * y, 1.00])                  # the intakes beside the rear screen
        pipe(d, "airbox_" + side, "inlet_" + side, 0.40, 0.080, 310, lining=0.15)
        pipe(d, "airbox_" + side, "pre_throttle_" + side, 0.22, 0.078, 315)
        orifice(d, "throttle", "pre_throttle_" + side, "plenum", area(0.076), "throttleIntake")
    for c in range(8):
        pipe(d, "plenum", "in:%d" % c, 0.20, 0.046, 335)
    junction(d, "silencer_in", 650)
    for bank, base, side in (("r", 0, -1), ("l", 4, 1)):
        # 1 and 4 pair off, 2 and 3: within a bank they fire 180 degrees apart in pairs, so each pair is evenly spaced
        junction(d, "y14_" + bank, 880); junction(d, "y23_" + bank, 880); junction(d, "col_" + bank, 840)
        for k, y in ((0, "y14_"), (3, "y14_"), (1, "y23_"), (2, "y23_")):
            pipe(d, "ex:%d" % (base + k), y + bank, 0.40, 0.040, 900, "nonlinear")
        pipe(d, "y14_" + bank, "col_" + bank, 0.28, 0.050, 860); pipe(d, "y23_" + bank, "col_" + bank, 0.28, 0.050, 860)
        catalyst(d, "cat_" + bank, 0.13, 0.072, 780)
        pipe(d, "col_" + bank, "cat_%s_in" % bank, 0.12, 0.062, 820)
        pipe(d, "cat_%s_out" % bank, "silencer_in", 0.55 + (0.03 if side > 0 else 0.0), 0.0635, 700, noise="exhaustRestrictions")
    junction(d, "silencer_out", 580)
    pipe(d, "silencer_in", "silencer_out", 0.36, 0.115, 620, lining=0.08)
    for i, (y, z) in enumerate(((-0.11, 0.52), (0.11, 0.52), (0.0, 0.64))):
        tail(d, "silencer_out", "tail_%d" % i, [-2.30, y, z], 0.10, 0.080, 560)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0)
    mech(d, [-0.55, 0.0, 0.55], combustion=0.9, slap=0.7, valve=0.9, bay=2600, scale=1.05)
    car(d, "Ferrari 458 Italia", 1640, [3.08, 2.18, 1.63, 1.29, 1.03, 0.84, 0.69], 5.14, 0.357, 0.65, 0.013, 800, 4.527, 1.937,
        grip=1.25, driven=0.58, wheel_inertia=3.2, source="Ferrari press data; gear ratios from Wikipedia")
    save(d, "ferrari-458-italia", -18, 0.8)


# ------------------------------------------------------------------ Ferrari 812 Superfast, F140 GA
def f812(novitec=False):
    """novitec: the same car with Novitec's race exhaust (the version without flap regulation): their 100-cell sport
    metal catalysts in place of the factory ones, a crossover between the banks, and straight-through back boxes with the
    factory flaps deleted, out through the same four tips."""
    # Ferrari numbering: cylinders 1-6 on the right bank front to back, 7-12 on the left. Firing 1-7-5-11-3-9-6-12-2-8-4-10,
    # the order of Ferrari's V12s: the banks take turns, each fires every 120 degrees, one firing every 60.
    name = "Ferrari 812 Superfast" + (" (Novitec exhaust)" if novitec else "")
    summary = "2017 to 2023. F140 GA, 6.5 litre 65 degree V12, 800 CV at 8,500 rpm, front-mid engine, seven-speed dual clutch." + (
        " Novitec race exhaust: 100-cell sport catalysts, a crossover, straight-through boxes, no flaps." if novitec else "")
    d = engine(name, summary, "V12, 65 degrees",
               ["From Ferrari: bore 94.0 mm, stroke 78.0 mm, 6,496 cc, compression 13.6:1, 65 degree vee, 800 CV (588 kW) at 8,500 rpm,",
                "718 N m at 7,000 rpm, 8,900 rpm limit, 350 bar direct injection, continuously variable cam timing, dry sump.",
                "Gear ratios are not published: those here are the 458's seven-speed set shortened by 6 percent, as Ferrari says the 812's",
                "are against the F12's, on the 458's final drive: 340 km/h at about 8,700 rpm in seventh (Ferrari: over 340).",
                "The 65 degree vee fires evenly, every 60 degrees: Ferrari offsets the crankpins to make up the 5 degrees.",
                "Not published, so estimated: rod length, valve sizes, lift and timing, and every pipe and silencer dimension.",
                "Each bank's six primaries meet in pairs of three, then a catalyst per bank, about 2.6 m of pipe under the car to the",
                "silencer at the back, with its bypass valves open, and two tips a side at the ends of the diffuser."] + ([
                "Novitec exhaust: their race system without flap regulation, in stainless steel or Inconel (the sound is the same here).",
                "From Novitec's listings: 100-cell sport metal catalysts, no flaps. Its internals are not published: the crossover between",
                "the banks and the straight-through, lightly packed back boxes follow what owners describe and are estimates.",
                "No open recording of this exact car was checked against."] if novitec else []),
               12, 0.0940, 0.0780, 0.1480, 13.6, firing_from_order([1, 7, 5, 11, 3, 9, 6, 12, 2, 8, 4, 10]), [32.5] * 6 + [-32.5] * 6, 1000, 8900, 0.14,
               [80e3, 8.5, 0.0010], (0.0375, 0.0120, -2, 90, 2), (0.0310, 0.0110, 84, 0, 2), spark=30, burn=46, afr=12.8, eff=0.86,
               ccv=(0.04, 0.018), spread=0.025, wall=430, pops=1.3 if novitec else 0.8,
               high_cam=dict(switchRpm=2500, intakeLift=0.0120, intakeOpen=30, intakeClose=70, exhaustLift=0.0110, exhaustOpen=64, exhaustClose=28))
    # intake: an inlet each side of the grille, an airbox per bank, a throttle per bank, one plenum in waves over the vee
    junction(d, "plen_0", 325); node(d, "plen_1", 0.0004, 325); junction(d, "plen_2", 325)
    pipe(d, "plen_1", "plen_0", 0.28, 0.160, 325); pipe(d, "plen_1", "plen_2", 0.28, 0.160, 325)
    for bank, base, side in (("r", 0, -1), ("l", 6, 1)):
        chamber(d, "airbox_" + bank, 0.32, 0.160, 312); node(d, "pre_throttle_" + bank, 0.0005, 315)
        outlet(d, "inlet_" + bank, "intake", [2.20, 0.42 * side, 0.50])
        pipe(d, "airbox_%s_in" % bank, "inlet_" + bank, 0.50, 0.090, 308, lining=0.15)
        pipe(d, "airbox_%s_out" % bank, "pre_throttle_" + bank, 0.22, 0.090, 315)
        orifice(d, "throttle", "pre_throttle_" + bank, "plen_1", area(0.088), "throttleIntake")
        for k in range(6):
            pipe(d, "plen_%d" % (k // 2), "in:%d" % (base + k), 0.30 + 0.006 * k, 0.050, 335)
    if novitec:
        junction(d, "x_pipe", 700)
    else:
        for bank in ("r", "l"):
            junction(d, "silencer_in_" + bank, 640); junction(d, "silencer_out_" + bank, 580)
        pipe(d, "silencer_in_r", "silencer_in_l", 0.40, 0.055, 620)                   # balance pipe inside the silencer
    for bank, base, side, extra in (("r", 0, -1, 0.0), ("l", 6, 1, 0.04)):
        junction(d, "merge_" + bank, 820)
        for grp, lo in (("a", 0), ("b", 3)):
            junction(d, "col_%s_%s" % (bank, grp), 870)
            for k in range(lo, lo + 3):
                pipe(d, "ex:%d" % (base + k), "col_%s_%s" % (bank, grp), 0.40 + 0.03 * (k % 3), 0.042, 890, "nonlinear")
            pipe(d, "col_%s_%s" % (bank, grp), "merge_" + bank, 0.22 + (0.03 if grp == "b" else 0.0), 0.058, 850)
        if novitec:
            catalyst(d, "cat_" + bank, 0.10, 0.080, 770, lining=0.02)                    # 100 cell: a short, nearly open metal core
        else:
            catalyst(d, "cat_" + bank, 0.14, 0.086, 770)
        pipe(d, "merge_" + bank, "cat_%s_in" % bank, 0.10 + extra, 0.076, 800)
        if novitec:
            # the crossover a third of the way back, then the bank's own pipe on to its straight-through box
            pipe(d, "cat_%s_out" % bank, "x_pipe", 0.90 + extra, 0.076, 720, noise="exhaustRestrictions")
            junction(d, "box_in_" + bank, 620); junction(d, "box_out_" + bank, 580)
            pipe(d, "x_pipe", "box_in_" + bank, 1.55, 0.076, 660)
            pipe(d, "box_in_" + bank, "box_out_" + bank, 0.38, 0.090, 600, lining=0.03)
            src, tip = "box_out_" + bank, 0.100
        else:
            pipe(d, "cat_%s_out" % bank, "silencer_in_" + bank, 2.45 + extra, 0.0700, 700, noise="exhaustRestrictions")
            pipe(d, "silencer_in_" + bank, "silencer_out_" + bank, 0.36, 0.076, 600, lining=0.10)
            src, tip = "silencer_out_" + bank, 0.090
        for i, y in enumerate((0.55, 0.70)):
            tail(d, src, "tail_%s%d" % (bank, i), [-2.33, y * side, 0.42], 0.16, tip, 540)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0)
    mech(d, [1.05, 0.0, 0.60], combustion=0.9, slap=0.7, valve=0.9, bay=2600)
    car(d, name, 1750, [3.08 * 0.94, 2.18 * 0.94, 1.63 * 0.94, 1.29 * 0.94, 1.03 * 0.94, 0.84 * 0.94, 0.69 * 0.94], 5.14, 0.360, 0.72, 0.013, 950,
        4.657, 1.971, grip=1.25, driven=0.53, wheel_inertia=4.0, source="Ferrari press data; gear ratios estimated", gearbox="paddle")
    save(d, "ferrari-812-superfast" + ("-novitec" if novitec else ""), -22 if novitec else -19, 0.9)


# ------------------------------------------------------------------ Toyota Supra (A80) with a built 2JZ-GTE and one big turbo
def supra1000():
    # Cylinders 1 (front) to 6, firing order 1-5-3-6-2-4. The engine, cams and turbo are a typical 1,000 hp build, not one car.
    d = engine("Toyota Supra 2JZ, 1000 hp", "A80 Supra, built 2JZ-GTE. One 92 mm turbo, 2.7 bar, 272 degree cams, no blow-off valve, screamer pipe.", "Inline six, turbocharged",
               ["Engine from Toyota's data for the 2JZ-GTE: bore and stroke 86 mm, rod 142 mm, compression 8.5:1, firing order 1-5-3-6-2-4.",
                "Gearbox: the Getrag V160 six-speed (3.827, 2.360, 1.685, 1.312, 1.000, 0.793) with a 3.133 final drive.",
                "The build is a typical 1,000 hp street-and-drag car, not one particular car: forged bottom end, 272 degree 10.25 mm cams on 114 degree centres,",
                "a big single turbo (92 mm compressor wheel on a T4 hotside) on a steam-pipe manifold, 2.7 bar, a front intercooler,",
                "a 90 mm throttle, a 4 inch straight-through exhaust with no catalyst, and the wastegate open to the air (screamer pipe).",
                "There is no blow-off valve. Shut the throttle at boost and the air in the charge pipes has nowhere to go: it stops the",
                "compressor, runs backwards out of the filter and recovers, again and again until the shaft slows. That is the flutter,",
                "and it comes out of the compressor's own map and the slug of air in it, not from a sound effect.",
                "The wheel spools late: full boost from about 5,500 rpm, as these turbos do.",
                "Measured in esrender's drive run: 1,061 N m at 5,800 rpm and 718 kW (963 hp) at 6,500 rpm on 2.75 bar, still climbing.",
                "Each lift at boost surges the compressor about five times a second for one to two seconds."],
               6, 0.0860, 0.0860, 0.1420, 8.5, firing_from_order([1, 5, 3, 6, 2, 4]), [0] * 6, 950, 8500, 0.19, [80e3, 10.5, 0.0013],
               (0.0340, 0.01025, 22, 70, 2), (0.0290, 0.01025, 70, 22, 2), spark=18, burn=50, afr=11.6, eff=0.67,
               ccv=(0.16, 0.03), spread=0.04, wall=440, pops=0.9)
    # intake: open cone filter on the compressor, hot pipe, front intercooler, cold pipe, throttle, sheet-metal plenum
    node(d, "comp_in", 0.0015, 305); node(d, "hotside", 0.0020, 380)
    node(d, "intercooler", 0.0110, 320, rate=60.0); node(d, "pre_throttle", 0.0012, 320); node(d, "plenum", 0.0065, 325)
    outlet(d, "inlet", "intake", [1.70, 0.42, 0.55])
    pipe(d, "comp_in", "inlet", 0.10, 0.100, 300, lining=0.05)
    pipe(d, "hotside", "intercooler", 0.90, 0.076, 360); pipe(d, "intercooler", "pre_throttle", 1.00, 0.076, 325)
    orifice(d, "throttle", "pre_throttle", "plenum", area(0.090), "throttleIntake")
    for c in range(6):
        pipe(d, "plenum", "in:%d" % c, 0.20, 0.050, 330)
    # exhaust: six primaries into one collector, the turbine, a 4 inch downpipe and a straight-through silencer
    node(d, "up_pipe", 0.0010, 980); node(d, "downpipe", 0.0016, 850)
    for c in range(6):
        pipe(d, "ex:%d" % c, "up_pipe", 0.34 + 0.025 * abs(c - 2.5), 0.042, 940, "nonlinear")
    node(d, "gate", 0.0004, 900)                                                       # the wastegate's outlet flange and bend
    orifice(d, "wastegate", "up_pipe", "gate", area(0.060), "boostValves")              # a 60 mm external wastegate
    outlet(d, "screamer", "exhaust", [1.05, -0.92, 0.32])
    pipe(d, "gate", "screamer", 0.55, 0.0635, 800)                                       # its own 2.5 inch pipe out through the fender
    # The joints in the 4 inch system are real volumes, not small merges: at 1,000 hp the gas leaves through them at half
    # the speed of sound, and a merge too small to hold a step's worth of it empties and runs away numerically.
    node(d, "dp_end", 0.0006, 760)
    pipe(d, "downpipe", "dp_end", 0.85, 0.1016, 800)
    node(d, "muffler_in", 0.0008, 560); node(d, "muffler_out", 0.0008, 520)
    pipe(d, "dp_end", "muffler_in", 2.40, 0.1016, 640, noise="exhaustRestrictions")
    pipe(d, "muffler_in", "muffler_out", 0.50, 0.130, 540, lining=0.06)                  # straight-through, lightly packed
    tail(d, "muffler_out", "tail", [-2.30, -0.55, 0.32], 0.25, 0.1016, 500)
    d["turbo"] = dict(turbineFrom="up_pipe", turbineTo="downpipe", turbineArea=0.00145, compressorFrom="comp_in", compressorTo="hotside",
                      compressorDiameter=0.092, compressorBlades=12, inertia=1.4e-4, wastegateBar=2.7, efficiency=0.68,
                      ductLength=0.30, ductArea=area(0.068), surgeFlow=0.06, chokeRatio=3.2, workCoefficient=0.52)
    d["sourceGainsDb"] = dict(exhaustValves=0, exhaustRestrictions=0, throttleIntake=0, boostValves=4)
    mech(d, [1.30, 0.0, 0.55], combustion=1.2, slap=1.0, valve=1.1, bay=2400)
    car(d, "Toyota Supra (A80), 1000 hp build", 1620, [3.827, 2.360, 1.685, 1.312, 1.000, 0.793], 3.133, 0.339, 0.58, 0.014, 1600, 4.515, 1.81,
        grip=1.2, driven=0.47, wheel_inertia=3.0, source="Toyota service data for the 2JZ-GTE and V160; the build is typical, not one car")
    save(d, "toyota-supra-2jz-1000hp", -18, 0.9)


if __name__ == "__main__":
    for old in ("single-500", "inline4-2000", "v8-crossplane-5000", "v12-6000", "turbo4-2000"):
        p = os.path.join(OUT, old + ".json")
        if os.path.exists(p):
            os.remove(p)
    vw1300(); sr500(); s2000(); mustang(); svj(); svj("straight"); svj("equal"); wrxsti()
    lfa(); z06(); zr1(); f458(); f812(); f812(True); supra1000()
