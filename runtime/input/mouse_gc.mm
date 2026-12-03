// mouse_gc.mm — PHASE C : LE MOUVEMENT SOURIS A LA FREQUENCE DU PERIPHERIQUE.
//
// LE DEFAUT MESURE ([SOURIS-10S], 2026-12-03, multijoueur) : en visee le jeu
// interroge GetCursorPos 141-165 fois/s mais ne voit un mouvement que 104-115
// fois/s (~30 % de lectures identiques), alors qu'il presente 93-119 img/s. La
// source n'est donc pas la souris : c'est la POSITION DU CURSEUR DU WINDOW
// SERVER, qui ne change qu'une fois par rafraichissement d'ecran. Le mouvement
// arrive par blocs de 120 Hz melanges aux images, avec un recentrage tous les
// 220 points : d'ou la saccade ressentie alors que le compteur affiche 100+ i/s.
//
// Ici on lit les DELTAS a la frequence du peripherique et on les cumule entre
// deux lectures de GetCursorPos. Trois sources, essayees dans cet ordre :
//
//   tap      CGEventTap listen-only, kCGMouseEventDeltaX/Y — deltas dans l'espace
//            du curseur (acceleration macOS incluse), donc la sensibilite en jeu
//            ne change pas. Demande l'autorisation « Surveillance de l'entree »
//            (TCC) ; on la VERIFIE avec CGPreflightListenEventAccess() avant de
//            creer le tap, sinon on ne croit pas a une source qui ne parle pas.
//   gcmouse  GCMouse.mouseMovedHandler (GameController) — deltas BRUTS du
//            peripherique, aucun TCC. Non acceleres : on calibre l'echelle
//            points/compte et les signes en comparant, hors visee, les deltas
//            bruts au deplacement reel du curseur. Repli sans permission.
//   absolu   comportement d'avant (GetCursorPos) — si rien d'autre n'est disponible.
//
// En visee, le curseur est DISSOCIE (CGAssociateMouseAndMouseCursorPosition(false)) :
// il ne derape plus vers les bords de l'ecran, et on n'a plus besoin du warp de
// recentrage qui polluait les deltas du tap. Il est rendu a la sortie de visee,
// a la perte du premier plan, a ⌘ et a la mort du processus (atexit).
//
// Reglages : BO2_MOUSE_SOURCE=auto|tap|gcmouse|absolute
//            BO2_MOUSE_SCALE=<points/compte>  (force l'echelle GCMouse ; 0 = calibre)
//            BO2_MOUSE_INVERT_Y=1             (inverse l'axe vertical)
//
// La ligne [SOURIS-SRC] dit la source active et le debit reel du peripherique ;
// [SOURIS-10S] (user32_impl.cpp) reste le temoin cote jeu, avant/apres.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <GameController/GameController.h>
#import <QuartzCore/QuartzCore.h>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>

extern "C" int gfx_window_is_really_key(void);
extern "C" int gfx_pointer_engaged(void);

namespace {

enum : int { SRC_ABS = 0, SRC_TAP = 1, SRC_GC = 2 };

std::atomic<int>      g_source{SRC_ABS};
std::atomic<bool>     g_started{false};
std::atomic<bool>     g_capture{false};
std::atomic<bool>     g_tap_live{false};
std::atomic<bool>     g_gc_live{false};
std::atomic<bool>     g_gc_ready{false};

// Deltas cumules depuis la derniere lecture. Tap : points entiers, signe
// Quartz (y vers le bas, comme lParam). GCMouse : comptes bruts en millièmes.
std::atomic<int64_t>  g_tap_dx{0}, g_tap_dy{0};
std::atomic<int64_t>  g_raw_x{0}, g_raw_y{0};
std::atomic<uint64_t> g_ev_tap{0}, g_ev_gc{0};
std::atomic<uint64_t> g_tap_zero{0};    // evenements tap consecutifs a delta nul en capture
std::atomic<int>      g_tap_disabled{0};

double g_force_scale = 0.0;      // BO2_MOUSE_SCALE ; 0 = calibre
bool   g_invert_y = false;       // BO2_MOUSE_INVERT_Y
double g_scale = 0.0;            // points par compte (GCMouse)
int    g_sign_x = 1, g_sign_y = 1;

// Calibration GCMouse (fil invite uniquement).
bool   g_cal_have = false;
double g_cal_ax = 0, g_cal_ay = 0;
double g_cal_raw = 0, g_cal_cur = 0;
double g_cal_dotx = 0, g_cal_doty = 0;

CFMachPortRef g_tap_port = nullptr;

const char* src_name(int s) {
    return s == SRC_TAP ? "tap" : s == SRC_GC ? "gcmouse" : "absolu";
}

// ── le tap ────────────────────────────────────────────────────────────────────
CGEventRef tap_cb(CGEventTapProxy, CGEventType type, CGEventRef event, void*) {
    if (type == kCGEventTapDisabledByTimeout) {
        if (g_tap_port) CGEventTapEnable(g_tap_port, true);
        return event;
    }
    if (type == kCGEventTapDisabledByUserInput) {
        // TCC/secure input a retire la confiance. Reessayer ; apres trois refus,
        // ne pas rester « capture » sur une source muette (le jeu n'aurait plus de
        // camera du tout). take() rendra le curseur ; GCMouse prend le relais.
        if (g_tap_port) CGEventTapEnable(g_tap_port, true);
        if (g_tap_disabled.fetch_add(1, std::memory_order_relaxed) >= 2) {
            g_tap_live.store(false, std::memory_order_relaxed);
            if (g_gc_live.load(std::memory_order_relaxed))
                g_source.store(SRC_GC, std::memory_order_relaxed);
        }
        return event;
    }
    g_ev_tap.fetch_add(1, std::memory_order_relaxed);
    if (g_capture.load(std::memory_order_relaxed)) {
        const int64_t dx = CGEventGetIntegerValueField(event, kCGMouseEventDeltaX);
        const int64_t dy = CGEventGetIntegerValueField(event, kCGMouseEventDeltaY);
        if (dx == 0 && dy == 0) g_tap_zero.fetch_add(1, std::memory_order_relaxed);
        else                    g_tap_zero.store(0, std::memory_order_relaxed);
        g_tap_dx.fetch_add(dx, std::memory_order_relaxed);
        g_tap_dy.fetch_add(dy, std::memory_order_relaxed);
    }
    return event;
}

bool start_tap() {
    // Ne pas creer un tap qu'on n'a pas le droit d'ecouter : CGEventTapCreate
    // peut reussir puis ne jamais livrer un seul evenement.
    if (!CGPreflightListenEventAccess()) {
        fprintf(stderr, "[SOURIS-SRC] tap refusé : autorisation « Surveillance de l'entrée » absente "
                        "(Réglages Système > Confidentialité et sécurité) — repli\n");
        return false;
    }
    const CGEventMask mask = CGEventMaskBit(kCGEventMouseMoved) |
                             CGEventMaskBit(kCGEventLeftMouseDragged) |
                             CGEventMaskBit(kCGEventRightMouseDragged) |
                             CGEventMaskBit(kCGEventOtherMouseDragged);
    CFMachPortRef port = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap,
                                          kCGEventTapOptionListenOnly, mask, tap_cb, nullptr);
    if (!port) {
        fprintf(stderr, "[SOURIS-SRC] CGEventTapCreate a echoue — repli\n");
        return false;
    }
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0);
    if (!src) {
        CFRelease(port);
        fprintf(stderr, "[SOURIS-SRC] source CFRunLoop du tap impossible — repli\n");
        return false;
    }
    g_tap_port = port;
    g_tap_live.store(true, std::memory_order_relaxed);
    std::thread([port, src] {
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        CFRunLoopAddSource(rl, src, kCFRunLoopCommonModes);
        CGEventTapEnable(port, true);
        CFRunLoopRun();
    }).detach();
    fprintf(stderr, "[SOURIS-SRC] tap actif (kCGHIDEventTap, deltas curseur)\n");
    return true;
}

// ── GCMouse : deltas bruts, sans permission ───────────────────────────────────
id g_gc_obs_current = nil, g_gc_obs_connect = nil;

void gc_attach(GCMouse* m) {
    if (!m) m = [GCMouse current];
    if (!m) return;
    GCMouseInput* in = m.mouseInput;
    if (!in) return;
    in.mouseMovedHandler = ^(GCMouseInput*, float dx, float dy) {
        g_ev_gc.fetch_add(1, std::memory_order_relaxed);
        g_raw_x.fetch_add((int64_t)llround((double)dx * 1000.0), std::memory_order_relaxed);
        g_raw_y.fetch_add((int64_t)llround((double)dy * 1000.0), std::memory_order_relaxed);
    };
    g_gc_live.store(true, std::memory_order_relaxed);
}

bool start_gc() {
    if (@available(macOS 11.0, *)) {
        gc_attach([GCMouse current]);
        for (GCMouse* m in [GCMouse mice]) gc_attach(m);
        g_gc_obs_current = [[NSNotificationCenter defaultCenter]
            addObserverForName:GCMouseDidBecomeCurrentNotification object:nil
                        queue:[NSOperationQueue mainQueue]
                   usingBlock:^(NSNotification* n) { gc_attach(n.object); }];
        g_gc_obs_connect = [[NSNotificationCenter defaultCenter]
            addObserverForName:GCMouseDidConnectNotification object:nil
                        queue:[NSOperationQueue mainQueue]
                   usingBlock:^(NSNotification* n) { gc_attach(n.object); }];
        return true;
    }
    return false;
}

// Calibration hors visee : le curseur est associe, donc son deplacement reel
// (CGEventGetLocation, passe par user32) dit a quoi correspondent les comptes.
void gc_calibrate(double rawx, double rawy, double ax, double ay) {
    if (rawx == 0.0 && rawy == 0.0) return;
    if (!g_cal_have) {
        g_cal_have = true; g_cal_ax = ax; g_cal_ay = ay;
        return;
    }
    const double cx = ax - g_cal_ax, cy = ay - g_cal_ay;
    g_cal_ax = ax; g_cal_ay = ay;
    // Un recentrage du port (warp vers le centre) est un SAUT, pas un mouvement :
    // il fausserait l'echelle. On jette le bloc et on repart.
    if (fabs(cx) > 120.0 || fabs(cy) > 120.0) {
        g_cal_raw = g_cal_cur = g_cal_dotx = g_cal_doty = 0.0;
        return;
    }
    g_cal_raw += fabs(rawx) + fabs(rawy);
    g_cal_cur += fabs(cx) + fabs(cy);
    g_cal_dotx += rawx * cx;
    g_cal_doty += rawy * cy;
    if (g_cal_raw >= 400.0 && g_cal_cur >= 20.0) {
        const double sc = g_cal_cur / g_cal_raw;
        if (sc > 0.002 && sc < 2.0) {
            g_scale = sc;
            g_sign_x = g_cal_dotx < 0 ? -1 : 1;
            g_sign_y = g_cal_doty < 0 ? -1 : 1;
            g_gc_ready.store(true, std::memory_order_relaxed);
            fprintf(stderr, "[SOURIS-SRC] GCMouse calibré : %.4f points/compte, signes x=%d y=%d\n",
                    g_scale, g_sign_x, g_sign_y);
        }
        g_cal_raw = g_cal_cur = g_cal_dotx = g_cal_doty = 0.0;
    }
}

void rate_tick(int src) {
    static double t0 = 0;
    static uint64_t last = 0;
    const double now = CACurrentMediaTime();
    const uint64_t ev = src == SRC_TAP ? g_ev_tap.load(std::memory_order_relaxed)
                                       : g_ev_gc.load(std::memory_order_relaxed);
    if (t0 == 0.0) { t0 = now; last = ev; return; }
    if (now - t0 < 10.0) return;
    fprintf(stderr, "[SOURIS-SRC] %s : %.0f evenements/s%s%s\n", src_name(src),
            (double)(ev - last) / (now - t0),
            g_capture.load(std::memory_order_relaxed) ? " (capture)" : "",
            src == SRC_GC && g_gc_ready.load(std::memory_order_relaxed) ? "" : " (non pret)");
    last = ev; t0 = now;
}

}  // namespace

// ── interface, appelee depuis metal_backend.mm / user32_impl.cpp ─────────────
extern "C" void mouse_gc_start(void) {
    if (g_started.exchange(true)) return;
    const char* w = getenv("BO2_MOUSE_SOURCE");
    const char* want = w && *w ? w : "auto";
    if (const char* s = getenv("BO2_MOUSE_SCALE")) g_force_scale = atof(s);
    if (const char* s = getenv("BO2_MOUSE_INVERT_Y")) g_invert_y = atoi(s) != 0;

    bool tap_ok = false, gc_ok = false;
    if (strcmp(want, "gcmouse") != 0 && strcmp(want, "absolute") != 0) tap_ok = start_tap();
    if (strcmp(want, "tap") != 0 && strcmp(want, "absolute") != 0) gc_ok = start_gc();

    if (tap_ok)                  g_source.store(SRC_TAP);
    else if (gc_ok)              g_source.store(SRC_GC);
    else                         g_source.store(SRC_ABS);
    fprintf(stderr, "[SOURIS-SRC] source=%s (BO2_MOUSE_SOURCE=%s)%s\n",
            src_name(g_source.load()), want,
            g_source.load() == SRC_GC && !g_gc_live.load()
                ? " — en attente d'une souris, calibrage au premier mouvement" : "");
    std::atexit([] { CGAssociateMouseAndMouseCursorPosition(true); });
}

extern "C" int mouse_gc_active(void) {
    const int s = g_source.load(std::memory_order_relaxed);
    if (s == SRC_TAP) return g_tap_live.load(std::memory_order_relaxed) ? 1 : 0;
    if (s == SRC_GC)
        return g_gc_live.load(std::memory_order_relaxed) &&
               (g_gc_ready.load(std::memory_order_relaxed) || g_force_scale > 0.0) ? 1 : 0;
    return 0;
}

extern "C" int mouse_gc_captured(void) {
    return g_capture.load(std::memory_order_relaxed) ? 1 : 0;
}

extern "C" void mouse_gc_capture(int on) {
    if (!g_started.load(std::memory_order_relaxed)) return;
    const bool want = on != 0 && mouse_gc_active() != 0;
    if (g_capture.exchange(want, std::memory_order_relaxed) == want) return;
    if (want) {
        // Repartir de zero : les evenements des menus ne doivent pas sauter dans
        // la camera au premier poll de la visee.
        g_tap_dx.store(0); g_tap_dy.store(0);
        g_tap_zero.store(0); g_tap_disabled.store(0);
        g_raw_x.store(0);  g_raw_y.store(0);
        CGAssociateMouseAndMouseCursorPosition(false);
        fprintf(stderr, "[SOURIS-SRC] capture ON (%s), curseur dissocie\n",
                src_name(g_source.load()));
    } else {
        CGAssociateMouseAndMouseCursorPosition(true);
        g_tap_dx.store(0); g_tap_dy.store(0);
        g_tap_zero.store(0);
        g_raw_x.store(0);  g_raw_y.store(0);
        fprintf(stderr, "[SOURIS-SRC] capture OFF (%s), curseur rendu\n",
                src_name(g_source.load()));
    }
}

// Drain. Renvoie 1 seulement si des deltas viennent d'etre produits EN CAPTURE
// (l'appelant peut alors s'en servir comme position) ; sinon 0, apres avoir
// vide le tampon (et calibre GCMouse hors visee).
extern "C" int mouse_gc_take(double ax, double ay, int* dx, int* dy) {
    if (dx) *dx = 0;
    if (dy) *dy = 0;
    if (!g_started.load(std::memory_order_relaxed)) return 0;
    // Source morte en cours de capture (TCC retire, tap desactive) : rendre le
    // curseur et repasser en absolu, sinon la camera resterait muette.
    if (g_capture.load(std::memory_order_relaxed) && !mouse_gc_active()) mouse_gc_capture(0);
    const int src = g_source.load(std::memory_order_relaxed);
    if (src == SRC_TAP) {
        // Garde-fou : un tap autorise mais muet (TCC, dissociation qui absorbe les
        // deltas) ne doit pas laisser la camera sans mouvement. GCMouse tourne en
        // parallele : s'il voit du mouvement et pas le tap, on bascule.
        const double now = CACurrentMediaTime();
        static bool cap_prev = false;
        static double t_cap = 0;
        static uint64_t tap0 = 0, gc0 = 0;
        const bool cap = g_capture.load(std::memory_order_relaxed);
        if (cap && !cap_prev) { t_cap = now; tap0 = g_ev_tap.load(); gc0 = g_ev_gc.load(); }
        cap_prev = cap;
        if (cap) {
            const uint64_t tev = g_ev_tap.load(std::memory_order_relaxed);
            const bool silent = now - t_cap > 2.0 && tev == tap0 &&
                                g_ev_gc.load(std::memory_order_relaxed) > gc0 + 20;
            const bool zero = g_tap_zero.load(std::memory_order_relaxed) > 200;
            if (silent || zero) {
                g_tap_live.store(false, std::memory_order_relaxed);
                if (g_gc_live.load(std::memory_order_relaxed))
                    g_source.store(SRC_GC, std::memory_order_relaxed);
                mouse_gc_capture(0);
                fprintf(stderr, "[SOURIS-SRC] tap inutilisable en capture (%s) — repli %s\n",
                        zero ? "deltas nuls" : "aucun evenement", src_name(g_source.load()));
                return 0;
            }
        }
        const int64_t tx = g_tap_dx.exchange(0, std::memory_order_relaxed);
        const int64_t ty = g_tap_dy.exchange(0, std::memory_order_relaxed);
        if (!cap) return 0;
        if (dx) *dx = (int)tx;
        if (dy) *dy = (int)ty;
        rate_tick(src);
        return 1;
    }
    if (src == SRC_GC) {
        const int64_t rx = g_raw_x.exchange(0, std::memory_order_relaxed);
        const int64_t ry = g_raw_y.exchange(0, std::memory_order_relaxed);
        const double rawx = (double)rx / 1000.0, rawy = (double)ry / 1000.0;
        if (!g_capture.load(std::memory_order_relaxed)) {
            if (!g_gc_ready.load(std::memory_order_relaxed)) gc_calibrate(rawx, rawy, ax, ay);
            rate_tick(src);
            return 0;
        }
        if (!g_gc_ready.load(std::memory_order_relaxed) && g_force_scale <= 0.0) return 0;
        const double sc = g_force_scale > 0.0 ? g_force_scale : g_scale;
        if (dx) *dx = (int)llround(rawx * sc * (double)g_sign_x);
        if (dy) *dy = (int)llround(rawy * sc * (double)g_sign_y * (g_invert_y ? -1.0 : 1.0));
        rate_tick(src);
        return 1;
    }
    return 0;
}
