// Engine sound simulation core. See include/enginecore.h for the interface.
//
// The Gas path is a set of nodes (places where gas collects: cylinders, the passages in the head, plenums,
// collectors, silencer chambers) joined by orifices (valves, throttles, restrictions) and pipes. A pipe is
// either in the Nonlinear section (finite volume, MUSCL-Hancock with an HLLC flux) or in the Linear section
// (two delay lines carrying travelling waves). Everything advances together at the Solver rate.
//
// Units are SI. State is 32-bit float. Nothing here allocates, locks or calls the system after es_finalize,
// except the clock used for the load figure.
#include "enginecore.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <dispatch/dispatch.h>
#include <unistd.h>

#define GAM 1.35f
#define GM1 0.35f
#define RG 287.0f
#define CP (GAM * RG / GM1)
#define CV (RG / GM1)
#define PATM 101325.0f
#define TATM 293.0f
#define RHO_ATM (PATM / (RG * TATM))
#define C_ATM 343.0f
#define LHV 44.0e6f
#define AFR_ST 14.7f          // air-fuel ratio by mass at which every bit of fuel meets just enough air
#define PI_F 3.14159265358979f

#define MAX_NODES 96
#define MAX_PIPES 64
#define MAX_ORIF 48
#define MAX_OUTLETS 8
#define MAX_SRC (MAX_OUTLETS + 2)
#define MAX_WORKERS 7
#define RING_N 16384                // frames held ready for the audio device when the simulation runs on its own thread
#define LIFT_N 2880                 // valve area table, quarter-degree steps over the 720 degree cycle
#define PSI_N 2048
#define PSI_LIN 0.97f               // above this pressure ratio the orifice law is made linear, so small differences do not chatter
#define RAD_N 4096                  // radiation delay line, samples at the output rate
#define DEC_TAPS 47
#define FRIC 0.005f                 // Fanning friction factor in pipes
#define R_END 1.504f                // open end: resistance in units of rho c ...
#define D_END 0.6133f               // ... in parallel with an end-correction mass of this many radii

typedef struct { uint32_t s; } Rng;
static inline float rng_uniform(Rng *r) { r->s ^= r->s << 13; r->s ^= r->s >> 17; r->s ^= r->s << 5; return (float)(r->s >> 8) * (1.0f / 8388608.0f) - 1.0f; }  // -1..1
static inline float rng_normal(Rng *r) { return (rng_uniform(r) + rng_uniform(r) + rng_uniform(r)) * 1.0f; }   // sd about 1
static float ignite_rate = 30;      // afterburn: chance per second of lighting at 1,250 K (ES_IGNITE overrides, development)
static int knock_off; static float knock_k = 3;       // the knock delay correlation scaled 3x: with it the S2000 (11:1, the most knock-prone design here) runs at full advance above 5,500 rpm and is knock-limited below, as such engines are
static inline float knock(Rng *r) { float k = 1 + 0.3f * rng_normal(r); return knock_off ? 1.0f : k > 0.2f ? k : 0.2f; }   // strength of one knock, about 1

// ---------------------------------------------------------------- nodes
typedef struct {
    float m, E, V, T, p, fresh;     // mass, internal energy, volume, temperature, pressure, share of unburned air
    float fuel;                     // share of unburned fuel (by mass)
    float dm, dE, dmf, dmu;         // what flowed in during this step: mass, energy, unburned air, unburned fuel
    float pstar, bnum, bden;        // pressure the pipe ends are settled against this step, and the sums that give it
    float Twall, wall_rate, burning_;
    int fixed;                      // the outside air
} Node;

static inline void node_set(Node *n, float p, float T, float V) { n->V = V; n->T = T; n->p = p; n->m = p * V / (RG * T); n->E = n->m * CV * T; n->fresh = 1; n->fuel = 0; }

// ---------------------------------------------------------------- pipes
typedef struct {
    int kind, from, to;             // node indices; `to` may be an outlet (to_outlet >= 0)
    int to_outlet;
    float len, dia, area, Twall, lining;
    int noise; Rng nrng; float nz, nfac;   // Flow noise group for gas entering this pipe, its generator and this step's factor
    float fresh, fuel;
    // Nonlinear section
    int n; float dx; float *r, *mo, *e, *wr, *wu, *wp, *wc, *lr, *lu, *lp, *rr, *ru, *rp, *fr, *fm, *fe;
    // Linear section
    int N, w; float *f, *b;         // delay lines: right-going and left-going
    float df, db, dft, dbt, Zt, lossg, lossgt, lossa, lpf, lpb, dcf, dcb;   // *t: targets set by the slow control, approached every step
    float Tm, Pm, U, urms, mdot_lp, Tin_l, Tin_r, Z, rho, c;
    // open end, when `to` is an outlet
    float uL, pprev, q_prev;
    float aL, aR, ZL, ZR, arrL, arrR;   // this step's end relations p = a + s Z u, gathered before the nodes are settled
    float accL[4], accR[4];             // mass, energy, unburned air and unburned fuel this pipe took from its two nodes this step (pipes may run on
                                        // different threads, so they do not touch the nodes themselves)
    float q_now, klin;                  // volume velocity at an open end; damping rate of a lined finite-volume pipe
    int exh; float burn_t; Rng arng; int nign;    // on the exhaust side; burning now (seconds left); its own chance of lighting
    double mout, mL, mR;
    float jhp, jlp, jrms;              // tailpipe jet noise: band filter states and the band's running power
    float *cf, *cu, *gf, *gu;           // Nonlinear section: unburned air and unburned fuel, cell by cell, and their face fluxes
    float inLf, inLu, inRf, inRu;       // make-up of gas entering at the left and right ends this sub-step
    float qw, wall_mc;                  // heat given to the wall since the last control step, J; the wall's heat capacity, J/K               // development: mass through the open end; mass taken in at the left end and given out at the right                        // development: mass that has left through this pipe's open end, kg (negative: drawn in)
} __attribute__((aligned(128))) Pipe;

typedef struct {
    int kind, a, b, noise; float area;
    float open;                     // 0..1, set by the controls each step
    Rng rng; float nz; float turb_dh;   // noise filter state
    float mdot;
} Orifice;

typedef struct { int source; float pos[3]; float sig; } Outlet;

// ---------------------------------------------------------------- radiation
typedef struct {
    int kind; float pos[3]; float sig;      // strength now, Pa at one metre
    float buf[RAD_N];
    float d[2][2], g[2][2];         // [ear][0 direct, 1 road image]: delay in samples and gain, smoothed
    float dt_[2][2], gt_[2][2];     // targets
    float sh[2], sht[2], lp[2], ilp[2]; // shadow amount per ear, its low-pass state, and the road image's low-pass
    float rad, axis[3];                 // open pipe: its radius and the way it points (sound beams along it at high frequency)
    float da[2], dlp[2];                // per ear: low-pass coefficient for being off the pipe's axis, and its state
    float hk[2], hlp[2];                // per ear: how much treble the head lets through from this direction, and its state
    float dec[DEC_TAPS]; int decw;  // decimator history
    float bay_lp;                   // extra low-pass for the Mechanical source
} Source;

typedef struct { float b0, a1, a2, z1, z2, gain[3]; } Mode;

typedef struct {
    float phase;                    // degrees after this cylinder's firing top dead centre, 0..720
    float cs, sn;                   // cos and sin of its firing offset
    float heat_factor, timing_off;  // fixed differences from the other cylinders
    float burn_pos, burn_len, qtot, xb_prev; int burning, armed, fuelled;
    float p_prev, fside_prev, ain_prev, aex_prev;
    float fu;                       // fuel this burn will use, kg (the air it uses is AFR_ST times that)
    float film, film_ecu, air_last; // fuel film on the port wall, the engine computer's estimate of it, and last cycle's air
    float vt_in, vt_ex;             // this cylinder's own valve timing error, crank degrees (manufacturing spread)
    float p_ivc, V_ivc, T_ivc;      // state when the intake valve closed: the motored pressure is reckoned from it (Woschni)
    int bank;
    float knock_int, kr; int knocked; // end-gas self-ignition integral this cycle; knock-control spark retard, degrees; knocked this cycle
    Rng rng;
} Cyl;

struct ESEngine {
    ESConfig cfg; ESEngineSpec spec; ESMechSpec mech; ESCarSpec car; ESTurboSpec turbo; int has_turbo, finalized; ESSuperchargerSpec sc; int has_sc;
    char err[160];
    float dt; int os;               // solver step, solver steps per output sample
    Node nodes[MAX_NODES]; int nnodes, nuser, amb, port_in0, port_ex0, cyl0;
    Pipe pipes[MAX_PIPES]; int npipes;
    Orifice orif[MAX_ORIF]; int norif, ovalve0;   // valve orifices start at ovalve0: intake then exhaust per cylinder
    Outlet outlets[MAX_OUTLETS]; int noutlets;
    Cyl cyl[ES_MAX_CYL];
    float lift_in[LIFT_N + 1], lift_ex[LIFT_N + 1], lift_in2[LIFT_N + 1], lift_ex2[LIFT_N + 1]; float cam_hi;   // second cam profile and how far it has taken over, 0..1
    float psi[PSI_N + 2];
    float gain_db[ES_NOISE_GROUPS], gain_lin[ES_NOISE_GROUPS], pipe_noise_k[ES_NOISE_GROUPS];
    // crank and drivetrain
    float theta, omega, vd, apiston, crank_r, m_rec, vspeed, wheel_w, clutch_torque_now;
    float gb_w, shaft_phi;          // gearbox output speed (at the wheels' side of the final drive), and the drive shafts' twist
    float thr_idle, idle_int, thr_area_frac, rpm_prev, drpm_lp; volatile float idle_target; int fuel_cut;
    float pop_timer, pop_total, thr_was; int pop_burst, lim_on; Rng krng;
    float closed_t, decel_retard, idle_air; int overrun_cut, running;          // overrun: how long the pedal has been up, the spark taken back meanwhile
    float lam_trim[2], lam_hist[2][64]; int lam_w[2]; float lam_dir[2]; int nbanks;   // closed-loop fuel trim, one loop per bank
    float noise_scale;              // all flow and jet noise (2, fitted to a real Aventador SV; ES_NOISE overrides, development)
    volatile float c_spark_cut; unsigned char exh_node[MAX_NODES]; Rng prng;
    int dbg_off, dbg_trace, backstops; float dyno_rpm; double m_thr, m_ivalve, m_evalve; long dbg_dump; float dbg_rms[16], dbg_orms[16], dbg_pm[MAX_NODES], dbg_pv[MAX_NODES];                    // development: ES_OFF=bits turns new effects off (1 afterburn, 2 film, 4 trim, 8 knock spread, 16 quench, 32 overrun spark, 64 mixture on the burn)
    float turbo_w, wg_open, bov_open, turbo_phase;
    float comp_md, comp_nz, surge_lp; Rng srng;      // compressor with inertia: its mass flow, stall noise, how deep in surge
    float sc_phase, sc_torque, sc_dp, byp_open;      // supercharger: rotor angle, load on the crank, pressure it works against, bypass
    // mechanical
    Mode modes[ES_MAX_MODES]; Mode kmode; float kexc; float mexc[3]; Rng mrng; float fan_phase, fan_lp, start_phase;
    int tyre_src; float tyre_bp[2]; Rng trng;
    float gw_ph[2], aero_bp[2];     // gear mesh phases (input gear, final-drive pinion); aerodynamic noise filter state
    float ap1[128], ap2[512], ap3[1024], comb[2048]; int apw;   // the structure and the engine bay smear each knock into a short tail
    // radiation
    Source src[MAX_SRC]; int nsrc, radw; float dech[DEC_TAPS];
    float lim_env, lim_gain; float ear[2][3]; float lis[3]; volatile int lis_version; int lis_seen;
    // controls
    volatile float c_thr, c_clutch, c_brake, c_mix[4]; volatile int c_gear, c_ign, c_start, c_noise, c_road, c_mic;
    float mic_hp[4], mic_env, mic_gain, mic_lp;
    float s_thr, s_mix[4];
    // telemetry
    ESTelemetry tel; float torque_acc, torque_avg; int torque_n; float load_lp, peak;
    int step_count; mach_timebase_info_data_t tb;
    // threads: pipes are shared out between this thread and the workers every step
    struct Worker { struct ESEngine *e; pthread_t th; int n, pipes[MAX_PIPES]; dispatch_semaphore_t wake; uint64_t busy; unsigned start_epoch; char pad[64]; } workers[MAX_WORKERS];
    int prof; uint64_t prof_mine, prof_wait;
    int nworkers, nmine, mine[MAX_PIPES];
    _Atomic unsigned epoch; _Atomic int done, active, quit;
    // the simulation on its own thread, feeding a ring the audio device reads from
    pthread_t gen; _Atomic int gen_run; float *ring_l, *ring_r; _Atomic unsigned ring_w, ring_r_; int gen_target, underruns;
};

// ================================================================ building
ESEngine *es_create(const ESConfig *cfg) {
    ESEngine *e = calloc(1, sizeof *e); if (!e) return NULL;
    e->cfg = *cfg;
    if (e->cfg.output_rate <= 0) e->cfg.output_rate = 48000;
    if (e->cfg.solver_rate <= 0) e->cfg.solver_rate = 96000;
    e->os = (int)(e->cfg.solver_rate / e->cfg.output_rate + 0.5f); if (e->os < 1) e->os = 1;
    e->cfg.solver_rate = e->cfg.output_rate * e->os; e->dt = 1.0f / e->cfg.solver_rate;
    for (int i = 0; i < 4; i++) e->c_mix[i] = e->s_mix[i] = 1;
    e->c_noise = 1; e->c_road = 1; e->c_clutch = 0; e->idle_air = 0.002f;
    e->lis[0] = -5; e->lis[1] = 1; e->lis[2] = 1.6f; e->lis_version = 1;
    mach_timebase_info(&e->tb); e->prof = getenv("ES_PROFILE") != NULL;
    return e;
}

static void free_pipe(Pipe *P) { free(P->r); free(P->mo); free(P->e); free(P->wr); free(P->wu); free(P->wp); free(P->wc); free(P->lr); free(P->lu); free(P->lp);
    free(P->rr); free(P->ru); free(P->rp); free(P->fr); free(P->fm); free(P->fe); free(P->f); free(P->b); free(P->cf); free(P->cu); free(P->gf); free(P->gu); }
void es_stop(ESEngine *e);
void es_destroy(ESEngine *e) {
    if (!e) return;
    es_stop(e);
    if (e->prof) { double k = (double)e->tb.numer / e->tb.denom * 1e-9; fprintf(stderr, "profile: main's pipes %.2f s, main waiting %.2f s", e->prof_mine * k, e->prof_wait * k);
        for (int w = 0; w < e->nworkers; w++) fprintf(stderr, ", worker %d busy %.2f s (%d pipes)", w, e->workers[w].busy * k, e->workers[w].n); fprintf(stderr, "\n"); }
    atomic_store(&e->quit, 1);
    for (int w = 0; w < e->nworkers; w++) { dispatch_semaphore_signal(e->workers[w].wake); pthread_join(e->workers[w].th, NULL); }
    for (int i = 0; i < e->npipes; i++) free_pipe(&e->pipes[i]);
    free(e->ring_l); free(e->ring_r); free(e);
}
const char *es_error(ESEngine *e) { return e->err; }
void es_set_engine(ESEngine *e, const ESEngineSpec *s) { e->spec = *s; }
void es_set_mechanical(ESEngine *e, const ESMechSpec *s) { e->mech = *s; }
void es_set_car(ESEngine *e, const ESCarSpec *s) { e->car = *s; }
void es_set_turbo(ESEngine *e, const ESTurboSpec *s) { e->turbo = *s; e->has_turbo = 1; }
void es_set_supercharger(ESEngine *e, const ESSuperchargerSpec *s) { e->sc = *s; e->has_sc = 1; }
void es_set_pipe_lining(ESEngine *e, int pipe, float amount) { if (pipe >= 0 && pipe < e->npipes) e->pipes[pipe].lining = amount < 0 ? 0 : amount > 0.6f ? 0.6f : amount; }
void es_set_pipe_noise(ESEngine *e, int pipe, int group) { if (pipe >= 0 && pipe < e->npipes && group < ES_NOISE_GROUPS) e->pipes[pipe].noise = group; }
void es_set_source_gain_db(ESEngine *e, int g, float db) { if (g >= 0 && g < ES_NOISE_GROUPS) { if (db > 10) db = 10; if (db < -10) db = -10; e->gain_db[g] = db; } }

int es_add_volume(ESEngine *e, float V, float Tw, float rate) {
    if (e->nuser >= 48) return -2;
    Node *n = &e->nodes[e->nuser]; memset(n, 0, sizeof *n); node_set(n, PATM, TATM, V > 2e-5f ? V : 2e-5f); n->Twall = Tw; n->wall_rate = rate;
    return e->nuser++;
}
int es_add_outlet(ESEngine *e, int source, float x, float y, float z) {
    if (e->noutlets >= MAX_OUTLETS) return -2;
    Outlet *o = &e->outlets[e->noutlets]; o->source = source; o->pos[0] = x; o->pos[1] = y; o->pos[2] = z; o->sig = 0;
    return 3000 + e->noutlets++;
}
int es_add_pipe(ESEngine *e, int kind, int from, int to, float len, float dia, float Tw) {
    if (e->npipes >= MAX_PIPES) return -2;
    Pipe *P = &e->pipes[e->npipes]; memset(P, 0, sizeof *P);
    P->kind = kind; P->from = from; P->to = to; P->len = len; P->dia = dia; P->area = PI_F * dia * dia / 4; P->Twall = Tw; P->to_outlet = -1; P->noise = ES_NOISE_NONE;
    return e->npipes++;
}
int es_add_orifice(ESEngine *e, int kind, int a, int b, float area, int noise) {
    if (e->norif >= MAX_ORIF - 2 * ES_MAX_CYL) return -2;
    Orifice *o = &e->orif[e->norif]; memset(o, 0, sizeof *o); o->kind = kind; o->a = a; o->b = b; o->area = area; o->noise = noise; o->open = kind == ES_ORIFICE_FIXED ? 1 : 0;
    return e->norif++;
}

static int resolve(ESEngine *e, int id) {      // public node id -> index into nodes[]
    if (id == ES_AMBIENT) return e->amb;
    if (id >= 3000) return -3000 - (id - 3000);                         // outlet, encoded negative
    if (id >= 2000) return id - 2000 < e->spec.cylinders ? e->port_ex0 + id - 2000 : -1;
    if (id >= 1000) return id - 1000 < e->spec.cylinders ? e->port_in0 + id - 1000 : -1;
    return id >= 0 && id < e->nuser ? id : -1;
}

// arrays start on their own cache line, so two threads never write to the same line
static float *arf(int n) { void *p = NULL; size_t bytes = (((size_t)n + 16) * sizeof(float) + 127) & ~(size_t)127; if (posix_memalign(&p, 128, bytes)) return NULL; memset(p, 0, bytes); return (float *)p; }

// Discharge coefficient of a poppet valve against lift over valve diameter, on the curtain area pi d L: from Honda's measured
// effective area of the F20C intake valves (SAE 1999-01-0347, Fig. 16), which is typical of four-valve heads. It is high at
// small lift and falls as the flow separates from the seat; the effective area tops out near two thirds of the seat area.
static float valve_cd(float ld) {
    static const float x[8] = {0.0f, 0.056f, 0.111f, 0.167f, 0.222f, 0.278f, 0.333f, 0.40f}, y[8] = {0.72f, 0.71f, 0.69f, 0.65f, 0.61f, 0.56f, 0.50f, 0.44f};
    if (ld <= 0) return y[0]; if (ld >= x[7]) return y[7];
    int i = 0; while (ld > x[i + 1]) i++; return y[i] + (y[i + 1] - y[i]) * (ld - x[i]) / (x[i + 1] - x[i]);
}
static void lift_table(float *tab, float open_deg, float close_deg, float dia, float lift, int count) {
    // effective flow area against cylinder phase. The cam opens and closes gently, so the period is stretched
    // a little beyond the quoted timing, which is given at a checking clearance.
    float o = open_deg - 12, c = close_deg + 12, amax = 0.68f * PI_F * dia * dia / 4;
    for (int i = 0; i <= LIFT_N; i++) {
        float d = i * 720.0f / LIFT_N, x = -1;
        for (int k = -1; k <= 1; k++) { float dd = d + 720.0f * k; if (dd > o && dd < c) x = (dd - o) / (c - o); }
        float a = 0;
        if (x >= 0) { float sx = sinf(PI_F * x), L = lift * sx * sx; a = valve_cd(L / dia) * PI_F * dia * L; if (a > amax) a = amax; }
        tab[i] = a * count;
    }
}

static void *worker_main(void *arg);
int es_finalize(ESEngine *e) {
    ESEngineSpec *s = &e->spec;
    if (s->cylinders < 1 || s->cylinders > ES_MAX_CYL) { snprintf(e->err, sizeof e->err, "cylinder count out of range"); return -1; }
    int nc = s->cylinders;
    // node layout: user volumes, ambient, intake passages, exhaust passages, cylinders
    e->amb = e->nuser; e->port_in0 = e->amb + 1; e->port_ex0 = e->port_in0 + nc; e->cyl0 = e->port_ex0 + nc; e->nnodes = e->cyl0 + nc;
    if (e->nnodes > MAX_NODES) { snprintf(e->err, sizeof e->err, "too many nodes"); return -1; }
    Node *amb = &e->nodes[e->amb]; memset(amb, 0, sizeof *amb); node_set(amb, PATM, TATM, 1.0f); amb->fixed = 1;
    e->apiston = PI_F * s->bore * s->bore / 4; e->crank_r = s->stroke / 2; e->vd = e->apiston * s->stroke;
    e->m_rec = 0.55f * powf(s->bore / 0.086f, 3.0f);
    float vc = e->vd / (s->compression - 1);
    Rng seedr = { e->cfg.seed * 2654435761u + 12345u }; if (!seedr.s) seedr.s = 1;
    for (int c = 0; c < nc; c++) {
        Node *pi = &e->nodes[e->port_in0 + c], *pe = &e->nodes[e->port_ex0 + c], *cy = &e->nodes[e->cyl0 + c];
        memset(pi, 0, sizeof *pi); memset(pe, 0, sizeof *pe); memset(cy, 0, sizeof *cy);
        node_set(pi, PATM, TATM, s->port_in_volume > 2.5e-5f ? s->port_in_volume : 2.5e-5f); pi->Twall = 330; pi->wall_rate = 3;
        node_set(pe, PATM, TATM, s->port_ex_volume > 2.5e-5f ? s->port_ex_volume : 2.5e-5f); pe->Twall = 600; pe->wall_rate = 6;
        node_set(cy, PATM, TATM, vc + e->vd * 0.5f); cy->Twall = s->wall_temp; cy->wall_rate = 0;
        Cyl *C = &e->cyl[c]; memset(C, 0, sizeof *C);
        float off = s->firing_deg[c] * PI_F / 180.0f; C->cs = cosf(off); C->sn = sinf(off);
        C->phase = fmodf(720.0f - s->firing_deg[c] + 720.0f, 720.0f);
        C->rng.s = seedr.s ^ (0x9E3779B9u * (uint32_t)(c + 1)); if (!C->rng.s) C->rng.s = 7;
        C->heat_factor = 1 + s->cyl_spread * rng_normal(&seedr); C->timing_off = 2.0f * s->cyl_spread / 0.03f * rng_normal(&seedr);
        C->p_prev = PATM;
        C->vt_in = 0.8f * rng_normal(&seedr); C->vt_ex = 0.8f * rng_normal(&seedr);   // about a degree, as cam and lash tolerances give
        C->bank = s->bank[c] ? 1 : 0; if (C->bank) e->nbanks = 2;
    }
    // The two banks of a vee engine are two engines in part: their own cams and phasers (timing apart by a degree or so),
    // their own catalyst and sensor, slightly different breathing. A fixed difference between them, as a real car has.
    if (e->nbanks == 2) { float vi = 0.9f * rng_normal(&seedr), ve = 0.9f * rng_normal(&seedr), hb = 0.012f * rng_normal(&seedr);
        for (int c = 0; c < nc; c++) { Cyl *C = &e->cyl[c]; float sg = C->bank ? 1.0f : -1.0f; C->vt_in += sg * vi; C->vt_ex += sg * ve; C->heat_factor *= 1 + sg * hb; } }
    else e->nbanks = 1;
    lift_table(e->lift_in, 360 - s->in_open_btdc, 540 + s->in_close_abdc, s->in_dia, s->in_lift, s->in_count);
    lift_table(e->lift_ex, 180 - s->ex_open_bbdc, 360 + s->ex_close_atdc, s->ex_dia, s->ex_lift, s->ex_count);
    if (s->cam_switch_rpm > 0) {
        lift_table(e->lift_in2, 360 - s->in_open_btdc_hi, 540 + s->in_close_abdc_hi, s->in_dia, s->in_lift_hi, s->in_count);
        lift_table(e->lift_ex2, 180 - s->ex_open_bbdc_hi, 360 + s->ex_close_atdc_hi, s->ex_dia, s->ex_lift_hi, s->ex_count);
    }
    // orifice law against pressure ratio
    for (int i = 0; i <= PSI_N + 1; i++) {
        float pr = (float)i / PSI_N, crit = powf(2 / (GAM + 1), GAM / GM1); if (pr > 1) pr = 1; if (pr < crit) pr = crit;
        float v = 2 * GAM / GM1 * (powf(pr, 2 / GAM) - powf(pr, (GAM + 1) / GAM)); e->psi[i] = v > 0 ? sqrtf(v) : 0;
    }
    { int il = (int)(PSI_LIN * PSI_N); float at = e->psi[il]; for (int i = il; i <= PSI_N + 1; i++) { float pr = (float)i / PSI_N; if (pr > 1) pr = 1; e->psi[i] = at * (1 - pr) / (1 - PSI_LIN); } }
    // user orifices: resolve ends
    for (int i = 0; i < e->norif; i++) { Orifice *o = &e->orif[i]; o->a = resolve(e, o->a); o->b = resolve(e, o->b);
        if (o->a < 0 || o->b < 0) { snprintf(e->err, sizeof e->err, "orifice %d joins an unknown node", i); return -1; }
        o->rng.s = seedr.s ^ (0x85EBCA6Bu * (uint32_t)(i + 3)); if (!o->rng.s) o->rng.s = 3; }
    if (e->has_turbo) { e->turbo.turbine_from = resolve(e, e->turbo.turbine_from); e->turbo.turbine_to = resolve(e, e->turbo.turbine_to);
        e->turbo.comp_from = resolve(e, e->turbo.comp_from); e->turbo.comp_to = resolve(e, e->turbo.comp_to);
        if (e->turbo.turbine_from < 0 || e->turbo.turbine_to < 0 || e->turbo.comp_from < 0 || e->turbo.comp_to < 0) { snprintf(e->err, sizeof e->err, "turbo joins an unknown node"); return -1; }
        if (e->turbo.surge_flow <= 0) e->turbo.surge_flow = 0.06f; if (e->turbo.choke_ratio <= 1.2f) e->turbo.choke_ratio = 3.2f; if (e->turbo.work_coef <= 0) e->turbo.work_coef = 0.5f;
        e->srng.s = seedr.s ^ 0x3C6EF372u; if (!e->srng.s) e->srng.s = 41; }
    if (e->has_sc) { e->sc.from = resolve(e, e->sc.from); e->sc.to = resolve(e, e->sc.to);
        if (e->sc.from < 0 || e->sc.to < 0) { snprintf(e->err, sizeof e->err, "supercharger joins an unknown node"); return -1; }
        if (e->sc.lobes < 2) e->sc.lobes = 3; if (e->sc.efficiency <= 0.1f) e->sc.efficiency = 0.65f; e->byp_open = 1; }
    // valve orifices: intake passage -> cylinder, cylinder -> exhaust passage
    e->ovalve0 = e->norif;
    for (int c = 0; c < nc; c++) {
        Orifice *o = &e->orif[e->norif++]; memset(o, 0, sizeof *o); o->a = e->port_in0 + c; o->b = e->cyl0 + c; o->noise = ES_NOISE_NONE; o->rng.s = 11 + c;
        o = &e->orif[e->norif++]; memset(o, 0, sizeof *o); o->a = e->cyl0 + c; o->b = e->port_ex0 + c; o->noise = ES_NOISE_EXHAUST_VALVES;
        o->rng.s = seedr.s ^ (0xC2B2AE35u * (uint32_t)(c + 5)); if (!o->rng.s) o->rng.s = 5;
    }
    // pipes
    for (int i = 0; i < e->npipes; i++) {
        Pipe *P = &e->pipes[i]; int a = resolve(e, P->from), b = resolve(e, P->to);
        if (a <= -3000) { snprintf(e->err, sizeof e->err, "pipe %d: an outlet must be the pipe's far end", i); return -1; }
        if (b <= -3000) { P->to_outlet = -3000 - b; b = e->amb; }
        if (a < 0 || b < 0) { snprintf(e->err, sizeof e->err, "pipe %d joins an unknown node", i); return -1; }
        P->from = a; P->to = b; P->fresh = 1; P->nfac = 1; P->nrng.s = seedr.s ^ (0x27D4EB2Fu * (uint32_t)(i + 7)); if (!P->nrng.s) P->nrng.s = 17; P->Tm = TATM; P->Pm = PATM; P->c = sqrtf(GAM * RG * TATM); P->rho = PATM / (RG * TATM); P->Z = P->rho * P->c;
        P->Tin_l = P->Tin_r = TATM;
        if (P->kind == ES_PIPE_NONLINEAR) {
            float dxmin = 1150.0f * e->dt / 0.9f * (e->cfg.cell_scale > 0 ? e->cfg.cell_scale : 1.0f);   // faster moments, and finer cells, are sub-stepped
            if (P->lining > 0) P->klin = -2 * 500.0f * logf(1 - P->lining) / P->len;       // a lined pipe damps what oscillates in it
            int n = (int)(P->len / dxmin); if (n < 4) n = 4; P->n = n; P->dx = P->len / n;
            int nt = n + 4;
            P->r = arf(nt); P->mo = arf(nt); P->e = arf(nt); P->wr = arf(nt); P->wu = arf(nt); P->wp = arf(nt); P->wc = arf(nt);
            P->lr = arf(nt); P->lu = arf(nt); P->lp = arf(nt); P->rr = arf(nt); P->ru = arf(nt); P->rp = arf(nt);
            P->fr = arf(nt + 1); P->fm = arf(nt + 1); P->fe = arf(nt + 1);
            P->cf = arf(nt); P->cu = arf(nt); P->gf = arf(nt + 1); P->gu = arf(nt + 1); for (int k = 0; k < nt; k++) P->cf[k] = 1;
            P->wall_mc = 7900.0f * PI_F * P->dia * 0.0015f * P->len * 500.0f;     // a 1.5 mm steel wall
            for (int k = 0; k < nt; k++) { P->r[k] = PATM / (RG * TATM); P->mo[k] = 0; P->e[k] = PATM / GM1; }
        } else {
            int N = 64; while (N < (int)(P->len / 300.0f * e->cfg.solver_rate) + 16) N <<= 1;
            P->N = N; P->f = arf(N); P->b = arf(N); P->df = P->db = P->dft = P->dbt = P->len / P->c * e->cfg.solver_rate; P->lossg = P->lossgt = 1; P->lossa = 0; P->Zt = P->Z;
            if (P->df < 3.0f) { snprintf(e->err, sizeof e->err, "pipe %d is too short for a linear pipe at this Solver rate", i); return -1; }
        }
    }
    // mechanical modes, as two-pole resonators at the output rate
    for (int k = 0; k < e->mech.modes && k < ES_MAX_MODES; k++) {
        float f = e->mech.mode_hz[k], q = e->mech.mode_q[k] > 1 ? e->mech.mode_q[k] : 10, w = 2 * PI_F * f / e->cfg.output_rate;
        float r = expf(-w / (2 * q)); Mode *M = &e->modes[k]; M->a1 = -2 * r * cosf(w); M->a2 = r * r; M->b0 = sinf(w) * e->mech.mode_gain[k];     // a knock of size 1 rings with amplitude mode_gain
        Rng mr = { seedr.s ^ (uint32_t)(977 * (k + 1)) }; if (!mr.s) mr.s = 9;
        for (int j = 0; j < 3; j++) M->gain[j] = 0.6f + 0.4f * rng_uniform(&mr);     // each kind of knock excites the modes a little differently
    }
    { float c = sqrtf(1.27f * RG * 2300.0f), f = 1.841f * c / (PI_F * s->bore), w = 2 * PI_F * f / e->cfg.output_rate, r = expf(-w / (2 * 40.0f));
      if (f < 0.45f * e->cfg.output_rate) { e->kmode.a1 = -2 * r * cosf(w); e->kmode.a2 = r * r; e->kmode.b0 = sinf(w); } }   // knock: the chamber rings near 6 kHz
    e->mrng.s = seedr.s ^ 0xABCDEFu; if (!e->mrng.s) e->mrng.s = 13;
    e->krng.s = seedr.s ^ 0x5EED5u; if (!e->krng.s) e->krng.s = 29;
    // sound sources: one per outlet, then the Mechanical source
    e->nsrc = 0; e->tyre_src = -1;
    for (int i = 0; i < e->noutlets; i++) { Source *S = &e->src[e->nsrc++]; memset(S, 0, sizeof *S); S->kind = e->outlets[i].source; memcpy(S->pos, e->outlets[i].pos, sizeof S->pos);
        for (int k = 0; k < e->npipes; k++) if (e->pipes[k].to_outlet == i) S->rad = 0.5f * e->pipes[k].dia;
        S->axis[0] = S->kind == ES_SRC_EXHAUST ? -1.0f : 0.0f; }          // tailpipes point backwards; air inlets are treated as pointing nowhere in particular
    { Source *S = &e->src[e->nsrc++]; memset(S, 0, sizeof *S); S->kind = ES_SRC_MECHANICAL; S->pos[0] = e->mech.x; S->pos[1] = e->mech.y; S->pos[2] = e->mech.z; }
    { e->tyre_src = e->nsrc; Source *S = &e->src[e->nsrc++]; memset(S, 0, sizeof *S); S->kind = ES_SRC_MECHANICAL; S->pos[2] = 0.05f; e->trng.s = seedr.s ^ 0x51ED27u; if (!e->trng.s) e->trng.s = 21; }   // tyres on the road
    // half-band decimator for the Solver rate -> output rate step
    for (int k = 0; k < DEC_TAPS; k++) {
        int n = k - DEC_TAPS / 2; float x = (float)n, h = n == 0 ? 0.5f : sinf(PI_F * x / 2) / (PI_F * x);
        float t = 2.0f * k / (DEC_TAPS - 1) - 1, wv = 0.42f + 0.5f * cosf(PI_F * t) + 0.08f * cosf(2 * PI_F * t);   // Blackman
        e->dech[k] = h * wv;
    }
    for (int g = 0; g < ES_NOISE_GROUPS; g++) e->gain_lin[g] = powf(10.0f, e->gain_db[g] / 20.0f);
    // share of a pipe's entry loss that fluctuates, per source group, before its Source gain
    { static const float k[ES_NOISE_GROUPS] = {0.09f, 0.09f, 0.09f, 0.09f, 0.09f}; memcpy(e->pipe_noise_k, k, sizeof k); }
    e->noise_scale = getenv("ES_NOISE") ? atof(getenv("ES_NOISE")) : 2.0f;
    e->thr_idle = 0.012f; e->idle_int = 0.012f; e->omega = 0; e->theta = 0; e->lim_gain = 1; e->mic_gain = 1;
    // which nodes lie on the exhaust side (for afterburning): spread from the exhaust passages through pipes and fixed orifices
    for (int c = 0; c < nc; c++) e->exh_node[e->port_ex0 + c] = 1;
    for (int pass = 0; pass < 12; pass++) {
        for (int i = 0; i < e->npipes; i++) { Pipe *P = &e->pipes[i]; if (e->exh_node[P->from] || (P->to_outlet < 0 && e->exh_node[P->to])) { e->exh_node[P->from] = 1; if (P->to_outlet < 0) e->exh_node[P->to] = 1; } }
        for (int i = 0; i < e->ovalve0; i++) { Orifice *o = &e->orif[i]; if ((o->kind == ES_ORIFICE_FIXED || o->kind == ES_ORIFICE_WASTEGATE) && (e->exh_node[o->a] || e->exh_node[o->b])) e->exh_node[o->a] = e->exh_node[o->b] = 1; }
    }
    e->exh_node[e->amb] = 0;
    for (int i = 0; i < e->npipes; i++) { Pipe *P = &e->pipes[i]; P->exh = e->exh_node[P->from] && (P->to_outlet >= 0 || e->exh_node[P->to]);
        P->arng.s = seedr.s ^ (0x165667B1u * (uint32_t)(i + 11)); if (!P->arng.s) P->arng.s = 41; } e->prng.s = seedr.s ^ 0x7F4A7C15u; if (!e->prng.s) e->prng.s = 33;
    // share the pipes out: heaviest first, each to whichever thread has least so far
    int nth = e->cfg.threads; if (nth < 1) nth = 1; if (nth > MAX_WORKERS + 1) nth = MAX_WORKERS + 1;
    e->nworkers = nth - 1; e->nmine = 0;
    { float load[MAX_WORKERS + 1] = {0}; int order[MAX_PIPES]; float cost[MAX_PIPES], total = 0;
      for (int i = 0; i < e->npipes; i++) { order[i] = i; cost[i] = e->pipes[i].kind == ES_PIPE_NONLINEAR ? e->pipes[i].n * (13.3f / (e->pipes[i].dx * 1000.0f) + 0.5f) : 6.0f; total += cost[i]; }
      load[0] = nth > 1 ? 0.12f * total / nth : 0;                  // this thread also does the cylinders, valves and nodes
      for (int i = 0; i < e->npipes; i++) for (int j = i + 1; j < e->npipes; j++) if (cost[order[j]] > cost[order[i]]) { int t = order[i]; order[i] = order[j]; order[j] = t; }
      for (int w = 0; w < e->nworkers; w++) { e->workers[w].e = e; e->workers[w].n = 0; }
      for (int i = 0; i < e->npipes; i++) {
          int best = 0; for (int t = 1; t < nth; t++) if (load[t] < load[best]) best = t;
          load[best] += cost[order[i]];
          if (best == 0) e->mine[e->nmine++] = order[i]; else { struct Worker *w = &e->workers[best - 1]; w->pipes[w->n++] = order[i]; }
      } }
    for (int w = 0; w < e->nworkers; w++) { e->workers[w].wake = dispatch_semaphore_create(0); e->workers[w].start_epoch = atomic_load(&e->epoch); pthread_create(&e->workers[w].th, NULL, worker_main, &e->workers[w]); }
    e->dbg_off = getenv("ES_OFF") ? atoi(getenv("ES_OFF")) : 0; knock_off = e->dbg_off & 8; if (getenv("ES_KNOCK_K")) knock_k = atof(getenv("ES_KNOCK_K")); if (getenv("ES_IGNITE")) ignite_rate = atof(getenv("ES_IGNITE")); e->dbg_trace = getenv("ES_TRACE") != NULL; e->dbg_dump = getenv("ES_DUMP") ? (long)(atof(getenv("ES_DUMP")) * e->cfg.solver_rate) : 0;
    e->finalized = 1; e->err[0] = 0;
    return 0;
}

// ================================================================ pieces of one step
// Mass flow from the node at higher pressure to the other, with an optional pressure fluctuation (Flow noise).
static inline float orifice_mdot(const ESEngine *e, float Aeff, float pu, float Tu, float pd) {
    float pr = pd / pu; if (pr >= 1) return 0;
    float x = pr * PSI_N; int i = (int)x; float fr = x - i;
    return Aeff * pu * (e->psi[i] + fr * (e->psi[i + 1] - e->psi[i])) / sqrtf(RG * Tu);
}

static inline void node_flow(Node *from, Node *to, float mdot, float h, float dt) {   // h: enthalpy per kg carried
    float dm = mdot * dt, dE = dm * h, df = dm * from->fresh, du = dm * from->fuel;
    from->dm -= dm; from->dE -= dE; from->dmf -= df; from->dmu -= du;
    to->dm += dm; to->dE += dE; to->dmf += df; to->dmu += du;
}

// One orifice for one step. Returns the mass flow from a to b.
static float orifice_step(ESEngine *e, Orifice *o, float Aeff, float noise_k) {
    Node *a = &e->nodes[o->a], *b = &e->nodes[o->b];
    float pa = a->p, pb = b->p;
    if (noise_k > 0 && o->noise >= 0) {
        // Flow noise: the pressure difference driving the flow fluctuates by a share of itself. The share's spectrum is
        // flat up to a corner set by jet speed over opening size and falls above it.
        float dp = fabsf(pa - pb), rho = (pa > pb ? pa / (RG * a->T) : pb / (RG * b->T));
        float uj = sqrtf(2 * dp / rho); if (uj > 600) uj = 600;
        float d = sqrtf(Aeff * 1.2732f) + 1e-4f, fc = 0.5f * uj / d; if (fc < 300) fc = 300; if (fc > 20000) fc = 20000;
        float x = 2 * PI_F * fc * e->dt, al = x / (1 + x);
        o->nz += al * (rng_normal(&o->rng) - o->nz);
        float n = o->nz * sqrtf((2 - al) / al);                     // back to unit strength whatever the corner
        // turbulence in a duct radiates as about the sixth power of flow speed: the share of the pressure drop that
        // fluctuates grows with the jet speed (against 250 m/s), on top of the drop itself growing as its square
        float vs = uj / 250.0f; if (vs < 0.2f) vs = 0.2f; if (vs > 2.0f) vs = 2.0f;
        float fl = noise_k * e->gain_lin[o->noise] * n * vs * e->noise_scale; if (fl > 0.5f) fl = 0.5f; if (fl < -0.5f) fl = -0.5f;
        if (pa > pb) pa += fl * dp; else pb += fl * dp;
    }
    float mdot;
    if (pa >= pb) { mdot = orifice_mdot(e, Aeff, pa, a->T, pb); node_flow(a, b, mdot, CP * a->T - o->turb_dh, e->dt); }
    else { mdot = -orifice_mdot(e, Aeff, pb, b->T, pa); node_flow(b, a, -mdot, CP * b->T, e->dt); }
    o->mdot = mdot; return mdot;
}

// A pipe end meets a node. The pipe offers p = a + s Z u at its end face (u along the pipe's axis; s = +1 at the
// pipe's left end, -1 at its right end). Gas leaving the pipe meets the node's pressure; gas entering it has been
// accelerated from rest in the node. Returns u and the face pressure.
static inline void end_solve(float a, float Z, float s, float pn, float rhon, float cn, float nfac, float *u, float *p) {
    float D = pn - a;                         // > 0: the node pushes gas into the pipe
    if (D > 0) {
        rhon *= nfac;                         // Flow noise: the entry loss fluctuates
        float v = (-Z + sqrtf(Z * Z + 2 * rhon * D)) / rhon;       // into the pipe, with the Bernoulli loss
        if (v > 0.9f * cn) v = 0.9f * cn;
        *u = s * v; *p = a + Z * v;
    } else { *u = s * D / Z; *p = pn; }
}

// A pipe's make-up (unburned air, unburned fuel) is one value for the whole pipe, as if it were well mixed. Gas coming in
// changes it by the share of the pipe's contents it brings, so that what goes in is what can come out.
static inline float mixk(float dm_in, float m_pipe) { float k = dm_in / (m_pipe + 1e-12f); return k < 0 ? 0 : k > 1 ? 1 : k; }

static inline float dl_read(const float *buf, int N, int w, float delay) {      // 4-point Lagrange
    float pos = (float)w - delay; int i0 = (int)floorf(pos); float f = pos - i0; int mask = N - 1;
    float a = buf[(i0 - 1) & mask], b = buf[i0 & mask], c = buf[(i0 + 1) & mask], d = buf[(i0 + 2) & mask];
    return b + 0.5f * f * (c - a + f * (2 * a - 5 * b + 4 * c - d + f * (3 * (b - c) + d - a)));
}

static inline float vanleer(float a, float b) { float ab = a * b; return ab > 0 ? 2 * ab / (a + b) : 0; }

// HLLC flux. The wave-speed bounds use the sound speeds of the two cells, passed in, which saves two square roots per face.
static inline void hllc(float rL, float uL, float pL, float cL, float rR, float uR, float pR, float cR, float *f1, float *f2, float *f3) {
    float eL = pL / GM1 + 0.5f * rL * uL * uL, eR = pR / GM1 + 0.5f * rR * uR * uR;
    float sL = uL - cL < uR - cR ? uL - cL : uR - cR, sR = uL + cL > uR + cR ? uL + cL : uR + cR;
    float sM = (pR - pL + rL * uL * (sL - uL) - rR * uR * (sR - uR)) / (rL * (sL - uL) - rR * (sR - uR));
    if (sL >= 0) { *f1 = rL * uL; *f2 = rL * uL * uL + pL; *f3 = uL * (eL + pL); return; }
    if (sR <= 0) { *f1 = rR * uR; *f2 = rR * uR * uR + pR; *f3 = uR * (eR + pR); return; }
    if (sM >= 0) { float k = rL * (sL - uL) / (sL - sM), es = k * (eL / rL + (sM - uL) * (sM + pL / (rL * (sL - uL))));
        *f1 = rL * uL + sL * (k - rL); *f2 = rL * uL * uL + pL + sL * (k * sM - rL * uL); *f3 = uL * (eL + pL) + sL * (es - eL); }
    else { float k = rR * (sR - uR) / (sR - sM), es = k * (eR / rR + (sM - uR) * (sM + pR / (rR * (sR - uR))));
        *f1 = rR * uR + sR * (k - rR); *f2 = rR * uR * uR + pR + sR * (k * sM - rR * uR); *f3 = uR * (eR + pR) + sR * (es - eR); }
}

// Face flux where a finite-volume pipe meets a node; also moves the mass and energy into or out of the node.
static void fv_end(ESEngine *e, Pipe *P, int side, float dts, float F[3]) {
    int i = side < 0 ? 2 : P->n + 1;
    float r1 = P->r[i], u1 = P->mo[i] / r1, p1 = GM1 * (P->e[i] - 0.5f * P->mo[i] * u1), c1 = sqrtf(GAM * p1 / r1), Z = r1 * c1;
    float s = side < 0 ? 1.0f : -1.0f, a = p1 - s * Z * u1, u, p;
    if (side > 0 && P->to_outlet >= 0) {
        // Open end to the outside air: a resistance in parallel with the mass of air just beyond the rim.
        // Here p = a - Z u, with u out of the pipe.
        float rad = 0.5f * P->dia, kk = dts / (2 * r1 * D_END * rad), g = 1 / (R_END * Z) + kk;
        float pp = ((a - PATM) / Z - P->uL - kk * P->pprev) / (1 / Z + g);
        u = (a - PATM - pp) / Z; P->uL += kk * (P->pprev + pp); P->pprev = pp; p = PATM + pp;
        float rho, h;
        if (u >= 0) { rho = r1 * (1 + (p - p1) / (GAM * p1)); h = GAM / GM1 * p / rho + 0.5f * u * u; }
        else { rho = p / (RG * TATM); h = CP * TATM; }
        P->inRf = e->outlets[P->to_outlet].source == ES_SRC_INTAKE ? 1.0f : 0.0f; P->inRu = 0;     // outside air drawn back in
        F[0] = rho * u; F[1] = rho * u * u + p; F[2] = rho * u * h;
        P->mout += rho * u * P->area * dts;
        P->q_now = u * P->area;
        P->U += 1e-4f * (u - P->U); P->urms += 1e-4f * ((u - P->U) * (u - P->U) - P->urms);
        return;
    }
    Node *nd = &e->nodes[side < 0 ? P->from : P->to];
    // the node's density at the pressure this step is settled against, not at its own pressure: the two belong together, and
    // a node knocked above its settled pressure (a bang in a junction) would otherwise look too dense to empty, fill, and run away
    float rhon = nd->pstar / (RG * nd->T), cn = sqrtf(GAM * RG * nd->T);
    end_solve(a, Z, s, nd->pstar, rhon, cn, P->nfac, &u, &p);
    float into = s * u, rho, h;
    if (side < 0) { P->inLf = nd->fresh; P->inLu = nd->fuel; } else { P->inRf = nd->fresh; P->inRu = nd->fuel; }
    if (into > 0) { float T = nd->T - u * u / (2 * CP); rho = p / (RG * T); h = CP * nd->T; }
    else { rho = r1 * (1 + (p - p1) / (GAM * p1)); h = GAM / GM1 * p / rho + 0.5f * u * u; }
    F[0] = rho * u; F[1] = rho * u * u + p; F[2] = rho * u * h;
    float dm = into * rho * P->area * dts, *acc = side < 0 ? P->accL : P->accR;      // mass entering the pipe from the node
    acc[0] -= dm; acc[1] -= dm * h; acc[2] -= dm * (into > 0 ? nd->fresh : P->cf[i]); acc[3] -= dm * (into > 0 ? nd->fuel : P->cu[i]);
    P->U += 1e-4f * (u - P->U); P->urms += 1e-4f * ((u - P->U) * (u - P->U) - P->urms);
}

// Before the pipes move, each tells its two nodes what it offers (p = a + s Z u at the end face). A node then takes,
// for this step, the pressure it will have once the pipes have answered it (a backward step). Settling the ends
// against the present pressure instead makes every small volume between pipes ring louder and louder.
static void gather_ends(ESEngine *e) {
    for (int i = 0; i < e->nnodes; i++) { e->nodes[i].bnum = 0; e->nodes[i].bden = 0; }
    for (int i = 0; i < e->npipes; i++) {
        Pipe *P = &e->pipes[i]; Node *nl = &e->nodes[P->from], *nr = &e->nodes[P->to];
        if (P->noise >= 0 && e->c_noise) {
            // the loss where gas squeezes into this pipe fluctuates; flat up to a corner set by speed over bore, falling above
            float v = fabsf(P->U) + sqrtf(P->urms > 0 ? P->urms : 0), fc = 0.5f * v / P->dia; if (fc < 300) fc = 300; if (fc > 20000) fc = 20000;
            float x = 2 * PI_F * fc * e->dt, al = x / (1 + x);
            P->nz += al * (rng_normal(&P->nrng) - P->nz);
            float vs = v / 100.0f; if (vs < 0.2f) vs = 0.2f; if (vs > 2.0f) vs = 2.0f;
            float f = 1 + e->pipe_noise_k[P->noise] * e->gain_lin[P->noise] * P->nz * sqrtf((2 - al) / al) * vs * e->noise_scale;
            P->nfac = f < 0.3f ? 0.3f : f > 3.0f ? 3.0f : f;
        } else P->nfac = 1;
        if (P->kind == ES_PIPE_NONLINEAR) {
            int il = 2, ir = P->n + 1;
            float r1 = P->r[il], u1 = P->mo[il] / r1, p1 = GM1 * (P->e[il] - 0.5f * P->mo[il] * u1), Z = r1 * sqrtf(GAM * p1 / r1);
            P->aL = p1 - Z * u1; P->ZL = Z;
            r1 = P->r[ir]; u1 = P->mo[ir] / r1; p1 = GM1 * (P->e[ir] - 0.5f * P->mo[ir] * u1); Z = r1 * sqrtf(GAM * p1 / r1);
            P->aR = p1 + Z * u1; P->ZR = Z;
        } else {
            // Losses act on the sound only. The steady part of each wave is the pipe's mean pressure and flow, and
            // damping that would make the pipe leak gas at both ends.
            // delays, impedance and loss glide to their targets: a jump in any of them would click a thousand times a second
            P->df += 0.004f * (P->dft - P->df); P->db += 0.004f * (P->dbt - P->db); P->Z += 0.004f * (P->Zt - P->Z); P->lossg += 0.004f * (P->lossgt - P->lossg);
            float arrL = dl_read(P->b, P->N, P->w, P->db), arrR = dl_read(P->f, P->N, P->w, P->df);
            P->dcb += 1e-4f * (arrL - P->dcb); arrL = P->dcb + P->lossg * (arrL - P->dcb);
            P->dcf += 1e-4f * (arrR - P->dcf); arrR = P->dcf + P->lossg * (arrR - P->dcf);
            P->lpb += P->lossa * (arrL - P->lpb); arrL = P->lpb; P->lpf += P->lossa * (arrR - P->lpf); arrR = P->lpf;
            P->arrL = arrL; P->arrR = arrR; P->aL = PATM + 2 * arrL; P->aR = PATM + 2 * arrR; P->ZL = P->ZR = P->Z;
        }
        float gl = P->area / P->ZL, gr = P->area / P->ZR;
        nl->bnum += gl * P->aL; nl->bden += gl;
        if (P->to_outlet < 0) { nr->bnum += gr * P->aR; nr->bden += gr; }
    }
    for (int i = 0; i < e->nnodes; i++) {
        Node *n = &e->nodes[i];
        if (n->fixed || n->bden <= 0) { n->pstar = n->p; continue; }
        float beta = e->dt * GAM * n->p / n->V;
        n->pstar = (n->p + beta * n->bnum) / (1 + beta * n->bden);
    }
}

static void fv_step(ESEngine *e, Pipe *P) {
    int n = P->n, nt = n + 4; float *r = P->r, *m = P->mo, *en = P->e;
    float kf = 2 * FRIC / P->dia, dts = e->dt, lam = dts / P->dx; int nsub = 1;
    for (int ss = 0; ss < nsub; ss++) {
        r[0] = r[1] = r[2]; m[0] = m[1] = m[2]; en[0] = en[1] = en[2];
        r[n + 2] = r[n + 3] = r[n + 1]; m[n + 2] = m[n + 3] = m[n + 1]; en[n + 2] = en[n + 3] = en[n + 1];
        for (int i = 0; i < nt; i++) {
            float u = m[i] / r[i], p = GM1 * (en[i] - 0.5f * m[i] * u);
            P->wr[i] = r[i]; P->wu[i] = u; P->wp[i] = p; P->wc[i] = sqrtf(GAM * p / r[i]);
        }
        if (ss == 0) {      // faster moments than the cells allow in one step are taken in several
            float smax = 0; for (int i = 2; i < n + 2; i++) { float v = fabsf(P->wu[i]) + P->wc[i]; if (v > smax) smax = v; }
            nsub = (int)(smax * e->dt / (0.9f * P->dx)) + 1; if (nsub > 16) nsub = 16; dts = e->dt / nsub; lam = dts / P->dx;
        }
        float FL[3], FR[3]; fv_end(e, P, -1, dts, FL); fv_end(e, P, 1, dts, FR);
        float h = 0.5f * lam;
        for (int i = 1; i < nt - 1; i++) {
            float r0 = P->wr[i], u0 = P->wu[i], p0 = P->wp[i];
            float dr = vanleer(r0 - P->wr[i - 1], P->wr[i + 1] - r0), du = vanleer(u0 - P->wu[i - 1], P->wu[i + 1] - u0), dp = vanleer(p0 - P->wp[i - 1], P->wp[i + 1] - p0);
            float er = -h * (u0 * dr + r0 * du), eu = -h * (u0 * du + dp / r0), ep = -h * (u0 * dp + GAM * p0 * du);
            P->lr[i] = r0 - 0.5f * dr + er; P->lu[i] = u0 - 0.5f * du + eu; P->lp[i] = p0 - 0.5f * dp + ep;
            P->rr[i] = r0 + 0.5f * dr + er; P->ru[i] = u0 + 0.5f * du + eu; P->rp[i] = p0 + 0.5f * dp + ep;
        }
        for (int j = 3; j < n + 2; j++)
            hllc(P->rr[j - 1], P->ru[j - 1], P->rp[j - 1], P->wc[j - 1], P->lr[j], P->lu[j], P->lp[j], P->wc[j], &P->fr[j], &P->fm[j], &P->fe[j]);
        P->fr[2] = FL[0]; P->fm[2] = FL[1]; P->fe[2] = FL[2]; P->fr[n + 2] = FR[0]; P->fm[n + 2] = FR[1]; P->fe[n + 2] = FR[2];
        for (int i = 2; i < n + 2; i++) {
            float u = P->wu[i], p = P->wp[i], rho = P->wr[i], au = fabsf(u), T = p / (rho * RG);
            float a = r[i] - lam * (P->fr[i + 1] - P->fr[i]);
            float b = m[i] - lam * (P->fm[i + 1] - P->fm[i]) - dts * (kf * rho * u * au + P->klin * rho * (u - P->U));
            float qwall = dts * kf * rho * au * CP * (T - P->Twall);           // heat to the wall, per volume
            float c = en[i] - lam * (P->fe[i + 1] - P->fe[i]) - qwall; P->qw += qwall * P->area * P->dx;
            if (a < 0.02f) a = 0.02f;                                // never let a cell empty out
            float pmin = 2000.0f, ke = 0.5f * b * b / a; if (GM1 * (c - ke) < pmin) c = pmin / GM1 + ke;
            r[i] = a; m[i] = b; en[i] = c;
        }
        // what the gas is made of travels with it: upwind fluxes of unburned air and fuel through every face
        { float *cf = P->cf, *cu = P->cu;
          for (int j = 2; j <= n + 2; j++) { float F = P->fr[j], pf, pu;
              if (j == 2 && F > 0) { pf = P->inLf; pu = P->inLu; } else if (j == n + 2 && F < 0) { pf = P->inRf; pu = P->inRu; }
              else { int k = F > 0 ? j - 1 : j; if (k < 2) k = 2; if (k > n + 1) k = n + 1; pf = cf[k]; pu = cu[k]; }
              P->gf[j] = F * pf; P->gu[j] = F * pu; }
          for (int i = 2; i < n + 2; i++) { float mo = P->wr[i], mn = r[i];
              float a = (cf[i] * mo - lam * (P->gf[i + 1] - P->gf[i])) / mn, b = (cu[i] * mo - lam * (P->gu[i + 1] - P->gu[i])) / mn;
              cf[i] = a < 0 ? 0 : a > 1 ? 1 : a; cu[i] = b < 0 ? 0 : b > 0.3f ? 0.3f : b; } }
    }
    // Afterburning inside the pipe, cell by cell: where unburned fuel and air are together in hot gas, the pipe lights at
    // random, and while it burns every cell that holds a mixture and is hot enough burns it there: a local jump in pressure
    // that leaves as a bang.
    if (P->exh && !(e->dbg_off & 1)) {
        float *cf = P->cf, *cu = P->cu, hot = 0; int lit = P->burn_t > 0, any = 0; float k = 1 - expf(-e->dt * 1500.0f);
        for (int i = 2; i < n + 2; i++) {
            float fb = cu[i] < cf[i] / AFR_ST ? cu[i] : cf[i] / AFR_ST; if (fb < 0.005f) continue;
            any = 1; float ui = m[i] / r[i], Ti = GM1 * (en[i] - 0.5f * m[i] * ui) / (r[i] * RG); if (Ti > hot) hot = Ti;
            if (lit && Ti > 800.0f) { float burn = fb * k; en[i] += r[i] * burn * LHV * 0.6f; cu[i] -= burn; cf[i] -= burn * AFR_ST; if (cf[i] < 0) cf[i] = 0; }
        }
        if (!any) P->burn_t = 0;
        else if (lit) P->burn_t -= e->dt;
        // How soon it lights: a chance per second that grows with how hot the gas is, about 30 per second at 1,250 K. So a
        // charge often travels on unlit and gathers with the next ones before something sets it off: many small pops and a
        // few big bangs, not the same small pop every time.
        else if (hot > 950.0f) { float rate = ignite_rate * (hot - 950.0f) / 300.0f; if (rate > 3 * ignite_rate) rate = 3 * ignite_rate;
            if (0.5f * (rng_uniform(&P->arng) + 1) < rate * e->dt) { P->burn_t = 0.004f; P->nign++; } }
    }
    P->fresh = P->cf[n + 1]; P->fuel = P->cu[n + 1];      // the pipe's make-up as read from outside: what is leaving at its far end
    if (P->to_outlet >= 0) {
        float sig = RHO_ATM * (P->q_now - P->q_prev) / e->dt * (1.0f / (4 * PI_F)); P->q_prev = P->q_now;
        // Jet noise where the exhaust leaves the tip (Lighthill): acoustic power K rho0 u^8 D^2 / c0^5, K about 4e-5, broadband
        // and peaking near a Strouhal number of 0.25 (f = 0.25 u / D). Each pulse leaves as a jet of a few hundred metres a
        // second, so it rasps at the pulse peaks and is all but silent between them.
        float u = P->q_now / P->area;
        if (e->c_noise && P->exh && u > 5) {
            float D = P->dia, u2 = u * u, u4 = u2 * u2, W = 4e-5f * RHO_ATM * u4 * u4 * D * D / (C_ATM * C_ATM * C_ATM * C_ATM * C_ATM);
            float prms = sqrtf(RHO_ATM * C_ATM * W / (4 * PI_F)) * e->noise_scale, fc = 0.25f * u / D;
            float a1 = 2 * PI_F * 2.5f * fc * e->dt; a1 = a1 / (1 + a1); float a2 = 2 * PI_F * 0.4f * fc * e->dt; a2 = a2 / (1 + a2);
            float n = rng_normal(&P->nrng); P->jlp += a1 * (n - P->jlp); P->jhp += a2 * (P->jlp - P->jhp);
            float band = P->jlp - P->jhp; P->jrms += 0.001f * (band * band - P->jrms);
            if (P->jrms > 1e-12f) sig += prms * band / sqrtf(P->jrms);
        }
        e->outlets[P->to_outlet].sig = sig;
    }
}

// A pipe of the Linear section for one step: waves arrive, each end is settled against its node or the open air.
static void wg_step(ESEngine *e, Pipe *P) {
    float arrL = P->arrL, arrR = P->arrR;
    float Z = P->Z, u, p, dt = e->dt;
    // left end
    Node *nl = &e->nodes[P->from];
    float rhon = nl->pstar / (RG * nl->T), cn = sqrtf(GAM * RG * nl->T);
    end_solve(PATM + 2 * arrL, Z, 1.0f, nl->pstar, rhon, cn, P->nfac, &u, &p);
    float outL = (p - PATM) - arrL, uLft = u;
    // Mass at both ends is counted at the pipe's own density. A travelling-wave pipe holds no store of mass to take up a
    // difference, so counting gas in at the node's density and out at the pipe's would make or lose mass with every pulse.
    { float into = u, rho = P->rho, T = into > 0 ? nl->T : P->Tm, dm = into * rho * P->area * dt;
      P->mL += dm; P->accL[0] -= dm; P->accL[1] -= dm * CP * T; P->accL[2] -= dm * (into > 0 ? nl->fresh : P->fresh); P->accL[3] -= dm * (into > 0 ? nl->fuel : P->fuel);
      if (into > 0) { float k = mixk(dm, P->rho * P->area * P->len); P->fresh += k * (nl->fresh - P->fresh); P->fuel += k * (nl->fuel - P->fuel); P->Tin_l += 0.002f * (nl->T - P->Tin_l); } }
    // right end
    float outR, uRgt;
    if (P->to_outlet >= 0) {
        float rad = 0.5f * P->dia, kk = dt / (2 * P->rho * D_END * rad), g = 1 / (R_END * Z) + kk;
        float pp = (2 * arrR / Z - P->uL - kk * P->pprev) / (1 / Z + g);
        uRgt = (2 * arrR - pp) / Z; P->uL += kk * (P->pprev + pp); P->pprev = pp; outR = pp - arrR;
        float q = uRgt * P->area;                                    // volume velocity leaving the car
        P->mout += (uRgt > 0 ? P->rho : RHO_ATM) * q * dt;
        e->outlets[P->to_outlet].sig = RHO_ATM * (q - P->q_prev) / dt * (1.0f / (4 * PI_F)); P->q_prev = q;
        if (uRgt < 0) {      // outside air drawn in. Through the air inlet it will be fuelled; back up a tailpipe it will not, so it counts as spent gas
            P->Tin_r += 0.002f * (TATM - P->Tin_r);
            float k = mixk(-uRgt * RHO_ATM * dt, P->rho * P->len);
            P->fresh += k * ((e->outlets[P->to_outlet].source == ES_SRC_INTAKE ? 1.0f : 0.0f) - P->fresh); P->fuel -= k * P->fuel;
        }
    } else {
        Node *nr = &e->nodes[P->to]; float rn = nr->pstar / (RG * nr->T), cr = sqrtf(GAM * RG * nr->T);
        end_solve(PATM + 2 * arrR, Z, -1.0f, nr->pstar, rn, cr, P->nfac, &u, &p);
        outR = (p - PATM) - arrR; uRgt = u;
        float into = -u, rho = P->rho, T = into > 0 ? nr->T : P->Tm, dm = into * rho * P->area * dt;
        P->mR -= dm; P->accR[0] -= dm; P->accR[1] -= dm * CP * T; P->accR[2] -= dm * (into > 0 ? nr->fresh : P->fresh); P->accR[3] -= dm * (into > 0 ? nr->fuel : P->fuel);
        if (into > 0) { float k = mixk(dm, P->rho * P->area * P->len); P->fresh += k * (nr->fresh - P->fresh); P->fuel += k * (nr->fuel - P->fuel); P->Tin_r += 0.002f * (nr->T - P->Tin_r); }
    }
    P->f[P->w] = outL; P->b[P->w] = outR; P->w = (P->w + 1) & (P->N - 1);
    float um = 0.5f * (uLft + uRgt);
    P->U += 2e-4f * (um - P->U); P->urms += 2e-4f * ((um - P->U) * (um - P->U) - P->urms);
    P->Pm += 2e-4f * (PATM + 0.5f * (outL + arrL + outR + arrR) - P->Pm);
}

// Slow state of a linear pipe: its temperature follows the gas that flows in and the wall; delays and losses follow.
static void wg_control(ESEngine *e, Pipe *P, float dtc) {
    float M = P->rho * P->area * P->len, mdot = P->rho * P->U * P->area;
    float Tin = mdot >= 0 ? P->Tin_l : P->Tin_r, kw = 1.5f + 2 * FRIC / P->dia * fabsf(P->U);
    P->Tm += dtc * (fabsf(mdot) / M * (Tin - P->Tm) - 0.5f * kw * (P->Tm - P->Twall));
    if (P->Tm < 250) P->Tm = 250; if (P->Tm > 1400) P->Tm = 1400;
    float pm = P->Pm < 0.1f * PATM ? 0.1f * PATM : P->Pm;      // part-throttle manifolds run well below half an atmosphere
    P->c = sqrtf(GAM * RG * P->Tm); P->rho = pm / (RG * P->Tm); P->Zt = P->rho * P->c;
    float U = P->U; if (U > 0.5f * P->c) U = 0.5f * P->c; if (U < -0.5f * P->c) U = -0.5f * P->c;
    float fs = e->cfg.solver_rate, df = P->len / (P->c + U) * fs, db = P->len / (P->c - U) * fs, lim = (float)(P->N - 8);
    if (df < 3) df = 3; if (db < 3) db = 3; if (df > lim) df = lim; if (db > lim) db = lim;
    P->dft = df; P->dbt = db;
    // losses per pass: boundary-layer loss grows with the root of frequency; flow friction acts on every frequency
    float rad = 0.5f * P->dia, alpha = 3.0e-5f / rad * sqrtf(P->Tm / 300.0f);
    float ueff = sqrtf(P->U * P->U + 0.36f * (P->urms > 0 ? P->urms : 0));
    P->lossgt = expf(-(alpha * sqrtf(300.0f) * P->len + 2 * FRIC / P->dia * ueff * P->len / P->c)) * (1 - P->lining);
    float att3k = expf(-alpha * (sqrtf(3000.0f) - sqrtf(300.0f)) * P->len) * (1 - 1.5f * P->lining);   // extra amplitude loss at 3 kHz
    if (att3k < 0.05f) att3k = 0.05f;
    float w = 2 * PI_F * 3000.0f / fs, k = att3k * att3k;                              // one-pole low-pass with that loss at 3 kHz
    float cw = cosf(w), q = (1 - k * cw) / (1 - k), g = q - sqrtf(q * q - 1); if (!(g > 0) || g > 0.98f) g = 0;
    P->lossa = 1 - g;
}

static inline void pipe_step(ESEngine *e, Pipe *P) {
    P->accL[0] = P->accL[1] = P->accL[2] = P->accL[3] = P->accR[0] = P->accR[1] = P->accR[2] = P->accR[3] = 0;
    if (P->kind == ES_PIPE_NONLINEAR) fv_step(e, P); else wg_step(e, P);
}

// A worker thread: waits for the next step, moves its share of the pipes, reports back. It spins while a block is
// being rendered (a step lasts ten microseconds, far too short to sleep through) and sleeps between blocks.
static void *worker_main(void *arg) {
    struct Worker *w = arg; ESEngine *e = w->e;
    // Where the count stood when this thread was made, not when it first runs: the first step may already have been asked for.
    unsigned seen = w->start_epoch;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (;;) {
        while (atomic_load_explicit(&e->epoch, memory_order_acquire) == seen) {
            if (atomic_load_explicit(&e->quit, memory_order_relaxed)) return NULL;
            if (!atomic_load_explicit(&e->active, memory_order_relaxed)) dispatch_semaphore_wait(w->wake, dispatch_time(DISPATCH_TIME_NOW, 3000000));
            else __asm__ volatile("yield");
        }
        seen = atomic_load_explicit(&e->epoch, memory_order_acquire);
        uint64_t ta = e->prof ? mach_absolute_time() : 0;
        for (int k = 0; k < w->n; k++) pipe_step(e, &e->pipes[w->pipes[k]]);
        if (e->prof) w->busy += mach_absolute_time() - ta;
        atomic_fetch_add_explicit(&e->done, 1, memory_order_release);
    }
}

// ================================================================ one solver step
static void solver_step(ESEngine *e) {
    ESEngineSpec *s = &e->spec; int nc = s->cylinders; float dt = e->dt;
    for (int i = 0; i < e->nnodes; i++) { e->nodes[i].dm = 0; e->nodes[i].dE = 0; e->nodes[i].dmf = 0; e->nodes[i].dmu = 0; }
    // share of each pressure drop that fluctuates, per source group, before its Source gain
    static const float NOISE_K[ES_NOISE_GROUPS] = {0.03f, 0.009f, 0.06f, 0.09f, 0.0f};
    float noise_on = e->c_noise ? 1.0f : 0.0f;
    // ---- orifices set by the controls, then every orifice
    for (int i = 0; i < e->ovalve0; i++) {
        Orifice *o = &e->orif[i]; float open = 1;
        if (o->kind == ES_ORIFICE_THROTTLE) open = e->thr_area_frac; else if (o->kind == ES_ORIFICE_WASTEGATE) open = e->wg_open; else if (o->kind == ES_ORIFICE_BLOWOFF) open = e->bov_open; else if (o->kind == ES_ORIFICE_BYPASS) open = e->byp_open;
        if (open > 1e-5f) orifice_step(e, o, o->area * open, o->noise >= 0 ? noise_on * NOISE_K[o->noise] : 0); else o->mdot = 0;
        if (o->kind == ES_ORIFICE_THROTTLE) e->m_thr += o->mdot * dt;
    }
    float dphi = e->omega * dt * (180.0f / PI_F), thdeg = e->theta * (180.0f / PI_F);
    for (int c = 0; c < nc; c++) {
        Cyl *C = &e->cyl[c]; C->phase = thdeg - s->firing_deg[c]; if (C->phase < 0) C->phase += 720; if (C->phase >= 720) C->phase -= 720;
        float pin = C->phase - C->vt_in, pex = C->phase - C->vt_ex;
        if (pin < 0) pin += 720; if (pin >= 720) pin -= 720; if (pex < 0) pex += 720; if (pex >= 720) pex -= 720;
        float x = pin * (LIFT_N / 720.0f); int i = (int)x; float fr = x - i;
        float xe = pex * (LIFT_N / 720.0f); int ie = (int)xe; float fe = xe - ie;
        float ain = e->lift_in[i] + fr * (e->lift_in[i + 1] - e->lift_in[i]), aex = e->lift_ex[ie] + fe * (e->lift_ex[ie + 1] - e->lift_ex[ie]);
        if (e->cam_hi > 0) {
            float a2 = e->lift_in2[i] + fr * (e->lift_in2[i + 1] - e->lift_in2[i]), x2 = e->lift_ex2[ie] + fe * (e->lift_ex2[ie + 1] - e->lift_ex2[ie]);
            ain += e->cam_hi * (a2 - ain); aex += e->cam_hi * (x2 - aex);
        }
        Orifice *oi = &e->orif[e->ovalve0 + 2 * c], *oe = oi + 1;
        if (ain > 1e-7f) orifice_step(e, oi, ain, 0); else oi->mdot = 0;
        if (aex > 1e-7f) orifice_step(e, oe, aex, noise_on * NOISE_K[ES_NOISE_EXHAUST_VALVES]); else oe->mdot = 0;
        // valves landing on their seats, heard through the structure
        // each knock a little different: lash, oil film and bounce change from one landing to the next
        if (ain <= 1e-7f && C->ain_prev > 1e-7f) e->mexc[2] += e->omega * 0.004f * knock(&e->krng);
        if (aex <= 1e-7f && C->aex_prev > 1e-7f) e->mexc[2] += e->omega * 0.005f * knock(&e->krng);
        if (ain > 1e-7f && C->ain_prev <= 1e-7f) e->mexc[2] += e->omega * 0.0015f * knock(&e->krng);
        if (aex > 1e-7f && C->aex_prev <= 1e-7f) e->mexc[2] += e->omega * 0.0015f * knock(&e->krng);
        C->ain_prev = ain; C->aex_prev = aex;
        e->m_ivalve += oi->mdot * dt; e->m_evalve += oe->mdot * dt;
    }
    // ---- turbocharger
    if (e->has_turbo) {
        ESTurboSpec *t = &e->turbo; Node *a = &e->nodes[t->turbine_from], *b = &e->nodes[t->turbine_to];
        float pt = 0, pc = 0;
        if (a->p > b->p) {
            float md = orifice_mdot(e, t->turbine_area, a->p, a->T, b->p), pr = b->p / a->p;
            float dh = t->efficiency * 1.25f * CP * a->T * (1 - powf(pr, GM1 / GAM));
            node_flow(a, b, md, CP * a->T - dh, dt); pt = md * dh;
        }
        Node *ci = &e->nodes[t->comp_from], *co = &e->nodes[t->comp_to];
        float utip = e->turbo_w * 0.5f * t->comp_diameter;
        e->turbo_phase += e->turbo_w * dt; if (e->turbo_phase > 2 * PI_F) e->turbo_phase -= 2 * PI_F;
        if (t->duct_length > 0 && t->duct_area > 0) {
            // The compressor as a pressure rise that depends on how much air goes through it, acting on the slug of air in
            // its passages (Greitzer's model). The rise is highest at the surge line; with more flow it falls off towards
            // choke, and with less it falls too, to the shut-off rise at no flow, and climbs again for flow driven backwards.
            // Where the rise grows with flow the system is unstable: the air in the charge pipes and the slug in the wheel
            // swap energy until the flow collapses, runs backwards out of the inlet, and recovers. That is the flutter.
            float rho = ci->p / (RG * ci->T), D2 = t->comp_diameter * t->comp_diameter;
            float u = utip > 5 ? utip : 5, ms = t->surge_flow * rho * u * D2;
            float pr_pk = powf(1 + t->work_coef * u * u / (CP * ci->T), GAM / GM1), dpk = (pr_pk - 1) * ci->p;
            float W = 0.5f * ms, md = e->comp_md, rise;
            if (md >= ms) { float x = (md - ms) / ((t->choke_ratio - 1) * ms); rise = dpk * (1 - x * x * x); if (x > 1) rise -= dpk * 4 * (x - 1); }
            else { float x = md / W - 1; rise = 0.6f * dpk + 0.2f * dpk * (1 + 1.5f * x - 0.5f * x * x * x); }
            // stalled blades shed eddies: rough broadband noise while the flow is left of the surge line
            float stall = md < ms ? (ms - md) / ms : 0; if (stall > 1.5f) stall = 1.5f;
            float sw = dpk / 40000.0f; e->surge_lp += (stall * (sw < 1 ? sw : 1) - e->surge_lp) * 0.0005f;   // only counts once there is boost to lose
            if (e->c_noise) {
                e->comp_nz += 0.25f * (rng_normal(&e->srng) - e->comp_nz);
                rise += 0.35f * e->gain_lin[ES_NOISE_BOOST_VALVES] * stall * dpk * e->comp_nz;
                // the whistle: the flow ripples once per shaft turn, more the faster it spins
                rise *= 1 + 0.01f * (e->turbo_w * 1e-4f) * (e->turbo_w * 1e-4f) * sinf(e->turbo_phase);
            }
            md += dt * t->duct_area / t->duct_length * (rise - (co->p - ci->p));
            float mmax = t->choke_ratio * ms * 1.3f + 0.05f; if (md > mmax) md = mmax; if (md < -mmax) md = -mmax;
            e->comp_md = md;
            if (md > 0) {
                float pr = co->p / ci->p; if (pr < 1) pr = 1;
                float dh = CP * ci->T * (powf(pr, GM1 / GAM) - 1) / 0.72f + 0.04f * utip * utip;
                node_flow(ci, co, md, CP * ci->T + dh, dt); pc = md * dh;
            } else {
                // driven backwards the wheel still churns the air it throws out of the inlet
                float dh = 0.5f * utip * utip; node_flow(co, ci, -md, CP * co->T + dh, dt); pc = -md * dh;
            }
        } else {
            float dhc = 0.62f * utip * utip;
            float prc = powf(1 + 0.72f * dhc / (CP * ci->T), GAM / GM1), ptarget = prc * ci->p;
            float ac = 0.35f * PI_F * t->comp_diameter * t->comp_diameter / 4, rho = ci->p / (RG * ci->T), dpc = ptarget - co->p;
            float md = ac * rho * (dpc >= 0 ? 1.0f : -1.0f) * sqrtf(2 * fabsf(dpc) / rho);
            // the whistle: the flow ripples once per shaft turn, more the faster it spins
            if (e->c_noise) md *= 1 + 0.004f * (e->turbo_w * 1e-4f) * (e->turbo_w * 1e-4f) * sinf(e->turbo_phase);
            if (md > 0) { node_flow(ci, co, md, CP * ci->T + dhc, dt); pc = md * dhc; } else node_flow(co, ci, -md, CP * co->T, dt);
        }
        float w = e->turbo_w > 300 ? e->turbo_w : 300;
        e->turbo_w += dt * ((pt - pc) / w - 2.0e-7f * e->turbo_w) / t->inertia; if (e->turbo_w < 0) e->turbo_w = 0; if (e->turbo_w > 26000) e->turbo_w = 26000;
    }
    // ---- supercharger: the rotors move a fixed volume of air per turn, whatever the pressures
    e->sc_torque = 0;
    if (e->has_sc) {
        ESSuperchargerSpec *k = &e->sc; Node *a = &e->nodes[k->from], *b = &e->nodes[k->to];
        float wr = e->omega * k->drive_ratio, q = k->displacement * wr / (2 * PI_F), rho = a->p / (RG * a->T);
        e->sc_phase += wr * dt; if (e->sc_phase > 2 * PI_F) e->sc_phase -= 2 * PI_F;
        float dp = b->p - a->p; e->sc_dp = dp;
        // Each pocket of inlet air opens to the outlet at a lower pressure, and outlet air rushes back into it: the flow
        // out pulses 2 x lobes times per rotor turn, harder the more boost there is. The twisted rotors spread each
        // opening over part of a turn, which keeps the pulse round.
        int pk = 2 * k->lobes; float back = dp > 0 ? dp / b->p : 0, ph = pk * e->sc_phase;
        float rip = 1 + (0.05f + 1.1f * back) * (sinf(ph) + 0.35f * sinf(2 * ph + 0.9f) + 0.12f * sinf(3 * ph + 2.1f));
        float md = rho * q * rip; if (md < 0) md = 0;
        // the work: compressing the air to the outlet's pressure, at the blower's adiabatic efficiency (the twisted rotors
        // of a TVS or a screw compress some of the way inside, so this is closer than the plain Roots push of q dp)
        float dh = 0, pw;
        if (dp > 0) { dh = CP * a->T * (powf(b->p / a->p, GM1 / GAM) - 1) / k->efficiency; pw = rho * q * dh; }
        else pw = q * dp * k->efficiency;                       // drawn through against a vacuum, the air turns the rotors
        node_flow(a, b, md, CP * a->T + dh, dt);
        if (dp > 0 && k->leak_area > 0) { float ml = orifice_mdot(e, k->leak_area, b->p, b->T, a->p); node_flow(b, a, ml, CP * b->T, dt); }
        float pf = 0.8e-3f * wr * wr * k->displacement * 1000;               // bearings, gears and belt, W
        e->sc_torque = ((pw > 0 ? pw : 0.5f * pw) + pf) / (e->omega > 20 ? e->omega : 20);
    }
    // ---- pipes
    gather_ends(e);
    if (e->nworkers > 0) {
        atomic_store_explicit(&e->done, 0, memory_order_release);
        atomic_fetch_add_explicit(&e->epoch, 1, memory_order_release);
        uint64_t ta = e->prof ? mach_absolute_time() : 0;
        for (int k = 0; k < e->nmine; k++) pipe_step(e, &e->pipes[e->mine[k]]);
        uint64_t tb2 = e->prof ? mach_absolute_time() : 0;
        while (atomic_load_explicit(&e->done, memory_order_acquire) < e->nworkers) { __asm__ volatile("yield"); }
        if (e->prof) { e->prof_mine += tb2 - ta; e->prof_wait += mach_absolute_time() - tb2; }
    } else for (int i = 0; i < e->npipes; i++) pipe_step(e, &e->pipes[i]);
    for (int i = 0; i < e->npipes; i++) {
        Pipe *P = &e->pipes[i]; Node *nl = &e->nodes[P->from];
        nl->dm += P->accL[0]; nl->dE += P->accL[1]; nl->dmf += P->accL[2]; nl->dmu += P->accL[3];
        if (P->to_outlet < 0) { Node *nr = &e->nodes[P->to]; nr->dm += P->accR[0]; nr->dE += P->accR[1]; nr->dmf += P->accR[2]; nr->dmu += P->accR[3]; }
    }
    // ---- crank
    float cs = cosf(e->theta), sn = sinf(e->theta), torque = 0, r = e->crank_r, l = s->rod;
    float vc = e->vd / (s->compression - 1);
    int ign = e->c_ign;
    for (int c = 0; c < nc; c++) {
        Cyl *C = &e->cyl[c]; Node *cy = &e->nodes[e->cyl0 + c];
        float ca = cs * C->cs + sn * C->sn, sa = sn * C->cs - cs * C->sn;       // crank angle of this cylinder
        float root = sqrtf(l * l - r * r * sa * sa), xpos = r * (1 - ca) + l - root;
        float Vn = vc + e->apiston * xpos, dVdth = e->apiston * (r * sa + r * r * sa * ca / root);
        // combustion
        float Q = 0, phase_new = C->phase + dphi;
        float ivc = 550 + (e->cam_hi > 0.5f ? s->in_close_abdc_hi : s->in_close_abdc);
        if (C->phase < ivc && phase_new >= ivc) {
            // the intake valve has closed: this is the charge that will burn
            float load = (cy->p / PATM - 0.25f) / 0.75f; if (load < 0) load = 0; if (load > 1) load = 1;
            float rpm = e->omega * 9.5493f, resid = 1 - cy->fresh, sig = s->ccv_load + (s->ccv_idle - s->ccv_load) * (1 - load) * (1 - load);
            float burnable = resid < 0.30f ? 1 : resid > 0.70f ? 0 : 1 - (resid - 0.30f) / 0.40f;
            float adv = s->spark_advance_deg * (0.6f + 0.4f * (rpm < 3900 ? rpm / 3000.0f : 1.3f)) + 10 * (1 - load);
            if (s->has_idle_spark) {      // near idle speed with the pedal up, the spark is held back
                float wr = (rpm - 1.2f * s->idle_rpm) / (1.5f * s->idle_rpm), wl = (e->s_thr - 0.05f) / 0.25f, w = wr > wl ? wr : wl;
                if (w < 0) w = 0; if (w > 1) w = 1;
                adv = s->idle_spark_deg + w * (adv - s->idle_spark_deg);
            }
            // ---- fuel. Part of what is injected wets the port wall and evaporates over the next few cycles; the engine
            // computer allows for that, but not exactly, so a sudden opening runs lean for a moment and a sudden closing rich.
            // A carburettor meters by the air actually drawn and has an accelerator pump for the opening.
            float air = cy->m * cy->fresh, mapr = cy->p / PATM; if (mapr < 0.15f) mapr = 0.15f; if (mapr > 1.3f) mapr = 1.3f;
            float tc = 4 * PI_F / (e->omega > 20 ? e->omega : 20);
            float X = (e->dbg_off & 2) ? 0.0f : s->carburettor ? 0.20f + 0.25f * mapr : 0.12f + 0.22f * mapr, tau = s->carburettor ? 0.12f + 0.35f * mapr : 0.06f + 0.25f * mapr;
            float evap = C->film * (1 - expf(-tc / tau)), inj = 0;
            // the mixture aimed for: chemically correct under the oxygen sensor at part load, richer near full load for power
            // (and for the crackle). A carburettor gives what its jets give.
            float pe = (load - 0.75f) / 0.2f; if (pe < 0) pe = 0; if (pe > 1) pe = 1; if (e->pop_timer > 0) pe = 1;
            float afr_t = s->carburettor ? s->afr : AFR_ST + (s->afr - AFR_ST) * pe;
            float u01 = 0.5f * (rng_uniform(&C->rng) + 1);
            // rev limiter: near the limit, cylinders are cut in a random pattern that thickens with speed. Sports engine
            // computers cut the spark and keep the fuel (it bangs in the exhaust); others cut the fuel.
            // Above the limit it cuts most cylinders until the speed has fallen back a little (the limiter's bounce);
            // just under the limit, a few. Which cylinders, is left to chance.
            float pcut = e->lim_on ? 0.7f + 0.3f * e->lim_on * 0.5f * (rng_uniform(&e->prng) + 1) : 0.5f * (rpm - (s->redline_rpm - 80)) / 80.0f;
            int limit_cut = pcut > 0 && u01 < pcut;
            int spark_cut = (limit_cut && s->overrun_pops > 0) || 0.5f * (rng_uniform(&C->rng) + 1) < e->c_spark_cut;
            int fuel_on = ign && !e->fuel_cut && !(limit_cut && s->overrun_pops <= 0);
            // Overrun crackle, as a sports engine computer's pops-and-bangs map makes it: most cylinders get no fuel and pump
            // air into the exhaust; a few, at random and in bursts, get a charge. Rare outside a burst, frequent within one,
            // fading as the crackle period runs out. That fuel lights in the hot exhaust with the air the others pumped.
            if (e->pop_timer > 0 && fuel_on) {
                float k = e->pop_total > 0 ? e->pop_timer / e->pop_total : 0, u = 0.5f * (rng_uniform(&e->prng) + 1);
                if (e->pop_burst) { if (u > 0.70f) e->pop_burst = 0; } else if (u < 0.05f * s->overrun_pops * (0.3f + 0.7f * k)) e->pop_burst = 1;
                float pf = e->pop_burst ? 0.55f : 0.10f * s->overrun_pops * (0.3f + 0.7f * k);
                if (0.5f * (rng_uniform(&C->rng) + 1) > pf) fuel_on = 0;
            }
            if (fuel_on) {
                if (s->carburettor) { inj = air / s->afr; if (air > C->air_last) inj += 0.9f * X * (air - C->air_last) / s->afr; }
                else {
                    float est = C->air_last > 0 ? C->air_last + 0.6f * (air - C->air_last) : air;     // it predicts most of the change
                    float target = est / afr_t, ev_e = C->film_ecu * (1 - expf(-tc / (1.25f * tau)));
                    inj = (target - ev_e) / (1 - 0.85f * X) * (1 + e->lam_trim[C->bank]); if (inj < 0) inj = 0;
                    C->film_ecu += 0.85f * X * inj - ev_e;
                }
            } else if (!s->carburettor) C->film_ecu -= C->film_ecu * (1 - expf(-tc / (1.25f * tau)));
            C->film += X * inj - evap; if (C->film < 0) C->film = 0;
            // A port wall holds only so much fuel: the film is a thin layer on the valve and the port floor, not a store
            // that grows with every boosted charge. Ten naturally aspirated charges' worth; the unboosted engines here stay below it.
            float film_max = 10 * e->vd * RHO_ATM / AFR_ST; if (C->film > film_max) C->film = film_max; if (C->film_ecu > film_max) C->film_ecu = film_max;
            C->air_last = air;
            // The fuel that arrives is mass too, about one part in fifteen: it goes into the cylinder at the charge's temperature
            // and leaves as exhaust, so the exhaust carries more than the air that came in.
            float arrive = (1 - X) * inj + evap; cy->E += arrive * CV * cy->T; float fuelm = cy->m * cy->fuel + arrive; cy->m += arrive;
            cy->fuel = fuelm / cy->m; if (cy->fuel > 0.3f) cy->fuel = 0.3f;
            // ---- mixture strength: a lean charge burns slower and less steadily and finally fails to light; a very rich one too
            float lam = air / (AFR_ST * fuelm + 1e-12f), phi = 1 / (lam > 0.2f ? lam : 0.2f), phit = AFR_ST / afr_t;
            if (fuel_on) { int bk = C->bank; e->lam_hist[bk][e->lam_w[bk] & 63] = lam; e->lam_w[bk]++; }   // what that bank's oxygen sensor will see
            float Sl = powf(phi, -0.326f) * expf(-4.48f * (phi - 1.075f) * (phi - 1.075f)), St = powf(phit, -0.326f) * expf(-4.48f * (phit - 1.075f) * (phit - 1.075f));
            float srel = Sl / St; if (srel < 0.2f) srel = 0.2f;
            if (e->dbg_off & 64) srel = 1;
            sig *= powf(1 / srel, 1.5f); if (sig > 0.5f) sig = 0.5f;
            if (lam > 1.35f) burnable *= lam > 1.65f ? 0 : (1.65f - lam) / 0.30f;
            if (lam < 0.65f) burnable *= lam < 0.5f ? 0 : (lam - 0.5f) / 0.15f;
            adv += C->timing_off + 20 * sig * rng_normal(&C->rng);
            C->burn_len = s->burn_duration_deg * (0.85f + 0.15f * rpm / 3000.0f) * (1 + 1.5f * resid) * (1 + 1.5f * sig * rng_normal(&C->rng)) / powf(srel, 0.7f);
            if (C->burn_len < 25) C->burn_len = 25;
            float hf = C->heat_factor * (1 + sig * rng_normal(&C->rng)); if (hf < 0.15f) hf = 0.15f; if (hf > 1.5f) hf = 1.5f;
            int fire = ign && !spark_cut && fuelm > 0;
            if (e->pop_timer > 0 && fire && arrive > 0) {
                // One of the few given fuel on overrun: its spark is held very late, so the burn is still going as the exhaust
                // valve opens and what is left goes on burning in the pipe; a little under half the time it is skipped, and the
                // whole charge goes out to light where it meets hot gas and air: the big bangs.
                float w = 0.5f * (rng_uniform(&C->rng) + 1);
                adv = -15 - 25 * u01; C->burn_len = 60 + 40 * u01; hf *= 0.4f + 0.8f * w; burnable = 1;
                if (w < 0.45f) fire = 0;
            }
            float use = fuelm < air / AFR_ST ? fuelm : air / AFR_ST;       // the fuel that can burn, limited by fuel or by air
            float b = burnable * (hf < 1 ? hf : 1);
            C->fu = fire ? use * b : 0;
            // Heat from the fuel that finds air. combustion_eff was fitted as heat per kg of air at the power mixture, hence the
            // AFR_ST / afr: a charge with enough fuel gives what it always did, a lean one less, a rich one no more.
            C->qtot = fire ? s->combustion_eff * (AFR_ST / s->afr) * LHV * use * burnable * hf : 0;
            if (e->s_thr < 0.05f) {   // idling: the spark does the quick work of holding the speed, as an engine computer does.
                // The engine idles a little short of its best timing, so each firing can be made stronger or weaker at once.
                float it = e->idle_target > 0 ? e->idle_target : s->idle_rpm;
                if (rpm < 1.8f * it) { float tr = 0.85f + 2.5f * (it - rpm) / it; C->qtot *= tr < 0.5f ? 0.5f : tr > 1.2f ? 1.2f : tr; }
            }
            adv -= 12.0f * e->c_spark_cut;                                 // a gearbox asking for less torque also retards the rest
            if (!(e->dbg_off & 32)) adv -= e->decel_retard;
            adv -= C->kr;
            C->burn_pos = -((720 - adv) - ivc); C->xb_prev = 0; C->armed = 1; C->burning = 0;
            C->p_ivc = cy->p; C->V_ivc = Vn; C->T_ivc = cy->T;
            // Knock control (injected engines have knock sensors): after a knock, take 3 degrees off that cylinder's spark;
            // give it back slowly, a twentieth of a degree a cycle, so the engine runs at its knock limit as real ones do.
            if (!s->carburettor) { if (C->knocked) C->kr += 3.0f; else C->kr -= 0.05f; if (C->kr < 0) C->kr = 0; if (C->kr > 20) C->kr = 20; }
            C->knock_int = 0; C->knocked = 0;
        }
        if (C->armed) {
            float evo = 180 - (e->cam_hi > 0.5f ? s->ex_open_bbdc_hi : s->ex_open_bbdc);
            int open = C->phase >= evo && C->phase < 360 && !(e->dbg_off & 16);           // expanding into the exhaust: the flame slows, then quenches
            C->burn_pos += open ? dphi * 0.33f : dphi;
            if (open && C->phase > evo + 60) C->armed = 0;
            if (C->burn_pos > 0 && C->armed) {
                float x = C->burn_pos / C->burn_len, xb = x >= 1 ? 1 : 1 - expf(-5 * x * x * x);
                // The end gas, ahead of the flame, is squeezed by it and ages towards self-ignition (Douaud and Eyzat:
                // delay = 17.68 (ON/100)^3.402 p^-1.7 exp(3800/T) ms, p in atmospheres). If it ignites before the flame
                // arrives, what is left burns at once: knock, and the chamber rings.
                if (!C->knocked && C->qtot > 0 && xb < 0.95f && cy->p > 2e5f && C->p_ivc > 0) {
                    float Tu = C->T_ivc * powf(cy->p / C->p_ivc, 0.33f / 1.33f);                // isentropic, gamma 1.33
                    float tau = knock_k * 17.68e-3f * 0.87f * powf(cy->p / PATM, -1.7f) * expf(3800.0f / Tu);      // 0.87 = (96/100)^3.402, premium fuel
                    C->knock_int += dt / tau;
                    if (C->knock_int >= 1 && xb > 0.05f) { C->knocked = 1; e->kexc += (1 - xb) * cy->p * e->apiston * 4e-6f; xb = 1; }
                }
                float dx = xb - C->xb_prev;
                Q = C->qtot * dx; C->xb_prev = xb;
                float used = C->fu * dx;
                cy->fuel -= used / cy->m; if (cy->fuel < 0) cy->fuel = 0;
                cy->fresh -= used * AFR_ST / cy->m; if (cy->fresh < 0) cy->fresh = 0;
                if (x >= 1 || xb >= 1) C->armed = 0;
            }
        }
        // gas in the cylinder: squeezed or expanded by the piston, heated by the burn, cooled by the wall, plus what the valves passed
        // The gas's ratio of specific heats falls as it heats and as it burns: cold charge about 1.38, hot charge about 1.30,
        // burned gas about 1.30 at 1,000 K and 1.24 at 2,000 K. It sets how hard the gas pushes on expansion and how far a
        // given heat raises its temperature. (Elsewhere in the network one value, GAM, stands for all gas.)
        float Tg = cy->T, gu = 1.38f - 8.0e-5f * (Tg - 300), gb = 1.31f - 6.0e-5f * (Tg - 1000);
        if (gu < 1.30f) gu = 1.30f; if (gu > 1.40f) gu = 1.40f; if (gb < 1.22f) gb = 1.22f; if (gb > 1.34f) gb = 1.34f;
        float g1 = cy->fresh * gu + (1 - cy->fresh) * gb - 1, scale = g1 / GM1;     // scale: this gas's cv against the network's
        float xr = cy->V / Vn - 1, comp = 1 + g1 * xr * (1 + 0.5f * (g1 - 1) * xr);
        // Heat lost to the walls, Woschni: h = 3.26 B^-0.2 p^0.8 T^-0.55 w^0.8 (p in kPa), with the gas speed w set by the
        // piston speed, much more while the valves are open, and by how far combustion has lifted the pressure above motoring.
        float Sp = 2 * s->stroke * e->omega / (2 * PI_F), wg = (C->ain_prev > 1e-7f || C->aex_prev > 1e-7f) ? 6.18f * Sp : 2.28f * Sp;
        if (C->armed && C->burn_pos > 0 && C->p_ivc > 0) { float pmot = C->p_ivc * powf(C->V_ivc / Vn, 1.35f);
            float rise = cy->p - pmot; if (rise > 0) wg += 3.24e-3f * e->vd * C->T_ivc / (C->p_ivc * C->V_ivc) * rise; }
        if (wg < 0.5f) wg = 0.5f;
        float hw = 3.26f * powf(s->bore, -0.2f) * powf(cy->p * 1e-3f, 0.8f) * powf(Tg, -0.55f) * powf(wg, 0.8f);
        float Aw = 2.2f * e->apiston + PI_F * s->bore * (Vn / e->apiston);          // head and crown (a little more than flat), and the exposed liner
        float Qw = hw * Aw * (Tg - cy->Twall) * dt;
        float Enew = cy->E * comp + cy->dE + (Q - Qw) * scale;
        float mnew = cy->m + cy->dm, mf = cy->m * cy->fresh + cy->dmf, mu = cy->m * cy->fuel + cy->dmu;
        if (mnew < 1e-7f) mnew = 1e-7f;
        float pold = cy->p;
        cy->m = mnew; cy->E = Enew > mnew * CV * 150 ? Enew : mnew * CV * 150; cy->V = Vn; cy->T = cy->E / (mnew * CV); cy->p = mnew * RG * cy->T / Vn;
        cy->fresh = mf / mnew; if (cy->fresh < 0) cy->fresh = 0; if (cy->fresh > 1) cy->fresh = 1;
        cy->fuel = mu / mnew; if (cy->fuel < 0) cy->fuel = 0; if (cy->fuel > 0.3f) cy->fuel = 0.3f;
        // torque on the crank: gas force and the inertia of the piston
        float acc = e->omega * e->omega * r * (ca + (r / l) * (ca * ca - sa * sa));
        float faxial = (0.5f * (pold + cy->p) - PATM) * e->apiston - e->m_rec * acc;
        torque += faxial * dVdth / e->apiston;
        // what the structure hears: the pressure rising, and the piston crossing the bore when its side force reverses
        e->mexc[0] += (cy->p - C->p_prev) * e->apiston; C->p_prev = cy->p;
        float fside = faxial * (r / l) * sa;
        if ((fside > 0) != (C->fside_prev > 0) && dphi > 0) e->mexc[1] += fabsf(fside - C->fside_prev) / (dphi * 0.01745f) * 0.02f * knock(&e->krng);
        C->fside_prev = fside;
    }
    // ---- every other node
    for (int i = 0; i < e->cyl0; i++) {
        Node *n = &e->nodes[i]; if (n->fixed) continue;
        float fb = n->fuel < n->fresh / AFR_ST ? n->fuel : n->fresh / AFR_ST;      // fuel that has the air to burn
        if (e->exh_node[i] && fb > 0.005f && n->T > 950.0f && !(e->dbg_off & 1)) {
            // Unburned fuel and air together in a hot exhaust passage light up: a pop. It catches at random, quicker the hotter it is.
            float rate = ignite_rate * (n->T - 950.0f) / 300.0f; if (rate > 3 * ignite_rate) rate = 3 * ignite_rate;
            if (n->burning_ <= 0 && 0.5f * (rng_uniform(&e->prng) + 1) < rate * dt) n->burning_ = 0.004f;
            if (n->burning_ > 0) { n->burning_ -= dt; float burn = fb * (1 - expf(-dt * 1500.0f));
                n->dE += n->m * burn * LHV * 0.6f; n->fuel -= burn; n->fresh -= burn * AFR_ST; if (n->fresh < 0) n->fresh = 0; }
        } else n->burning_ = 0;
        float mf = n->m * n->fresh + n->dmf, mu = n->m * n->fuel + n->dmu;
        n->m += n->dm; if (n->m < 1e-9f) n->m = 1e-9f;
        n->E += n->dE - n->wall_rate * dt * n->m * CV * (n->T - n->Twall) * (n->T > n->Twall ? 1.0f : 0.15f);
        if (n->E < n->m * CV * 150) n->E = n->m * CV * 150;
        n->T = n->E / (n->m * CV); n->p = n->m * RG * n->T / n->V;
        // Backstop: a small node held far above the pressure its pipes allow is out of step with them, not physical. Put it back.
        if (n->V < 2e-3f && n->bden > 0 && n->p > 3 * n->pstar + 2e5f) { n->p = n->pstar; n->m = n->p * n->V / (RG * n->T); n->E = n->m * CV * n->T; e->backstops++; }
        n->fresh = mf / n->m; if (n->fresh < 0) n->fresh = 0; if (n->fresh > 1) n->fresh = 1;
        n->fuel = mu / n->m; if (n->fuel < 0) n->fuel = 0; if (n->fuel > 0.3f) n->fuel = 0.3f;
    }
    // ---- crank speed: engine torque, friction, starter, clutch
    float rpm = e->omega * 9.5493f;
    float fmep = s->fmep_a + s->fmep_b * rpm + s->fmep_c * rpm * rpm, tfric = fmep * e->vd * nc / (4 * PI_F);
    tfric *= e->omega > 2 ? 1.0f : e->omega * 0.5f;
    float tstart = 0;
    if (e->c_start && rpm < 420) { float disp = e->vd * nc * 1000; tstart = (90 + 60 * disp) * (1 - rpm / 420.0f); }
    // Clutch, gearbox, driven wheels and tyres. The driven wheels have their own speed, so they can spin or lock.
    float tclutch = 0; int gear = e->c_gear;
    float rt = e->car.tyre_radius, v = e->vspeed, grip = e->car.grip > 0 ? e->car.grip : 1.0f, share = e->car.driven_fraction > 0 ? e->car.driven_fraction : 0.55f;
    float iw = e->car.wheel_inertia > 0 ? e->car.wheel_inertia : 2.5f, twheel = 0;
    // The drive shafts twist: the gearbox's output turns at its own speed and pushes the wheels through a torsional spring.
    // Snapping the throttle open or shut in gear sets the engine and the car rocking against it a few times a second (shunt).
    float kshaft = 14000.0f * (e->car.mass / 1500.0f), ig = 0.6f;     // N m per radian at the wheels; gearbox and shafts, kg m2 at the wheels
    if (gear >= 1 && gear <= e->car.gears) {
        float ratio = e->car.ratio[gear - 1] * e->car.final_drive, wg = e->gb_w * ratio;
        float eng = 1 - e->c_clutch; if (eng < 0) eng = 0; float cap = e->car.clutch_torque * eng * eng * 1.6f;
        tclutch = cap * tanhf((e->omega - wg) / 2.5f);
        float ieff = ig + 0.04f * ratio * ratio;                         // the gearbox input and clutch disc, seen through the ratio
        float cshaft = 2 * 0.12f * sqrtf(kshaft * ieff), tshaft = kshaft * e->shaft_phi + cshaft * (e->gb_w - e->wheel_w);
        e->gb_w += dt * (tclutch * ratio * 0.92f - tshaft) / ieff;
        e->shaft_phi += dt * (e->gb_w - e->wheel_w);
        twheel = tshaft;
    } else { e->gb_w = e->wheel_w; e->shaft_phi *= 1 - dt * 50.0f; twheel = kshaft * e->shaft_phi; }
    float slip = (e->wheel_w * rt - v) / (fabsf(v) > 2.0f ? fabsf(v) : 2.0f);
    float nload = e->car.mass * 9.81f * share, ftyre = grip * nload * tanhf(slip * 12.0f);
    float still = v > 0.05f ? 1.0f : v * 20.0f, brake = e->c_brake * 1.0f * e->car.mass * 9.81f;
    float fres = 0.5f * 1.2f * e->car.cda * v * v + (e->car.crr * e->car.mass * 9.81f + brake * (1 - share)) * still;
    float tbrake = brake * share * rt * (e->wheel_w > 0.5f ? 1.0f : e->wheel_w * 2.0f);
    e->wheel_w += dt * (twheel - ftyre * rt - tbrake) / iw; if (e->wheel_w < 0) e->wheel_w = 0;
    e->vspeed += dt * (ftyre - fres) / e->car.mass; if (e->vspeed < 0) e->vspeed = 0;
    e->clutch_torque_now = tclutch;
    torque -= e->sc_torque;
    e->omega += dt * (torque - tfric + tstart - tclutch) / s->inertia; if (e->omega < 0) e->omega = 0;
    if (e->dyno_rpm > 0) e->omega = e->dyno_rpm / 9.5493f;          // development: held at a speed, as on a dynamometer
    e->theta += e->omega * dt; if (e->theta > 4 * PI_F) e->theta -= 4 * PI_F;
    e->torque_acc += torque - tfric; e->torque_n++;
}

// ---------------------------------------------------------------- slow control, about a thousand times a second
static void control_step(ESEngine *e, float dtc) {
    ESEngineSpec *s = &e->spec; float rpm = e->omega * 9.5493f;
    // Exhaust walls warm and cool: heat from the gas in, convection to the air under the car (more as the car moves) and
    // radiation out. A 1.5 mm steel wall takes tens of seconds to follow, so the exhaust's resonances drift with how it has been used.
    for (int i = 0; i < e->npipes; i++) { Pipe *P = &e->pipes[i]; if (P->kind != ES_PIPE_NONLINEAR || P->wall_mc <= 0) continue;
        float Ao = PI_F * (P->dia + 0.003f) * P->len, Tw = P->Twall, Ta = TATM, ho = 12.0f + 4.0f * e->vspeed;
        float out = (ho * (Tw - Ta) + 0.8f * 5.67e-8f * (Tw * Tw * Tw * Tw - Ta * Ta * Ta * Ta)) * Ao * dtc;
        P->Twall += (P->qw - out) / P->wall_mc; P->qw = 0; if (P->Twall < Ta) P->Twall = Ta; if (P->Twall > 1300) P->Twall = 1300; }
    e->s_thr += (e->c_thr - e->s_thr) * (1 - expf(-dtc / 0.015f));
    // idle control: a little air past the throttle, trimmed to hold the idle speed. It acts on where the speed
    // is heading, because a plenum takes a moment to fill and an engine falling through idle would stall first.
    float drpm = (rpm - e->rpm_prev) / dtc; e->rpm_prev = rpm; e->drpm_lp += 0.05f * (drpm - e->drpm_lp);
    float itarget = e->idle_target > 0 ? e->idle_target : s->idle_rpm;      // a cold engine, or a test, may ask for a different idle speed
    float ahead = rpm + 0.22f * e->drpm_lp, err = (itarget - ahead) / itarget, err_now = (itarget - rpm) / itarget;
    if (err > 1) err = 1; if (err < -1) err = -1;
    // Running, once it has run: a momentary dip under load is not a fresh start, and must not throw away the learned air.
    if (!e->c_ign || rpm < 80) e->running = 0; else if (rpm > 500) e->running = 1;
    if ((rpm > 300 || e->running) && e->c_ign) { e->idle_int += 0.02f * err_now * dtc; if (e->idle_int < 0.00008f) e->idle_int = 0.00008f;
        // limited authority: an engine held below idle by load must not store up air that flares it the moment it is freed
        float cap = 4 * e->idle_air > 0.006f ? 4 * e->idle_air : 0.006f; if (e->idle_int > cap) e->idle_int = cap; }
    else e->idle_int = 0.012f;
    float idle = e->idle_int + (fabsf(err_now) < 0.08f ? 0.010f : 0.025f) * err;     // gentle near the target, so the idle does not hunt if (idle < 0.00005f) idle = 0.00005f; if (idle > 0.12f) idle = 0.12f;
    if (e->c_start && rpm < 420) idle = 0.03f;
    // Catching a stall: if the running engine sags well below idle, the idle air opens up at once, in proportion to the sag.
    if (e->running && rpm < 0.75f * itarget) { float sag = (0.75f * itarget - rpm) / (0.75f * itarget); idle += sag * 6 * (e->idle_air > 0.001f ? e->idle_air : 0.001f); }
    e->thr_idle = idle;
    float x = e->s_thr > 1 ? 1 : e->s_thr, curve = powf(x, 1.8f);
    e->thr_area_frac = curve > idle ? curve : idle;
    // second cam profile: takes over above its speed, hands back a little below it
    if (s->cam_switch_rpm > 0) {
        float want = e->cam_hi > 0.5f ? (rpm > s->cam_switch_rpm - 200 ? 1.0f : 0.0f) : (rpm > s->cam_switch_rpm ? 1.0f : 0.0f);
        e->cam_hi += (want - e->cam_hi) * (1 - expf(-dtc / 0.02f));
    }
    // rev limiter and overrun: no fuel
    // Closed-loop fuelling. A switching oxygen sensor only says rich or lean, about a quarter of a second after the charge
    // burned; the computer ramps the trim against it and jumps back when it switches, so the mixture swings a few per cent
    // about once a second. Off at full throttle (it runs open loop, rich, there) and on a carburettor.
    // A vee engine has a sensor and a loop for each bank; the two swing on their own, so the banks drift apart and back.
    for (int bk = 0; bk < e->nbanks; bk++) {
        if (!s->carburettor && e->c_ign && rpm > 400 && e->s_thr < 0.75f && !e->fuel_cut && !(e->dbg_off & 4)) {
            int lag = (int)(0.25f * rpm / 60 * s->cylinders / 2 / e->nbanks * (bk ? 1.07f : 1.0f)); if (lag > 60) lag = 60; if (lag < 1) lag = 1;   // the pipes to the two sensors differ
            float seen = e->lam_hist[bk][(e->lam_w[bk] - lag) & 63], dir = seen > 1.0f ? 1.0f : -1.0f;          // lean: add fuel
            if (dir != e->lam_dir[bk]) { e->lam_trim[bk] += 0.012f * dir; e->lam_dir[bk] = dir; }
            e->lam_trim[bk] += dir * 0.05f * dtc; if (e->lam_trim[bk] > 0.08f) e->lam_trim[bk] = 0.08f; if (e->lam_trim[bk] < -0.08f) e->lam_trim[bk] = -0.08f;
        } else e->lam_trim[bk] *= 1 - dtc / 0.5f;
    }
    if (rpm > s->redline_rpm) e->lim_on = 1; else if (rpm < s->redline_rpm - 150) e->lim_on = 0;
    e->fuel_cut = rpm > s->redline_rpm + 250;      // the limiter itself works cylinder by cylinder (see the charge); this is the last resort
    // Lifting off. A carburettor goes on feeding fuel. An injected engine cuts it, but a sports car first keeps firing
    // for a moment with the spark held far back and a little air let past the throttle: that is the crackle.
    if (e->thr_was > 0.3f && e->s_thr < 0.05f && rpm > itarget + 1800 && s->overrun_pops > 0) { e->pop_timer = e->pop_total = 0.6f + 1.6f * s->overrun_pops; e->pop_burst = 0; e->thr_was = 0; }   // once per closing; the next blip re-arms it
    // How far the pedal has been open lately: the highest it reached, fading over about half a second. A driver eases
    // off over a tenth of a second or so, and a downshift blip closes over tens of milliseconds; a plain follower would
    // have come down with the pedal and the crackle would never start.
    if (e->s_thr > e->thr_was) e->thr_was = e->s_thr; else if (e->pop_timer <= 0) e->thr_was -= e->thr_was * dtc / 0.5f;
    if (e->pop_timer > 0) { e->pop_timer -= dtc; if (rpm < itarget + 600 || e->s_thr > 0.05f) e->pop_timer = 0; }
    // Overrun. The engine computer does not cut the fuel the moment the pedal comes up: it first winds the spark back so the
    // torque fades without a jolt (the burble of a lift-off), and only after most of a second cuts the fuel. It gives the
    // fuel back about a thousand rpm above idle, early enough for the air in the intake to catch it, or as soon as the pedal moves.
    if (e->s_thr < 0.02f) e->closed_t += dtc; else e->closed_t = 0;
    if (e->closed_t > 0.7f && rpm > itarget + 1400 && !s->carburettor && e->pop_timer <= 0) e->overrun_cut = 1;
    if (e->s_thr >= 0.02f || rpm < itarget + 1000 || s->carburettor) e->overrun_cut = 0;
    if (e->overrun_cut) e->fuel_cut = 1;
    // The wind-back belongs to the moment before the cut only: with the fuel off it has nothing to do, and when the fuel
    // comes back near idle the spark must be ready to catch the engine.
    float want_ret = (e->closed_t > 0.05f && e->closed_t < 0.75f && !e->overrun_cut && rpm > itarget + 1400 && !s->carburettor)
                   ? 24.0f * e->closed_t / 0.7f : 0.0f;
    if (want_ret > 24.0f) want_ret = 24.0f;
    e->decel_retard += (want_ret - e->decel_retard) * (1 - expf(-dtc / (want_ret > e->decel_retard ? 0.08f : 0.02f)));
    // During the crackle the computer opens the throttle a little, so the late burns have air: a few times the idle air,
    // not more, or when the crackle ends near idle the cylinders get their fuel back with the intake full and the engine surges.
    { float pf_ = 4 * (e->idle_air > 0.001f ? e->idle_air : 0.001f); if (e->pop_timer > 0 && e->thr_area_frac < pf_) e->thr_area_frac = pf_; }
    // The throttle never shuts completely: its stop, and the computer holding a little air in while the engine runs down from
    // speed (the dashpot), keep gas moving through the cylinders. Without it they would only breathe their own exhaust.
    // It matters only while the fuel is cut, when the air makes no torque; once the fuel is back the idle control has the air.
    // The amount is the engine's own idle air, which the computer learns while it idles.
    if (fabsf(rpm - itarget) < 0.1f * itarget && e->s_thr < 0.02f && e->c_ign) e->idle_air += (e->thr_area_frac - e->idle_air) * dtc / 2.0f;
    { float floor_ = e->overrun_cut ? 0.7f * (e->idle_air > 0 ? e->idle_air : 0.002f) : 0.0f; if (e->c_ign && e->thr_area_frac < floor_) e->thr_area_frac = floor_; }
    // boost control
    if (e->has_turbo) {
        float boost = e->nodes[e->turbo.comp_to].p - PATM, wg = (boost - e->turbo.wastegate_pa) / 12000.0f; if (wg < 0) wg = 0; if (wg > 1) wg = 1;
        e->wg_open += (wg - e->wg_open) * (1 - expf(-dtc / 0.02f));
        float pl = -1; for (int i = 0; i < e->ovalve0; i++) if (e->orif[i].kind == ES_ORIFICE_THROTTLE) { pl = e->nodes[e->orif[i].b].p; break; }
        float bov = (e->s_thr < 0.05f && pl > 0 && e->nodes[e->turbo.comp_to].p > pl + 25000 && boost > 15000) ? 1.0f : 0.0f;
        e->bov_open += (bov - e->bov_open) * (1 - expf(-dtc / (bov > e->bov_open ? 0.004f : 0.05f)));
    }
    // supercharger bypass: held open off boost so the blower idles, shut as the pedal goes down
    if (e->has_sc) { float want = 1 - (e->s_thr - 0.15f) / 0.35f; if (want < 0) want = 0; if (want > 1) want = 1;
        e->byp_open += (want - e->byp_open) * (1 - expf(-dtc / 0.06f)); }
    for (int i = 0; i < e->npipes; i++) if (e->pipes[i].kind == ES_PIPE_LINEAR) wg_control(e, &e->pipes[i], dtc);
    if (e->dbg_dump > 0 && e->step_count == e->dbg_dump) {
        for (int i = 0; i < e->npipes; i++) { Pipe *P = &e->pipes[i]; if (!P->exh) continue; int im = 2 + P->n / 2; float um = P->mo[im] / P->r[im], pm = GM1 * (P->e[im] - 0.5f * P->mo[im] * um);
            fprintf(stderr, "DUMP pipe %d n %d T %.0f p %.0f u %.2f U %.3f urms %.3g uL %.3g pprev %.3g fresh %.3f fuel %.4f burn %.4f nfac %.3f nz %.3g klin %.3g q %.4g qp %.4g\n", i, P->n, pm / (P->r[im] * RG), pm, um, P->U, P->urms, P->uL, P->pprev, P->fresh, P->fuel, P->burn_t, P->nfac, P->nz, P->klin, P->q_now, P->q_prev); }
        for (int i = 0; i < e->nnodes; i++) { Node *n = &e->nodes[i]; if (!e->exh_node[i]) continue;
            fprintf(stderr, "DUMP node %d V %.3g p %.0f T %.0f fresh %.3f fuel %.4f burning %.4f\n", i, n->V, n->p, n->T, n->fresh, n->fuel, n->burning_); }
    }
    if (e->dbg_trace && e->step_count % (int)(e->cfg.solver_rate * 0.02f) == 0) {
        Node *c0 = &e->nodes[e->cyl0];
        { float tmax = 0; int burning = 0, hot = -1; for (int i = 0; i < e->npipes; i++) { Pipe *P = &e->pipes[i]; if (!P->exh || P->kind != ES_PIPE_NONLINEAR) continue;
            int im = 2 + P->n / 2; float um = P->mo[im] / P->r[im], T = GM1 * (P->e[im] - 0.5f * P->mo[im] * um) / (P->r[im] * RG); if (T > tmax) { tmax = T; hot = i; } if (P->burn_t > 0) burning++; }
          fprintf(stderr, "pipes hottest %d at %.0f K (fuel %.4f fresh %.3f) burning %d  ", hot, tmax, hot >= 0 ? e->pipes[hot].fuel : 0, hot >= 0 ? e->pipes[hot].fresh : 0, burning); }
        fprintf(stderr, "outlets"); for (int k = 0; k < e->noutlets && k < 16; k++) fprintf(stderr, " %.1f", 10 * log10f(e->dbg_orms[k] + 1e-20f)); fprintf(stderr, " ");
        fprintf(stderr, "src"); for (int k = 0; k < e->nsrc && k < 16; k++) fprintf(stderr, " %.1f", 10 * log10f(e->dbg_rms[k] + 1e-20f)); fprintf(stderr, " mix %.2f %.2f %.2f %.2f  ", e->s_mix[0], e->s_mix[1], e->s_mix[2], e->s_mix[3]);
        for (int i = 0; i < e->npipes; i++) { Pipe *P = &e->pipes[i]; if (P->to_outlet < 0 || !P->exh) continue; int c = P->n + 1;
            float u = P->mo[c] / P->r[c], pc = GM1 * (P->e[c] - 0.5f * P->mo[c] * u);
            fprintf(stderr, "tail%d uL %.3g pprev %.3g end u %.1f p %.0f T %.0f q %.3g U %.2f urms %.3g nfac %.2f n %d  ", i, P->uL, P->pprev, u, pc, pc / (P->r[c] * RG), P->q_now, P->U, P->urms, P->nfac, P->n); }
        { double inv = 0, mo_in = 0, mo_ex = 0; for (int i = 0; i < e->nnodes; i++) if (!e->nodes[i].fixed) inv += e->nodes[i].m;
          for (int i = 0; i < e->npipes; i++) { Pipe *P = &e->pipes[i]; if (P->kind == ES_PIPE_NONLINEAR) for (int c = 2; c < P->n + 2; c++) inv += P->r[c] * P->area * P->dx; else inv += P->rho * P->area * P->len;
            if (P->to_outlet >= 0) { if (e->outlets[P->to_outlet].source == ES_SRC_INTAKE) mo_in += P->mout; else mo_ex += P->mout; } }
          for (int i = 0; i < e->npipes; i++) { Pipe *P = &e->pipes[i]; if (P->kind != ES_PIPE_NONLINEAR && P->to_outlet < 0) fprintf(stderr, "lin%d in %.6f out %.6f Pm %.0f Tm %.0f rho %.3f ", i, P->mL, P->mR, P->Pm, P->Tm, P->rho); }
          fprintf(stderr, "Tivc %.0f pivc %.0f kint %.2f kr %.1f ", e->cyl[0].T_ivc, e->cyl[0].p_ivc, e->cyl[0].knock_int, e->cyl[0].kr); fprintf(stderr, "mass held %.6f out-at-inlets %.6f out-at-tails %.6f thr %.6f ivalve %.6f evalve %.6f ", inv, mo_in, mo_ex, e->m_thr, e->m_ivalve, e->m_evalve); }
        fprintf(stderr, "nodesrms"); for (int k = 0; k < e->nuser; k++) fprintf(stderr, " %.0f", sqrtf(e->dbg_pv[k] > 0 ? e->dbg_pv[k] : 0)); fprintf(stderr, " ");
        { int ni = 0; float fumax = 0, tmax = 0; for (int i = 0; i < e->npipes; i++) { Pipe *P = &e->pipes[i]; ni += P->nign; if (P->kind == ES_PIPE_NONLINEAR && P->exh) for (int c = 2; c < P->n + 2; c++) { if (P->cu[c] > fumax) fumax = P->cu[c]; float u = P->mo[c] / P->r[c], T = GM1 * (P->e[c] - 0.5f * P->mo[c] * u) / (P->r[c] * RG); if (T > tmax) tmax = T; } }
          fprintf(stderr, "ign %d fuelmax %.4f Tmax %.0f ", ni, fumax, tmax); }
        fprintf(stderr, "clutch %.2f tcl %.0f gear %d gbw %.1f wheel %.1f ", e->c_clutch, e->clutch_torque_now, e->c_gear, e->gb_w, e->wheel_w);
        fprintf(stderr, "backstops %d ", e->backstops);
        fprintf(stderr, "lim env %.3g gain %.3g  ", e->lim_env, e->lim_gain); fprintf(stderr, "tr %.2f rpm %.0f cut %d ovr %d pop %.2f ret %.1f thr %.4f idle_int %.4f trim %+.3f cyl0 fresh %.2f fuel %.4f q %.0f film %.2e map %.2f\n",
                e->step_count * e->dt, rpm, e->fuel_cut, e->overrun_cut, e->pop_timer, e->decel_retard, e->thr_area_frac, e->idle_int, e->lam_trim[0],
                c0->fresh, c0->fuel, e->cyl[0].qtot, e->cyl[0].film, e->nodes[e->orif[0].b].p / PATM);
    }
    if (getenv("ES_DEBUG") && e->step_count % (int)e->cfg.solver_rate == 0) {
        float thr = 0; for (int i = 0; i < e->ovalve0; i++) if (e->orif[i].kind == ES_ORIFICE_THROTTLE) thr += e->orif[i].mdot;
        float valve_in = 0; for (int c = 0; c < s->cylinders; c++) valve_in += e->orif[e->ovalve0 + 2 * c].mdot;
        fprintf(stderr, "dbg rpm %.0f idle_frac %.5f integ %.5f throttle mdot %.2f g/s, plenum p %.2f fresh %.2f, cyl0 fresh %.2f, valves-in now %.2f g/s\n", rpm, e->thr_area_frac, e->idle_int, thr * 1000,
                e->nodes[e->orif[0].b].p / 1e5, e->nodes[e->orif[0].b].fresh, e->nodes[e->cyl0].fresh, valve_in * 1000);
    }
    if (e->torque_n > (int)(e->cfg.solver_rate * 0.1f)) { e->torque_avg += 0.5f * (e->torque_acc / e->torque_n - e->torque_avg); e->torque_acc = 0; e->torque_n = 0; }
}

// ================================================================ radiation to the Listening position
static void update_geometry(ESEngine *e) {
    float lx = e->lis[0], ly = e->lis[1], lz = e->lis[2];
    float dx = -lx, dy = -ly, n = sqrtf(dx * dx + dy * dy); if (n < 1e-3f) { dx = 1; dy = 0; n = 1; }
    dx /= n; dy /= n;                                   // facing the car; the ears lie across that
    for (int j = 0; j < 2; j++) { float sg = j == 0 ? 1.0f : -1.0f; e->ear[j][0] = lx - sg * dy * 0.09f; e->ear[j][1] = ly + sg * dx * 0.09f; e->ear[j][2] = lz; }
    float hl = 0.5f * e->car.length, hw = 0.5f * e->car.width, fs = e->cfg.output_rate;
    for (int k = 0; k < e->nsrc; k++) {
        Source *S = &e->src[k];
        if (S->da[0] == 0) { S->da[0] = S->da[1] = 1; S->hk[0] = S->hk[1] = 1; }
        for (int j = 0; j < 2; j++) {
            float ex = e->ear[j][0], ey = e->ear[j][1], ez = e->ear[j][2];
            float rx = ex - S->pos[0], ry = ey - S->pos[1];
            float r1 = sqrtf(rx * rx + ry * ry + (ez - S->pos[2]) * (ez - S->pos[2])), r2 = sqrtf(rx * rx + ry * ry + (ez + S->pos[2]) * (ez + S->pos[2]));
            if (r1 < 0.3f) r1 = 0.3f; if (r2 < 0.3f) r2 = 0.3f;
            S->dt_[j][0] = r1 / C_ATM * fs + 2; S->dt_[j][1] = r2 / C_ATM * fs + 2; S->gt_[j][0] = 1 / r1; S->gt_[j][1] = (e->c_road ? 0.92f : 0.0f) / r2;
            // how much of the straight path runs through the car body, seen from above
            float t0 = 0, t1 = 1; int hit = 1; float p[4] = {-rx, rx, -ry, ry}, q[4] = {S->pos[0] + hl, hl - S->pos[0], S->pos[1] + hw, hw - S->pos[1]};
            for (int a = 0; a < 4 && hit; a++) { if (fabsf(p[a]) < 1e-6f) { if (q[a] < 0) hit = 0; } else { float t = q[a] / p[a]; if (p[a] < 0) { if (t > t1) hit = 0; else if (t > t0) t0 = t; } else { if (t < t0) hit = 0; else if (t < t1) t1 = t; } } }
            float inside = hit && t1 > t0 ? (t1 - t0) * sqrtf(rx * rx + ry * ry) : 0;
            float sh = (inside - 0.25f) / 1.2f; if (sh < 0) sh = 0; if (sh > 1) sh = 1; if (ez > 1.9f) sh *= 0.5f;
            S->sht[j] = sh;
            // An open pipe beams its high frequencies along its axis: off to the side, they fall away above about c / (2 a sin angle).
            float da = 1.0f;
            if (S->rad > 0) { float rr = sqrtf(rx * rx + ry * ry + (ez - S->pos[2]) * (ez - S->pos[2])) + 1e-6f, cosang = (rx * S->axis[0] + ry * S->axis[1]) / rr;
                float sinang = sqrtf(1 - cosang * cosang > 0 ? 1 - cosang * cosang : 0) + (cosang < 0 ? -cosang : 0), fc = 0.6f * C_ATM / (S->rad * (sinang + 0.08f));
                if (fc < 20000) { float x = 2 * PI_F * fc / fs; da = x / (1 + x); } }
            S->da[j] = da;
            // By ear, the head shades the far ear from the highs. A microphone has no head.
            float hx = e->ear[j][0] - lx, hy = e->ear[j][1] - ly, hn = sqrtf(hx * hx + hy * hy) + 1e-6f, sn = sqrtf(rx * rx + ry * ry) + 1e-6f;
            float toward = -(hx * rx + hy * ry) / (hn * sn);                 // +1: the source is on this ear's side
            S->hk[j] = e->c_mic ? 1.0f : 0.72f + 0.28f * toward;
        }
    }
}

static inline float softclip(float x) { float a = fabsf(x); if (a < 0.7f) return x; float y = 0.7f + 0.3f * tanhf((a - 0.7f) / 0.3f); return x < 0 ? -y : y; }

// One output sample: every source's strength goes into its delay line and is read out at each ear, direct and via the road.
static void radiate(ESEngine *e, float *L, float *R) {
    float out[2] = {0, 0}; int w = e->radw;
    for (int k = 0; k < e->nsrc; k++) {
        Source *S = &e->src[k]; float mixg = e->s_mix[S->kind];
        S->buf[w] = S->sig * mixg;
        if (e->dbg_trace && k < 16) e->dbg_rms[k] += 0.0005f * (S->sig * S->sig - e->dbg_rms[k]);
        for (int j = 0; j < 2; j++) {
            float y = 0;
            for (int q = 0; q < 2; q++) {
                S->d[j][q] += 0.002f * (S->dt_[j][q] - S->d[j][q]); S->g[j][q] += 0.002f * (S->gt_[j][q] - S->g[j][q]);
                float pos = (float)w - S->d[j][q]; int i0 = (int)floorf(pos); float f = pos - i0;
                float a = S->buf[i0 & (RAD_N - 1)], b = S->buf[(i0 + 1) & (RAD_N - 1)], v = S->g[j][q] * (a + f * (b - a));
                if (q == 1) { S->ilp[j] += 0.35f * (v - S->ilp[j]); v = 0.5f * v + 0.5f * S->ilp[j]; }   // the road scatters short waves
                y += v;
            }
            S->sh[j] += 0.002f * (S->sht[j] - S->sh[j]);
            S->dlp[j] += S->da[j] * (y - S->dlp[j]); y = S->dlp[j];                       // off the pipe's axis
            S->hlp[j] += 0.18f * (y - S->hlp[j]); y = S->hlp[j] + S->hk[j] * (y - S->hlp[j]);   // the head's shadow above about 1.5 kHz
            S->lp[j] += 0.075f * (y - S->lp[j]);                    // what bends round the body: mostly low frequencies
            out[j] += (1 - S->sh[j]) * y + S->sh[j] * 0.7f * S->lp[j];
        }
    }
    e->radw = (w + 1) & (RAD_N - 1);
    float g = e->s_mix[3] * (1.0f / 6.0f);                           // 6 Pa (110 dB SPL) is full scale at master 1
    // A limiter, as a recorder would have: loud engines are turned down smoothly instead of being clipped.
    float l = out[0] * g, r = out[1] * g, pk = fabsf(l) > fabsf(r) ? fabsf(l) : fabsf(r);
    e->lim_env += (pk > e->lim_env ? 0.02f : 3.0e-5f) * (pk - e->lim_env);
    float want = e->lim_env > 0.6f ? 0.6f / e->lim_env : 1.0f;
    e->lim_gain += (want < e->lim_gain ? 0.02f : 1.0e-4f) * (want - e->lim_gain);
    l *= e->lim_gain; r *= e->lim_gain;
    if (e->c_mic) {
        // What a phone or camera would record: one small microphone that hears no deep bass, an automatic level
        // control that pulls quiet moments up and loud ones down, and a hard ceiling it runs into.
        float m = 0.5f * (l + r) * 4.0f;
        float h1 = m - e->mic_hp[0]; e->mic_hp[0] += 0.0131f * h1;          // high-pass near 100 Hz, twice: real clips vary from
        float h2 = h1 - e->mic_hp[1]; e->mic_hp[1] += 0.0131f * h2;          // keeping 50 Hz to keeping nothing below 150 Hz
        float a = fabsf(h2); e->mic_env += (a > e->mic_env ? 0.01f : 4.0e-5f) * (a - e->mic_env);
        float want = 0.40f / (e->mic_env + 0.004f); if (want > 24.0f) want = 24.0f;
        e->mic_gain += (want < e->mic_gain ? 0.004f : 1.5e-5f) * (want - e->mic_gain);
        e->mic_hp[3] += 0.35f * (h2 - e->mic_hp[3]); h2 += 1.0f * (h2 - e->mic_hp[3]);   // small microphones are brighter above a few kHz
        float y = tanhf(h2 * e->mic_gain * 1.6f) * 0.85f;                    // loud moments overload it
        e->mic_lp += 0.72f * (y - e->mic_lp); e->mic_hp[2] += 0.72f * (e->mic_lp - e->mic_hp[2]);   // the top octave fades
        l = r = e->mic_hp[2];
    }
    *L = softclip(l); *R = softclip(r);
}

static void mechanical_sample(ESEngine *e, Source *S) {
    ESMechSpec *m = &e->mech; float x0 = e->mexc[0] * m->combustion_level * 2.0e-3f, x1 = e->mexc[1] * m->slap_level * 5.0e-2f, x2 = e->mexc[2] * m->valve_level * 1.0f;
    e->mexc[0] = e->mexc[1] = e->mexc[2] = 0;
    float y = 0;
    for (int k = 0; k < m->modes; k++) { Mode *M = &e->modes[k]; float in = M->gain[0] * x0 + M->gain[1] * x1 + M->gain[2] * x2;
        float v = M->b0 * in - M->a1 * M->z1 - M->a2 * M->z2; M->z2 = M->z1; M->z1 = v; y += v - M->z2; }
    { Mode *K = &e->kmode; float v = K->b0 * e->kexc - K->a1 * K->z1 - K->a2 * K->z2; K->z2 = K->z1; K->z1 = v; y += v; e->kexc = 0; }
    if (m->fan_level > 0 && m->fan_blades > 0) {
        float wf = e->omega * m->fan_ratio, n = rng_normal(&e->mrng);
        e->fan_phase += wf * m->fan_blades / e->cfg.output_rate; if (e->fan_phase > 2 * PI_F) e->fan_phase -= 2 * PI_F;
        e->fan_lp += 0.12f * (n - e->fan_lp);
        float lev = wf * wf * 1.2e-5f;                               // fan and belt-driven noise grows quickly with speed
        y += m->fan_level * lev * (0.25f * sinf(e->fan_phase) * (1 + 0.3f * e->fan_lp) + 1.3f * e->fan_lp + 0.12f * n);
    }
    {   // three all-pass stages and a decaying echo: about 30 ms of tail
        int w = e->apw; float x = y, d, v;
        d = e->ap1[(w - 113) & 127]; v = x + 0.6f * d; e->ap1[w & 127] = v; x = d - 0.6f * v;
        d = e->ap2[(w - 337) & 511]; v = x + 0.6f * d; e->ap2[w & 511] = v; x = d - 0.6f * v;
        d = e->ap3[(w - 709) & 1023]; v = x + 0.6f * d; e->ap3[w & 1023] = v; x = d - 0.6f * v;
        d = e->comb[(w - 1201) & 2047]; v = x + 0.45f * d; e->comb[w & 2047] = v;
        e->apw = w + 1; y = 0.7f * y + 0.5f * v;
    }
    if (e->has_sc && e->sc.whine_level > 0) {
        // The rotor case: the pocket pulses ring the case and the gears driving the rotors mesh at their own rate.
        float wr = e->omega * e->sc.drive_ratio, ph = 2 * e->sc.lobes * e->sc_phase, dpb = e->sc_dp > 0 ? e->sc_dp / 1e5f : 0;
        float lev = e->sc.whine_level * (wr / 1000.0f) * (wr / 1000.0f) * (0.05f + 0.6f * dpb), n = rng_normal(&e->mrng);
        y += lev * (sinf(ph) * (1 + 0.15f * n) + 0.4f * sinf(2 * ph + 0.5f) + 0.15f * sinf(ph * 1.5f));
    }
    if (e->c_start && e->omega < 44.0f) {
        // The starter: its pinion on the ring gear whines at the tooth-passing rate, rising and falling as each
        // cylinder comes up on compression and slows the crank.
        float teeth = m->starter_teeth > 0 ? m->starter_teeth : 120.0f;
        e->start_phase += e->omega * teeth / e->cfg.output_rate; if (e->start_phase > 2 * PI_F) e->start_phase -= 2 * PI_F;
        float amp = 0.35f + 0.012f * e->omega, n = rng_normal(&e->mrng);
        y += amp * (sinf(e->start_phase) + 0.5f * sinf(2 * e->start_phase + 0.7f) + 0.25f * sinf(3 * e->start_phase) + 0.25f * n);
    }
    if (e->c_gear >= 1 && e->c_gear <= e->car.gears) {
        // Gear whine: the teeth of the gear pair in mesh and of the final-drive pinion each pass at their own rate, louder
        // under load. The input shaft turns with the gearbox's output times the gear ratio; a 23-tooth input gear and an
        // 11-tooth pinion are typical. Each mesh is a tone with its harmonic, wavering a little as the teeth do.
        float ratio = e->car.ratio[e->c_gear - 1], wout = e->gb_w * e->car.final_drive, fs = e->cfg.output_rate;
        float load = e->car.clutch_torque > 0 ? fabsf(e->clutch_torque_now) / e->car.clutch_torque : 0; if (load > 1) load = 1;
        float lev = 0.02f * (0.25f + load) * (wout * ratio / 300.0f);
        e->gw_ph[0] += wout * ratio * 23.0f / fs * (1 + 0.002f * rng_normal(&e->mrng)); e->gw_ph[1] += wout * 11.0f / fs * (1 + 0.002f * rng_normal(&e->mrng));
        for (int k = 0; k < 2; k++) if (e->gw_ph[k] > 2 * PI_F) e->gw_ph[k] -= 2 * PI_F;
        y += lev * (sinf(e->gw_ph[0]) + 0.35f * sinf(2 * e->gw_ph[0]) + 0.6f * sinf(e->gw_ph[1]) + 0.2f * sinf(2 * e->gw_ph[1]));
    }
    float a = 2 * PI_F * (m->bay_lowpass_hz > 100 ? m->bay_lowpass_hz : 2500.0f) / e->cfg.output_rate; a = a / (1 + a);
    S->bay_lp += a * (y - S->bay_lp);
    S->sig = S->bay_lp;
}

// Tyres on the road: a broad roar around 1 kHz that grows quickly with speed (about 70 dB(A) at 7.5 m at 50 km/h).
static void tyre_sample(ESEngine *e, Source *S) {
    float v = e->vspeed; if (v < 0.5f) { S->sig = 0; return; }
    float n = rng_normal(&e->trng);
    e->tyre_bp[0] += 0.22f * (n - e->tyre_bp[0]);                    // low-pass near 1.7 kHz
    e->tyre_bp[1] += 0.05f * (e->tyre_bp[0] - e->tyre_bp[1]);        // take away what lies below about 400 Hz
    float band = e->tyre_bp[0] - e->tyre_bp[1], x = v / 13.9f;
    S->sig = 0.9f * band * x * sqrtf(x) * (e->car.mass > 600 ? 1.0f : 0.5f);
    // The air tearing past the body: broadband, centred lower than the tyres, its power growing with the sixth power of speed,
    // so it overtakes the tyres above about 150 km/h.
    float na = rng_normal(&e->trng);
    e->aero_bp[0] += 0.06f * (na - e->aero_bp[0]); e->aero_bp[1] += 0.012f * (e->aero_bp[0] - e->aero_bp[1]);
    float xa = v / 42.0f; S->sig += 5.0f * (e->aero_bp[0] - e->aero_bp[1]) * xa * xa * xa;
}

// ================================================================ run time
void es_render(ESEngine *e, float *left, float *right, int frames) {
    if (!e->finalized) { memset(left, 0, sizeof(float) * frames); memset(right, 0, sizeof(float) * frames); return; }
    uint64_t t0 = mach_absolute_time();
    if (e->nworkers > 0 && !atomic_load(&e->active)) { atomic_store(&e->active, 1); for (int w = 0; w < e->nworkers; w++) dispatch_semaphore_signal(e->workers[w].wake); }
    if (e->lis_seen != e->lis_version) { e->lis_seen = e->lis_version; update_geometry(e); }
    float peak = 0; int ctl_every = (int)(e->cfg.solver_rate / 1000.0f); if (ctl_every < 1) ctl_every = 1;
    for (int n = 0; n < frames; n++) {
        for (int k = 0; k < 4; k++) e->s_mix[k] += 0.002f * (e->c_mix[k] - e->s_mix[k]);
        for (int o = 0; o < e->os; o++) {
            if (e->step_count % ctl_every == 0) control_step(e, ctl_every * e->dt);
            e->step_count++;
            solver_step(e);
            if (e->dbg_trace) for (int k = 0; k < e->nuser; k++) { float pk = e->nodes[k].p; e->dbg_pm[k] += 2e-4f * (pk - e->dbg_pm[k]); e->dbg_pv[k] += 2e-4f * ((pk - e->dbg_pm[k]) * (pk - e->dbg_pm[k]) - e->dbg_pv[k]); }
            for (int k = 0; k < e->noutlets; k++) { Source *S = &e->src[k]; S->dec[S->decw] = e->outlets[k].sig; S->decw = (S->decw + 1) % DEC_TAPS;
                if (e->dbg_trace && k < 16) e->dbg_orms[k] += 0.0005f * (e->outlets[k].sig * e->outlets[k].sig - e->dbg_orms[k]); }
        }
        for (int k = 0; k < e->noutlets; k++) {
            Source *S = &e->src[k];
            if (e->os == 1) { S->sig = e->outlets[k].sig; continue; }
            float acc = 0; int idx = S->decw; for (int t = 0; t < DEC_TAPS; t++) { acc += e->dech[t] * S->dec[idx]; idx++; if (idx == DEC_TAPS) idx = 0; }
            S->sig = acc;
        }
        mechanical_sample(e, &e->src[e->tyre_src - 1]);
        tyre_sample(e, &e->src[e->tyre_src]);
        radiate(e, &left[n], &right[n]);
        float a = fabsf(left[n]) > fabsf(right[n]) ? fabsf(left[n]) : fabsf(right[n]); if (a > peak) peak = a;
    }
    // telemetry
    ESTelemetry *t = &e->tel; float rpm = e->omega * 9.5493f;
    t->rpm = rpm; t->crank_deg = e->theta * 180.0f / PI_F; t->speed_mps = e->vspeed; t->gear = e->c_gear; t->running = rpm > 300 && e->c_ign;
    t->fuel_cut = e->fuel_cut; t->throttle_eff = e->s_thr; t->torque_nm = e->torque_avg; t->power_w = e->torque_avg * e->omega;
    float man = PATM; for (int i = 0; i < e->ovalve0; i++) if (e->orif[i].kind == ES_ORIFICE_THROTTLE) { man = e->nodes[e->orif[i].b].p; break; }
    if (e->has_sc) man = e->nodes[e->sc.to].p;          // the throttle is ahead of the blower: the cylinders see its outlet
    t->manifold_pa = man; t->boost_pa = e->has_turbo ? e->nodes[e->turbo.comp_to].p - PATM : e->has_sc ? e->nodes[e->sc.to].p - PATM : 0;
    t->turbo_rpm = e->has_turbo ? e->turbo_w * 9.5493f : e->has_sc ? e->omega * e->sc.drive_ratio * 9.5493f : 0;
    t->surge = e->surge_lp > 1 ? 1 : e->surge_lp;
    t->exhaust_temp_k = e->nodes[e->port_ex0].T; t->peak = peak;
    for (int c = 0; c < e->spec.cylinders; c++) t->cyl_pressure[c] = e->nodes[e->cyl0 + c].p;
    double el = (double)(mach_absolute_time() - t0) * e->tb.numer / e->tb.denom * 1e-9, au = frames / (double)e->cfg.output_rate;
    e->load_lp += 0.1f * ((float)(el / au) - e->load_lp); t->cpu_load = e->load_lp;
}

// ---------------------------------------------------------------- the simulation on its own thread
static void *gen_main(void *arg) {
    ESEngine *e = arg; float l[128], r[128];
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    while (atomic_load(&e->gen_run)) {
        unsigned fill = atomic_load(&e->ring_w) - atomic_load(&e->ring_r_);
        if ((int)fill < e->gen_target) {
            es_render(e, l, r, 128);
            unsigned w = atomic_load(&e->ring_w);
            for (int i = 0; i < 128; i++) { e->ring_l[(w + i) & (RING_N - 1)] = l[i]; e->ring_r[(w + i) & (RING_N - 1)] = r[i]; }
            atomic_store(&e->ring_w, w + 128);
        } else { atomic_store(&e->active, 0); usleep(400); }
    }
    atomic_store(&e->active, 0);
    return NULL;
}
void es_start(ESEngine *e, int ahead_frames) {
    if (!e->finalized || atomic_load(&e->gen_run)) return;
    if (!e->ring_l) { e->ring_l = calloc(RING_N, sizeof(float)); e->ring_r = calloc(RING_N, sizeof(float)); }
    e->gen_target = ahead_frames < 256 ? 256 : ahead_frames > RING_N / 2 ? RING_N / 2 : ahead_frames;
    atomic_store(&e->gen_run, 1); pthread_create(&e->gen, NULL, gen_main, e);
}
void es_stop(ESEngine *e) { if (atomic_load(&e->gen_run)) { atomic_store(&e->gen_run, 0); pthread_join(e->gen, NULL); } }
int es_read(ESEngine *e, float *left, float *right, int frames) {
    unsigned r = atomic_load(&e->ring_r_), avail = atomic_load(&e->ring_w) - r; int m = frames < (int)avail ? frames : (int)avail;
    for (int i = 0; i < m; i++) { left[i] = e->ring_l[(r + i) & (RING_N - 1)]; right[i] = e->ring_r[(r + i) & (RING_N - 1)]; }
    for (int i = m; i < frames; i++) { left[i] = 0; right[i] = 0; }
    atomic_store(&e->ring_r_, r + m); if (m < frames) e->underruns++;
    return m;
}

void es_set_throttle(ESEngine *e, float v) { e->c_thr = v < 0 ? 0 : v > 1 ? 1 : v; }
void es_set_clutch(ESEngine *e, float v) { e->c_clutch = v < 0 ? 0 : v > 1 ? 1 : v; }
void es_set_brake(ESEngine *e, float v) { e->c_brake = v < 0 ? 0 : v > 1 ? 1 : v; }
void es_set_gear(ESEngine *e, int g) { e->c_gear = g < 0 ? 0 : g > e->car.gears ? e->car.gears : g; }
void es_set_ignition(ESEngine *e, int on) { e->c_ign = on; }
void es_set_starter(ESEngine *e, int on) { e->c_start = on; }
void es_set_listener(ESEngine *e, float x, float y, float z) { e->lis[0] = x; e->lis[1] = y; e->lis[2] = z < 0.1f ? 0.1f : z; e->lis_version++; }
void es_set_mix(ESEngine *e, float ex, float in, float me, float master) { e->c_mix[0] = ex; e->c_mix[1] = in; e->c_mix[2] = me; e->c_mix[3] = master; }
void es_set_flow_noise(ESEngine *e, int on) { e->c_noise = on; }
void es_set_microphone(ESEngine *e, int mode) { e->c_mic = mode; e->lis_version++; }
void es_set_idle_target(ESEngine *e, float rpm) { e->idle_target = rpm; }
void es_set_road_reflection(ESEngine *e, int on) { e->c_road = on; e->lis_version++; }
void es_get_telemetry(ESEngine *e, ESTelemetry *out) { *out = e->tel; }
void es_set_spark_cut(ESEngine *e, float share) { e->c_spark_cut = share < 0 ? 0 : share > 1 ? 1 : share; }
// Development only (not in the public interface): hold the crank at a speed, as a dynamometer does. 0 lets it go.
void es_dev_dyno(ESEngine *e, float rpm) { e->dyno_rpm = rpm; }
