// Engine sound simulation core.
//
// One coupled Gas path advanced at a fixed Solver rate, three Sound sources (Exhaust, Intake, Mechanical)
// radiated to a Listening position outside the car, and the drivetrain that loads the engine.
// Build an engine with the es_add_* calls, call es_finalize, then es_render from the audio thread.
// Setters and es_get_telemetry may be called from any thread while es_render runs.
#ifndef ENGINECORE_H
#define ENGINECORE_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct ESEngine ESEngine;

#define ES_MAX_CYL 16


// ---------------------------------------------------------------- building an engine
typedef struct {
    float solver_rate;       // Solver rate, steps per second (96000)
    float output_rate;       // audio rate (48000); solver_rate must be 1x or 2x this
    uint32_t seed;           // every random stream derives from this, so renders repeat exactly
    int threads;             // processor cores to use for the pipes (1 = all on the calling thread)
    float cell_scale;        // finite-volume cell size relative to the default of about 13 mm (0.5 = half the size, four times the work)
} ESConfig;

ESEngine *es_create(const ESConfig *cfg);
void es_destroy(ESEngine *e);

typedef struct {
    int cylinders;
    float bore, stroke, rod, compression;         // metres
    float firing_deg[ES_MAX_CYL];                 // crank angle 0..720 at which each cylinder is at firing top dead centre
    float idle_rpm, redline_rpm;
    float inertia;                                // kg m2, crank and flywheel
    float fmep_a, fmep_b, fmep_c;                 // friction mean effective pressure, Pa = a + b*rpm + c*rpm^2
    float in_dia, in_lift, in_open_btdc, in_close_abdc; int in_count;   // per valve; angles in crank degrees
    float ex_dia, ex_lift, ex_open_bbdc, ex_close_atdc; int ex_count;
    float port_in_volume, port_ex_volume;         // m3, the passage in the head between valve and pipe
    float spark_advance_deg, burn_duration_deg;   // at mid speed; the core advances and stretches them with speed and load
    float afr;                                    // air-fuel ratio by mass
    float combustion_eff;                         // share of the fuel's heat that ends up in the gas
    float ccv_idle, ccv_load;                     // Cycle-to-cycle variation of heat release (relative sd) at idle and at full load
    float cyl_spread;                             // fixed spread between cylinders (relative sd)
    float wall_temp;                              // K, cylinder wall
    // A second cam profile that takes over above a speed (Honda VTEC and the like). cam_switch_rpm 0 = none.
    float cam_switch_rpm;
    float in_lift_hi, in_open_btdc_hi, in_close_abdc_hi, ex_lift_hi, ex_open_bbdc_hi, ex_close_atdc_hi;
    // Spark timing at idle, degrees before top dead centre (negative = after). Engines idle with the spark held back,
    // so the charge is still burning when the exhaust valve opens: that is what makes an idle sharp instead of soft.
    float idle_spark_deg; int has_idle_spark;
    // Fuelling. A carburettor keeps feeding fuel when the throttle shuts, so charges misfire and burn late in the exhaust.
    // An injected engine cuts fuel on overrun; sports cars first keep firing with the spark held far back, which crackles.
    int carburettor;
    float overrun_pops;                           // 0 = plain fuel cut on overrun, 1 = a long, loud crackle
    unsigned char bank[ES_MAX_CYL];               // which bank each cylinder is on, 0 or 1 (all 0 for an engine with one)
} ESEngineSpec;
void es_set_engine(ESEngine *e, const ESEngineSpec *spec);

// Nodes are places where gas collects. Pipes and orifices join two nodes.
#define ES_AMBIENT (-1)
#define ES_INTAKE_PORT(cyl) (1000 + (cyl))
#define ES_EXHAUST_PORT(cyl) (2000 + (cyl))
enum { ES_SRC_EXHAUST = 0, ES_SRC_INTAKE = 1, ES_SRC_MECHANICAL = 2 };
enum { ES_PIPE_NONLINEAR = 0, ES_PIPE_LINEAR = 1 };   // Nonlinear section (finite volume) or Linear section (travelling waves)
enum { ES_ORIFICE_FIXED = 0, ES_ORIFICE_THROTTLE = 1, ES_ORIFICE_WASTEGATE = 2, ES_ORIFICE_BLOWOFF = 3, ES_ORIFICE_BYPASS = 4 };
// Flow noise source groups, each with one Source gain.
enum { ES_NOISE_NONE = -1, ES_NOISE_EXHAUST_VALVES = 0, ES_NOISE_EXHAUST_RESTRICTIONS = 1, ES_NOISE_THROTTLE_INTAKE = 2,
       ES_NOISE_BOOST_VALVES = 3, ES_NOISE_TAILPIPE_JET = 4, ES_NOISE_GROUPS = 5 };

int es_add_volume(ESEngine *e, float volume_m3, float wall_temp_k, float wall_rate_per_s);   // returns a node id
// An open end radiating to the outside at a position on the car (same axes as es_set_listener). Returns a node id.
int es_add_outlet(ESEngine *e, int source, float x, float y, float z);
int es_add_pipe(ESEngine *e, int kind, int from_node, int to_node, float length, float diameter, float wall_temp_k);
// Sound-absorbing lining of a linear pipe (a perforated tube in packing): the share of wave amplitude lost per pass, 0 to 0.6.
void es_set_pipe_lining(ESEngine *e, int pipe, float amount);
// Flow noise made where gas squeezes into this pipe from a volume: the entry loss fluctuates. Group as for orifices.
void es_set_pipe_noise(ESEngine *e, int pipe, int noise_group);
int es_add_orifice(ESEngine *e, int kind, int from_node, int to_node, float area_m2, int noise_group);
void es_set_source_gain_db(ESEngine *e, int noise_group, float db);

typedef struct {
    int turbine_from, turbine_to;   // nodes on the exhaust side
    float turbine_area;             // m2, effective nozzle area
    int comp_from, comp_to;         // nodes on the intake side
    float comp_diameter;            // m, compressor wheel
    int comp_blades;
    float inertia;                  // kg m2
    float wastegate_pa;             // boost (gauge) at which the wastegate opens
    float efficiency;               // combined
    // The compressor with the air in its inlet and diffuser given mass (0 = the older model, where the flow follows the
    // pressure difference at once). Its pressure rise then follows a measured-style map: highest at the surge line and
    // lower at both less and more flow. Shut the throttle at boost with nowhere for the air to go and the flow stalls,
    // reverses and recovers again and again: compressor surge, the flutter.
    float duct_length, duct_area;   // m, m2: inducer, wheel passages and diffuser taken together as one slug of air
    float surge_flow;               // flow coefficient at the surge line, mass flow / (rho U D^2) (0 = 0.06)
    float choke_ratio;              // flow at choke over flow at the surge line (0 = 3.2)
    float work_coef;                // ideal pressure rise at the surge line as a share of U^2 (0 = 0.5)
} ESTurboSpec;
void es_set_turbo(ESEngine *e, const ESTurboSpec *spec);

// A supercharger driven from the crank by a belt: a Roots or twin-screw blower, whose rotors move a fixed volume of air
// per turn. The air is pushed in at the outlet's pressure as each pocket opens, which is the whine. A bypass orifice
// (kind ES_ORIFICE_BYPASS) between outlet and inlet is held open at part throttle and closes as the pedal goes down.
typedef struct {
    int from, to;                   // the inlet (usually after the throttle) and the outlet (the plenum under the rotors)
    float displacement;             // m3 of air moved per rotor turn
    float drive_ratio;              // rotor turns per crank turn
    int lobes;                      // per rotor; each turn opens twice this many pockets to the outlet
    float leak_area;                // m2, the clearances air leaks back through
    float efficiency;               // adiabatic
    float whine_level;              // the rotor case's own whine in the Mechanical source (1 = default)
} ESSuperchargerSpec;
void es_set_supercharger(ESEngine *e, const ESSuperchargerSpec *spec);

#define ES_MAX_MODES 16
typedef struct {
    int modes; float mode_hz[ES_MAX_MODES], mode_q[ES_MAX_MODES], mode_gain[ES_MAX_MODES];
    float combustion_level, slap_level, valve_level;    // linear, 1 = default
    float fan_blades, fan_ratio, fan_level;             // a belt-driven fan: blades, turns per crank turn, level (0 = none)
    float x, y, z;                                      // middle of the engine on the car
    float bay_lowpass_hz;                               // how much the body muffles it
    float starter_teeth;                                // ring-gear teeth, for the starter's whine (0 = 120)
} ESMechSpec;
void es_set_mechanical(ESEngine *e, const ESMechSpec *spec);

#define ES_MAX_GEARS 8
typedef struct {
    float mass;                     // kg, car with driver
    int gears; float ratio[ES_MAX_GEARS]; float final_drive;
    float tyre_radius, cda, crr;    // m, m2, rolling resistance coefficient
    float clutch_torque;            // N m the clutch can pass when fully engaged
    float length, width;            // m, body, for shadowing
    float grip;                     // tyre friction coefficient
    float driven_fraction;          // share of the car's weight on the driven wheels (1 for all-wheel drive)
    float wheel_inertia;            // kg m2, driven wheels and what turns with them
} ESCarSpec;
void es_set_car(ESEngine *e, const ESCarSpec *spec);

// Checks the network and allocates. Returns 0, or -1 with a message from es_error.
int es_finalize(ESEngine *e);
const char *es_error(ESEngine *e);

// ---------------------------------------------------------------- run time
typedef struct {
    float rpm;               // crank speed
    float crank_deg;         // 0..720, 0 = cylinder 1 at firing top dead centre
    float speed_mps;         // car speed
    float manifold_pa;       // absolute pressure after the throttle
    float boost_pa;          // gauge pressure the compressor delivers (0 without Forced induction)
    float turbo_rpm;         // turbocharger shaft, or supercharger rotor
    float surge;             // 0..1, how deep the compressor is in surge
    float torque_nm;         // crank torque averaged over the last engine cycle
    float power_w;
    float throttle_eff;      // throttle opening after idle control, 0..1
    float cpu_load;          // time spent in es_render over audio time rendered, 1 = no headroom
    float peak;              // output peak of the last block, 1 = full scale
    float exhaust_temp_k;
    int gear;                // 0 = neutral, 1.. = forward gears
    int running;             // engine turning above stall speed
    int fuel_cut;            // 1 while the rev limiter or overrun cut is active
    float cyl_pressure[ES_MAX_CYL];   // Pa, for drawing
} ESTelemetry;

// Fills `frames` stereo samples at the output rate. Real-time safe.
void es_render(ESEngine *e, float *left, float *right, int frames);
// Or: run the simulation on its own thread, keeping `ahead_frames` of sound ready, and collect it with es_read from
// the audio callback. es_read never waits; it returns how many frames were ready and fills the rest with silence.
void es_start(ESEngine *e, int ahead_frames);
void es_stop(ESEngine *e);
int es_read(ESEngine *e, float *left, float *right, int frames);

void es_set_throttle(ESEngine *e, float v);      // 0..1 pedal
void es_set_clutch(ESEngine *e, float v);        // 0 = engaged, 1 = pedal fully down
void es_set_brake(ESEngine *e, float v);         // 0..1
void es_set_gear(ESEngine *e, int gear);         // 0 = neutral
void es_set_ignition(ESEngine *e, int on);
void es_set_starter(ESEngine *e, int on);
// Idle speed to hold instead of the Engine definition's (a cold fast idle, or matching a recording). 0 = the definition's.
void es_set_idle_target(ESEngine *e, float rpm);
// Listening position in car coordinates, metres: x forward, y to the car's left, z up; origin on the road
// under the middle of the car. The listener faces the car.
void es_set_listener(ESEngine *e, float x, float y, float z);
// Linear gains per Sound source and overall. 1 = as simulated.
void es_set_mix(ESEngine *e, float exhaust, float intake, float mechanical, float master);
void es_set_flow_noise(ESEngine *e, int on);
// Share of cylinders whose spark is cut, 0..1, as a paddle-shift gearbox asks for during an upshift. The fuel still
// goes in, so the unburned charge can bang in the hot exhaust.
void es_set_spark_cut(ESEngine *e, float share);     // 0 = raw mode, no Flow noise
void es_set_road_reflection(ESEngine *e, int on);
// 0: two ears at the Listening position. 1: a phone or camera microphone there (no deep bass, automatic level, clipping).
void es_set_microphone(ESEngine *e, int mode);
void es_get_telemetry(ESEngine *e, ESTelemetry *out);

#ifdef __cplusplus
}
#endif
#endif
