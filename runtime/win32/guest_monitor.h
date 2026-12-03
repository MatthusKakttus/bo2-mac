#pragma once
// 🎯 P657 — LE MONITEUR QUE VOIT L'INVITE : UN SEUL, POUR TOUTES LES API.
//
// Sous Windows, GetSystemMetrics(SM_CXSCREEN/SM_CYSCREEN), EnumDisplaySettings,
// GetMonitorInfo et IDXGIOutput::GetDesc / GetDisplayModeList decrivent LE MEME
// moniteur. Ici user32 renvoyait l'ecran reel du Mac (1680x1050 points, 16:10) et
// DXGI un 1920x1080 : le jeu prenait un aspect d'affichage de 1,6 et dessinait dans
// une fenetre 16:9 a pixels carres. Vu par le testeur : la video 1280x720 de l'intro
// couvrait toute la largeur et 648/720 de la hauteur, 0,9 = (16/10)/(16/9) — le
// dessous (menu, monde) visible dans les deux bandes.
//
// Le moniteur invite est celui que la presentation Metal reproduit : a pixels
// carres, c'est-a-dire le seul mode que DXGI annonce.
//
// 🎯 DEUX RESOLUTIONS (BO2_RENDER). Le defaut reste 1920x1080, 16:9. BO2_RENDER=1920x1200
// choisit le 16:10. Toutes les reponses Win32/DXGI et le cote Metal doivent lire CETTE
// meme valeur : le jeu tire son ASPECT du moniteur et sa TAILLE DE RENDU du mode, et
// deux reponses qui divergent reproduisent exactement le bug P657. Le choix se fait au
// demarrage (l'environnement ne change pas), d'ou une valeur figee au premier appel.
// Une valeur inconnue est refusee a voix haute et retombe sur 1080p plutot que d'etre
// a moitie supportee.
#include <cstdint>
#include <cstdio>
#include <cstring>
#include "bo2_getenv.h"

namespace guest_monitor_detail {
struct Size { uint32_t w, h; };
inline Size parse_render() {
    const char* e = bo2_getenv("BO2_RENDER");
    if (!e || !*e) return {1920, 1080};
    if (!strcmp(e, "1920x1080")) return {1920, 1080};
    if (!strcmp(e, "1920x1200")) return {1920, 1200};
    fprintf(stderr, "[MONITEUR] BO2_RENDER=\"%s\" inconnu (attendu 1920x1080 ou 1920x1200) : 1920x1080\n", e);
    return {1920, 1080};
}
// Une seule initialisation (fonction-locale statique) : la valeur, et la ligne de
// journal qui dit dans quelle fiction on tourne, sont posees une fois pour toutes.
inline Size size() {
    static const Size s = [] {
        const Size v = parse_render();
        fprintf(stderr, "[MONITEUR] resolution invitee %ux%u (BO2_RENDER)\n", v.w, v.h);
        return v;
    }();
    return s;
}
}  // namespace guest_monitor_detail

inline uint32_t guest_monitor_w() { return guest_monitor_detail::size().w; }
inline uint32_t guest_monitor_h() { return guest_monitor_detail::size().h; }
