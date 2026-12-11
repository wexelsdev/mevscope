// Compiled at runtime with device.makeLibrary(source:), so no .metal build step is needed.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VOut {
    float4 position [[position]];
    float2 uv;
};

// Full-viewport quad as a 4-vertex triangle strip.
// uvRect = (offset.x, offset.y, scale.x, scale.y) selects the visible part of the source.
vertex VOut vs_main(uint vid [[vertex_id]], constant float4 &uvRect [[buffer(0)]]) {
    const float2 pos[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };
    float2 p = pos[vid];
    float2 base = float2((p.x + 1.0) * 0.5, 1.0 - (p.y + 1.0) * 0.5);
    VOut o;
    o.position = float4(p, 0.0, 1.0);
    o.uv = uvRect.xy + base * uvRect.zw;
    return o;
}

fragment float4 fs_linear(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return float4(tex.sample(s, in.uv).rgb, 1.0);
}

fragment float4 fs_nearest(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::nearest, address::clamp_to_edge);
    return float4(tex.sample(s, in.uv).rgb, 1.0);
}

// Textured rectangle for the cursor. r = (left, top, right, bottom) in NDC.
vertex VOut vs_rect(uint vid [[vertex_id]], constant float4 &r [[buffer(0)]]) {
    const float2 pos[4] = { float2(r.x, r.w), float2(r.z, r.w), float2(r.x, r.y), float2(r.z, r.y) };
    const float2 uvs[4] = { float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0), float2(1.0, 0.0) };
    VOut o;
    o.position = float4(pos[vid], 0.0, 1.0);
    o.uv = uvs[vid];
    return o;
}

fragment float4 fs_cursor(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return tex.sample(s, in.uv);
}

// ---------------------------------------------------------------------------------------------
// Overlay shapes from plugins: triangles with per-vertex color, positions in points.
// u = (pixels per point x, pixels per point y, drawable width, drawable height)
struct OVert { float2 pos; float4 color; };
struct OOut { float4 position [[position]]; float4 color; };

vertex OOut vs_overlay(uint vid [[vertex_id]], const device OVert *v [[buffer(0)]],
                       constant float4 &u [[buffer(1)]]) {
    float2 px = v[vid].pos * u.xy;
    OOut o;
    o.position = float4(px.x / u.z * 2.0 - 1.0, 1.0 - px.y / u.w * 2.0, 0.0, 1.0);
    o.color = v[vid].color;
    return o;
}

fragment float4 fs_overlay(OOut in [[stage_in]]) {
    return float4(in.color.rgb * in.color.a, in.color.a);   // premultiplied for the blend state
}

// ---------------------------------------------------------------------------------------------
// "pixel": sharp bilinear. Texels stay crisp squares; only a thin band at each texel edge
// (about one output pixel wide) is blended, so non-integer scales don't look uneven.
// p = (source width, source height, output-per-source scale x, scale y)
fragment float4 fs_pixel(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                         constant float4 &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 srcSize = p.xy;
    float2 scale = max(p.zw, float2(1.0));
    float2 texel = in.uv * srcSize;
    float2 fl = floor(texel);
    float2 cd = (texel - fl) - 0.5;
    float2 region = 0.5 - 0.5 / scale;
    float2 f = (cd - clamp(cd, -region, region)) * scale + 0.5;
    return float4(tex.sample(s, (fl + f) / srcSize).rgb, 1.0);
}

// ---------------------------------------------------------------------------------------------
// AMD FidelityFX Super Resolution 1.0 (FSR 1), ported from the reference algorithm
// (ffx_fsr1.h, MIT licence, (c) Advanced Micro Devices). Two passes, like in gamescope:
//   EASU — edge-adaptive spatial upsampling (12-tap, direction-aware Lanczos-like kernel)
//   RCAS — robust contrast-adaptive sharpening at output resolution

float3 fsrFetch(texture2d<float> t, int2 p, int2 maxP) {
    return t.read(uint2(clamp(p, int2(0), maxP))).rgb;
}

float fsrLuma(float3 c) { return c.g + 0.5 * (c.r + c.b); }   // luma times 2, as in EASU

void easuSet(thread float2 &dir, thread float &len, float w,
             float lA, float lB, float lC, float lD, float lE) {
    float lenX = max(abs(lD - lC), abs(lC - lB));
    float dirX = lD - lB;
    dir.x += dirX * w;
    lenX = clamp(abs(dirX) / max(lenX, 1.0 / 65536.0), 0.0, 1.0);
    lenX *= lenX;
    len += lenX * w;

    float lenY = max(abs(lE - lC), abs(lC - lA));
    float dirY = lE - lA;
    dir.y += dirY * w;
    lenY = clamp(abs(dirY) / max(lenY, 1.0 / 65536.0), 0.0, 1.0);
    lenY *= lenY;
    len += lenY * w;
}

void easuTap(thread float3 &aC, thread float &aW, float2 off, float2 dir, float2 len,
             float lob, float clp, float3 c) {
    float2 v = float2(dot(off, dir), dot(off, float2(-dir.y, dir.x)));
    v *= len;
    float d2 = min(dot(v, v), clp);
    float wB = 0.4 * d2 - 1.0;
    float wA = lob * d2 - 1.0;
    wB *= wB;
    wA *= wA;
    wB = 1.5625 * wB - 0.5625;
    float w = wB * wA;
    aC += c * w;
    aW += w;
}

// scale = input size / output size. Renders at output resolution.
fragment float4 fs_easu(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                        constant float2 &scale [[buffer(0)]]) {
    int2 maxP = int2(tex.get_width() - 1, tex.get_height() - 1);
    float2 pp = (floor(in.position.xy) + 0.5) * scale - 0.5;
    float2 fp = floor(pp);
    pp -= fp;
    int2 o = int2(fp);

    //    b c
    //  e f g h
    //  i j k l
    //    n o
    float3 bC = fsrFetch(tex, o + int2( 0, -1), maxP);
    float3 cC = fsrFetch(tex, o + int2( 1, -1), maxP);
    float3 eC = fsrFetch(tex, o + int2(-1,  0), maxP);
    float3 fC = fsrFetch(tex, o + int2( 0,  0), maxP);
    float3 gC = fsrFetch(tex, o + int2( 1,  0), maxP);
    float3 hC = fsrFetch(tex, o + int2( 2,  0), maxP);
    float3 iC = fsrFetch(tex, o + int2(-1,  1), maxP);
    float3 jC = fsrFetch(tex, o + int2( 0,  1), maxP);
    float3 kC = fsrFetch(tex, o + int2( 1,  1), maxP);
    float3 lC = fsrFetch(tex, o + int2( 2,  1), maxP);
    float3 nC = fsrFetch(tex, o + int2( 0,  2), maxP);
    float3 oC = fsrFetch(tex, o + int2( 1,  2), maxP);

    float bL = fsrLuma(bC), cL = fsrLuma(cC), eL = fsrLuma(eC), fL = fsrLuma(fC);
    float gL = fsrLuma(gC), hL = fsrLuma(hC), iL = fsrLuma(iC), jL = fsrLuma(jC);
    float kL = fsrLuma(kC), lL = fsrLuma(lC), nL = fsrLuma(nC), oL = fsrLuma(oC);

    // Direction and edge length, bilinearly weighted over the 4 nearest texels.
    float2 dir = float2(0.0);
    float len = 0.0;
    easuSet(dir, len, (1.0 - pp.x) * (1.0 - pp.y), bL, eL, fL, gL, jL);
    easuSet(dir, len,        pp.x  * (1.0 - pp.y), cL, fL, gL, hL, kL);
    easuSet(dir, len, (1.0 - pp.x) *        pp.y , fL, iL, jL, kL, nL);
    easuSet(dir, len,        pp.x  *        pp.y , gL, jL, kL, lL, oL);

    float2 dir2 = dir * dir;
    float dirR = dir2.x + dir2.y;
    bool zro = dirR < (1.0 / 32768.0);
    dirR = zro ? 1.0 : rsqrt(dirR);
    dir.x = zro ? 1.0 : dir.x;
    dir *= dirR;

    len = len * 0.5;
    len *= len;
    float stretch = dot(dir, dir) / max(abs(dir.x), abs(dir.y));
    float2 len2 = float2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
    float lob = 0.5 - 0.29 * len;
    float clp = 1.0 / lob;

    float3 min4 = min(min(fC, gC), min(jC, kC));
    float3 max4 = max(max(fC, gC), max(jC, kC));

    float3 aC = float3(0.0);
    float aW = 0.0;
    easuTap(aC, aW, float2( 0, -1) - pp, dir, len2, lob, clp, bC);
    easuTap(aC, aW, float2( 1, -1) - pp, dir, len2, lob, clp, cC);
    easuTap(aC, aW, float2(-1,  1) - pp, dir, len2, lob, clp, iC);
    easuTap(aC, aW, float2( 0,  1) - pp, dir, len2, lob, clp, jC);
    easuTap(aC, aW, float2( 0,  0) - pp, dir, len2, lob, clp, fC);
    easuTap(aC, aW, float2(-1,  0) - pp, dir, len2, lob, clp, eC);
    easuTap(aC, aW, float2( 1,  1) - pp, dir, len2, lob, clp, kC);
    easuTap(aC, aW, float2( 2,  1) - pp, dir, len2, lob, clp, lC);
    easuTap(aC, aW, float2( 2,  0) - pp, dir, len2, lob, clp, hC);
    easuTap(aC, aW, float2( 1,  0) - pp, dir, len2, lob, clp, gC);
    easuTap(aC, aW, float2( 1,  2) - pp, dir, len2, lob, clp, oC);
    easuTap(aC, aW, float2( 0,  2) - pp, dir, len2, lob, clp, nC);

    // Normalize and de-ring against the 4 nearest texels.
    return float4(min(max4, max(min4, aC / aW)), 1.0);
}

// con = exp2(-sharpness in stops); 1.0 = maximum sharpening. Same resolution in and out.
fragment float4 fs_rcas(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]],
                        constant float &con [[buffer(0)]]) {
    const float RCAS_LIMIT = 0.25 - (1.0 / 16.0);
    int2 maxP = int2(tex.get_width() - 1, tex.get_height() - 1);
    int2 p = int2(in.position.xy);

    //    b
    //  d e f
    //    h
    float3 b = fsrFetch(tex, p + int2( 0, -1), maxP);
    float3 d = fsrFetch(tex, p + int2(-1,  0), maxP);
    float3 e = fsrFetch(tex, p, maxP);
    float3 f = fsrFetch(tex, p + int2( 1,  0), maxP);
    float3 h = fsrFetch(tex, p + int2( 0,  1), maxP);

    float bL = fsrLuma(b), dL = fsrLuma(d), eL = fsrLuma(e), fL = fsrLuma(f), hL = fsrLuma(h);

    // Noise detection: soften sharpening on noisy, high-frequency areas.
    float nz = 0.25 * (bL + dL + fL + hL) - eL;
    float range = max(max(max(bL, dL), max(eL, max(fL, hL))) - min(min(bL, dL), min(eL, min(fL, hL))), 1.0 / 65536.0);
    nz = clamp(abs(nz) / range, 0.0, 1.0);
    nz = 1.0 - 0.5 * nz;

    float3 mn4 = min(min(b, d), min(f, h));
    float3 mx4 = max(max(b, d), max(f, h));
    float3 hitMin = mn4 / max(4.0 * mx4, float3(1.0 / 65536.0));
    float3 hitMax = (1.0 - mx4) / min(4.0 * mn4 - 4.0, float3(-1.0 / 65536.0));
    float3 lobeRGB = max(-hitMin, hitMax);
    float lobe = max(-RCAS_LIMIT, min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0)) * con;
    lobe *= nz;

    return float4((lobe * (b + d + h + f) + e) / (4.0 * lobe + 1.0), 1.0);
}
"""
