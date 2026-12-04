#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

// WalkPlay entries from https://eq.hangout.audio/shared/plugins/devicePEQ/usbDeviceConfig.js
typedef struct {
    unsigned bands;
    unsigned filterMask;
    bool autoGain;
} WalkPlayModel;

enum {
    WPLowShelf = 1 << 1, WPPeak = 1 << 2, WPHighShelf = 1 << 3,
    WPLowPass = 1 << 4, WPHighPass = 1 << 5
};

static const uint16_t wpVendors[] = {
    0x0104, 0x011b, 0x011d, 0x0661, 0x0663, 0x0666, 0x0762, 0x0d8c, 0x2fc6, 0x3302,
    0x34be, 0x35d8, 0x36a7, 0x373b, 0x60c1, 0x60e1, 0xb445, 0xb44d,
};

static const uint16_t wpSchemeNo11[] = {
    0x0004, 0x00c0, 0x0104, 0x0880, 0x1230, 0x1231, 0x1233, 0x1237, 0x123f, 0x1240,
    0x1241, 0x1243, 0x1244, 0x1245, 0x1248, 0x1249, 0x124a, 0x124b, 0x124c, 0x124d,
    0x124e, 0x1251, 0x1261, 0x1262, 0x1264, 0x1266, 0x1269, 0x126a, 0x126b, 0x126c,
    0x126d, 0x126e, 0x126f, 0x1272, 0x1278, 0x127a, 0x127d, 0x127e, 0x1281, 0x1282,
    0x1283, 0x1284, 0x1285, 0x1286, 0x1287, 0x1288, 0x1289, 0x128a, 0x128b, 0x128c,
    0x128d, 0x128e, 0x128f, 0x1292, 0x1293, 0x1294, 0x1295, 0x1296, 0x1297, 0x1298,
    0x1299, 0x129a, 0x129b, 0x129c, 0x129d, 0x129f, 0x12b3, 0x12c0, 0x12c1, 0x12c3,
    0x12c4, 0x12c5, 0x12c6, 0x12c8, 0x12c9, 0x12ca, 0x12cb, 0x12cc, 0x12cd, 0x12ce,
    0x12db, 0x12e9, 0x132b, 0x13a3, 0x13a4, 0x13a5, 0x13ab, 0x13c0, 0x13c1, 0x13d3,
    0x13d4, 0x13d7, 0x13d9, 0x13dc, 0x3302, 0x4302, 0x43c1, 0x43c3, 0x43d1, 0x43d5,
    0x43dc, 0x43e7, 0x51c0, 0x60d2, 0x9121, 0x9123, 0x9124, 0x9125, 0x93c0, 0x93c1,
    0x93d1, 0x98c0, 0x98c1, 0x98c2, 0x98d1, 0x98d2, 0x98d5, 0xa862, 0xc204, 0xc207,
    0xc208, 0xc209, 0xc20a, 0xc20e, 0xc20f, 0xc211, 0xc212, 0xc213, 0xc214, 0xc215,
    0xc217, 0xf806, 0xf807, 0xff01,
};

static const uint16_t wpSchemeNo16[] = {
    0x011d, 0x4301, 0x4302, 0x4304, 0x4305, 0x4306, 0x430d, 0x430e, 0x430f, 0x4312,
    0x4313, 0x4316, 0x4319, 0x4351, 0x4352, 0x4355, 0x4358, 0x4359, 0x435a, 0x435c,
    0x435d, 0x435e, 0x4360, 0x4361, 0x4363, 0x4364, 0x4366, 0x4367, 0x4380, 0x4381,
    0x4382, 0x4383, 0x4386, 0x43b1, 0x43b6, 0x43b7, 0x43b8, 0x43bc, 0x43be, 0x43bf,
    0x43c0, 0x43c2, 0x43c5, 0x43c6, 0x43c7, 0x43c8, 0x43c9, 0x43ca, 0x43cc, 0x43cd,
    0x43cf, 0x43d7, 0x43d8, 0x43da, 0x43db, 0x43de, 0x43e1, 0x43e4, 0x43e6, 0x43e8,
    0x43ec, 0x43ef, 0x98d4, 0xee10, 0xee20, 0xf808,
};

static const uint16_t wpSchemeNo15[] = {
    0x012a, 0x35d8, 0x39c1, 0x4353, 0x4357, 0x4362, 0x4370, 0x43cb, 0x43d6, 0x43d9,
    0x43df, 0x43e2, 0x43e3, 0x43ea, 0x43eb,
};

static const uint16_t wpSchemeNo13[] = {
    0x011b, 0x0123, 0x120c, 0x1320, 0x1321, 0x1326, 0x1327, 0x1328, 0x1329, 0x132a,
    0x1333, 0x13a9, 0x13ac, 0x13ae, 0x13af, 0x13b0, 0x13b1, 0x13b2, 0x13b4, 0x13b6,
    0x13b9, 0x13ba, 0x13bb, 0x13be, 0x13bf, 0x13df, 0x23c0, 0x23c1, 0x60c0, 0x60c1,
    0x60c3, 0x60d1, 0x60e1,
};

static const uint16_t wpSchemeNo17[] = {
    0x2010, 0x201d, 0x201e, 0x2030, 0x2036, 0x2038, 0x203a, 0x20e1, 0x20e2, 0x20e3,
    0x20e5, 0x20e7, 0x20e8, 0x20ea, 0x20ec, 0x20ee, 0x20ef, 0x20ff, 0x2dc1,
};

static const uint16_t wpSchemeNo18[] = {
    0x39c2, 0x39c3, 0x39c4, 0x39c6, 0x39c7, 0x39c9, 0x39cd, 0x44d1, 0x44d2, 0x44d3,
    0x44d6,
};

static const uint16_t wpSchemeNo10[] = {
    0x0881, 0x0888,
};

static const uint16_t wpSchemeNo19[] = {
    0x231e, 0x231f, 0x2320, 0x2323, 0x23e2, 0x23ee,
};

static const uint16_t wpSchemeNo20[] = {
    0x0883, 0x1323, 0x13b7,
};

static const uint16_t wpSchemeNo21[] = {
    0x0880, 0x08f2, 0x13f2, 0x3dc1, 0x3dc4, 0x3dc5, 0x3dc6, 0x3dc7,
};

#define WP_COUNT(a) (sizeof(a) / sizeof((a)[0]))
static const struct {
    const uint16_t *products;
    size_t count;
    WalkPlayModel model;
} wpSchemes[] = {
    {wpSchemeNo11, WP_COUNT(wpSchemeNo11), {8, WPPeak | WPLowShelf | WPLowPass | WPHighPass, false}},
    {wpSchemeNo16, WP_COUNT(wpSchemeNo16), {10, WPPeak | WPLowShelf | WPHighShelf, false}},
    {wpSchemeNo15, WP_COUNT(wpSchemeNo15), {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {wpSchemeNo13, WP_COUNT(wpSchemeNo13), {10, WPPeak | WPLowShelf | WPHighShelf, false}},
    {wpSchemeNo17, WP_COUNT(wpSchemeNo17), {5, WPPeak | WPLowShelf | WPHighShelf, false}},
    {wpSchemeNo18, WP_COUNT(wpSchemeNo18), {10, WPPeak | WPLowShelf | WPHighShelf, false}},
    {wpSchemeNo10, WP_COUNT(wpSchemeNo10), {8, WPPeak, false}},
    {wpSchemeNo19, WP_COUNT(wpSchemeNo19), {6, WPPeak | WPLowShelf | WPHighShelf, false}},
    {wpSchemeNo20, WP_COUNT(wpSchemeNo20), {10, WPPeak, false}},
    {wpSchemeNo21, WP_COUNT(wpSchemeNo21), {8, WPPeak, false}},
};

static const struct {
    const char *name;
    WalkPlayModel model; // A zero band count identifies another protocol.
} wpNames[] = {
    {"Protocol Max", {10, WPPeak | WPLowShelf | WPHighShelf, true}},
    {"Octave", {10, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"CS43131 HiFi Audio DSP", {8, WPPeak | WPLowShelf | WPLowPass | WPHighPass, false}},
    {"CS43198 HiFi DSP Audio", {8, WPPeak | WPLowShelf | WPLowPass | WPHighPass, true}},
    {"BGVP MX1", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"DT04", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"MD-QT-042", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"MOONDROP HiFi with PD", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"DAWN PRO 2", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"CS431XX", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"ES9039 ", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"TANCHJIM-STARGATE II", {8, WPPeak, false}},
    {"didiHiFi DSP Cable - Memory", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"ddHiFi DSP Cable - Memory", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"Dual CS43198", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"ES9039 HiFi DSP Audio", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"TRUTHEAR KEYX", {8, WPPeak | WPLowShelf | WPHighShelf, false}},
    {"Old Fashioned", {0}},
    {"FIIO FX17", {0}},
    {"Rays", {0}},
    {"Marigold", {0}},
    {"MOONDROP Marigold", {0}},
    {"FreeDSP Pro", {0}},
    {"MOONRIVER 3", {0}},
    {"FreeDSP Mini", {0}},
    {"DAWN PRO2", {0}},
    {"Echo A", {0}},
    {"AG Rays", {0}},
    {"DHA15", {0}},
    {"Deco Audio System", {0}},
    {"INN Deco75-DH Audio", {0}},
    {"ddHiFi DSP IEM - Memory", {0}},
};

static inline bool wpContainsID(const uint16_t *ids, size_t count, unsigned value) {
    for (size_t i=0; i<count; i++)
        if (ids[i]==value) return true;
    return false;
}

static inline const WalkPlayModel *walkPlayModelForUSB(unsigned vendor, unsigned product, const char *name) {
    if (!wpContainsID(wpVendors, WP_COUNT(wpVendors), vendor)) return NULL;
    for (size_t i=0; name && i<WP_COUNT(wpNames); i++) {
        if (strcmp(name, wpNames[i].name)==0)
            return wpNames[i].model.bands ? &wpNames[i].model : NULL;
    }
    // Some product IDs occur in multiple schemes. Preserve registry order.
    for (size_t i=0; i<WP_COUNT(wpSchemes); i++)
        if (wpContainsID(wpSchemes[i].products, wpSchemes[i].count, product))
            return &wpSchemes[i].model;
    return NULL;
}
#undef WP_COUNT
