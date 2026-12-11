#!/usr/bin/env python3
"""Generates Sources/mevscope/NISShader.swift: a Metal port of NVIDIA Image Scaling (NVScaler).

The kernel below is a hand port of NVScaler from third_party/nis/NIS_Scaler.h (SDR, no viewport,
no NV12, no texture gather, fp32). The filter coefficient tables are copied verbatim from
third_party/nis/NIS_Config.h, which scripts/fetch-nis.sh downloads.

Run from the package root:  python3 scripts/gen-nis.py
"""
import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parent.parent
config = (root / "third_party/nis/NIS_Config.h").read_text()
out = root / "Sources/mevscope/NISShader.swift"


def table(name: str) -> str:
    m = re.search(r"constexpr\s+float\s+" + name + r"\s*\[kPhaseCount\]\s*\[kFilterSize\]\s*=\s*\{(.*?)\};",
                  config, re.S)
    if not m:
        sys.exit(f"{name} not found in NIS_Config.h")
    rows = re.findall(r"\{([^{}]*)\}", m.group(1))
    if len(rows) != 64:
        sys.exit(f"{name}: expected 64 rows, got {len(rows)}")
    lines = []
    for r in rows:
        vals = [v.strip() for v in r.split(",") if v.strip()]
        if len(vals) != 8:
            sys.exit(f"{name}: expected 8 values per row, got {len(vals)}")
        lines.append("    {" + ", ".join(vals) + "},")
    return "\n".join(lines)


KERNEL = r'''
// ---------------------------------------------------------------------------------------------
// NVIDIA Image Scaling (NIS) v1.0.3 — NVScaler, ported to Metal for mevscope.
//
// The MIT License(MIT)
// Copyright(c) 2022 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
// Permission is hereby granted, free of charge, to any person obtaining a copy of this software
// and associated documentation files(the "Software"), to deal in the Software without
// restriction, including without limitation the rights to use, copy, modify, merge, publish,
// distribute, sublicense, and / or sell copies of the Software, and to permit persons to whom
// the Software is furnished to do so, subject to the following conditions: The above copyright
// notice and this permission notice shall be included in all copies or substantial portions of
// the Software. THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
// PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
// LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
// OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
// DEALINGS IN THE SOFTWARE.
//
// Port notes: SDR only, fp32, no viewport/NV12/gather variants. Filter banks are read from
// constant memory instead of being staged in threadgroup memory. 2D arrays are flattened.
// Output writes are bounds-checked (HLSL/GLSL silently drop out-of-bounds UAV writes).
// ---------------------------------------------------------------------------------------------

#define NIS_BLOCK_WIDTH 32
#define NIS_BLOCK_HEIGHT 24
#define NIS_THREAD_GROUP_SIZE 256
#define kPhaseCount 64
#define kSupportSize 6
#define kPadSize kSupportSize
#define kTilePitch (NIS_BLOCK_WIDTH + kPadSize)
#define kTileSize (kTilePitch * (NIS_BLOCK_HEIGHT + kPadSize))
#define kEdgeMapPitch (NIS_BLOCK_WIDTH + 2)
#define kEdgeMapSize (kEdgeMapPitch * (NIS_BLOCK_HEIGHT + 2))

struct NISConfig {
    float kDetectRatio;
    float kDetectThres;
    float kMinContrastRatio;
    float kRatioNorm;
    float kContrastBoost;
    float kEps;
    float kSharpStartY;
    float kSharpScaleY;
    float kSharpStrengthMin;
    float kSharpStrengthScale;
    float kSharpLimitMin;
    float kSharpLimitScale;
    float kScaleX;
    float kScaleY;
    float kDstNormX;
    float kDstNormY;
    float kSrcNormX;
    float kSrcNormY;
    uint kInputViewportOriginX;
    uint kInputViewportOriginY;
    uint kInputViewportWidth;
    uint kInputViewportHeight;
    uint kOutputViewportOriginX;
    uint kOutputViewportOriginY;
    uint kOutputViewportWidth;
    uint kOutputViewportHeight;
    float reserved0;
    float reserved1;
};

constant float nisCoefScale[64][8] = {
@COEF_SCALE@
};

constant float nisCoefUSM[64][8] = {
@COEF_USM@
};

static float nisGetY(float3 rgba) {
    return 0.2126f * rgba.x + 0.7152f * rgba.y + 0.0722f * rgba.z;
}

// p: 4x4 luma, row-major
static float4 nisGetEdgeMap(thread const float *p, int i, int j, constant NISConfig &c) {
    #define P(r, k) p[(r) * 4 + (k)]
    const float g_0 = abs(P(0 + i, 0 + j) + P(0 + i, 1 + j) + P(0 + i, 2 + j) - P(2 + i, 0 + j) - P(2 + i, 1 + j) - P(2 + i, 2 + j));
    const float g_45 = abs(P(1 + i, 0 + j) + P(0 + i, 0 + j) + P(0 + i, 1 + j) - P(2 + i, 1 + j) - P(2 + i, 2 + j) - P(1 + i, 2 + j));
    const float g_90 = abs(P(0 + i, 0 + j) + P(1 + i, 0 + j) + P(2 + i, 0 + j) - P(0 + i, 2 + j) - P(1 + i, 2 + j) - P(2 + i, 2 + j));
    const float g_135 = abs(P(1 + i, 0 + j) + P(2 + i, 0 + j) + P(2 + i, 1 + j) - P(0 + i, 1 + j) - P(0 + i, 2 + j) - P(1 + i, 2 + j));
    #undef P

    const float g_0_90_max = max(g_0, g_90);
    const float g_0_90_min = min(g_0, g_90);
    const float g_45_135_max = max(g_45, g_135);
    const float g_45_135_min = min(g_45, g_135);

    if (g_0_90_max + g_45_135_max == 0) {
        return float4(0, 0, 0, 0);
    }

    const float e_0_90 = min(g_0_90_max / (g_0_90_max + g_45_135_max), 1.0f);
    const float e_45_135 = 1.0f - e_0_90;

    const bool c_0_90 = (g_0_90_max > (g_0_90_min * c.kDetectRatio)) && (g_0_90_max > c.kDetectThres) && (g_0_90_max > g_45_135_min);
    const bool c_45_135 = (g_45_135_max > (g_45_135_min * c.kDetectRatio)) && (g_45_135_max > c.kDetectThres) && (g_45_135_max > g_0_90_min);
    const bool c_g_0_90 = g_0_90_max == g_0;
    const bool c_g_45_135 = g_45_135_max == g_45;

    const float f_e_0_90 = (c_0_90 && c_45_135) ? e_0_90 : 1.0f;
    const float f_e_45_135 = (c_0_90 && c_45_135) ? e_45_135 : 1.0f;

    const float weight_0 = (c_0_90 && c_g_0_90) ? f_e_0_90 : 0.0f;
    const float weight_90 = (c_0_90 && !c_g_0_90) ? f_e_0_90 : 0.0f;
    const float weight_45 = (c_45_135 && c_g_45_135) ? f_e_45_135 : 0.0f;
    const float weight_135 = (c_45_135 && !c_g_45_135) ? f_e_45_135 : 0.0f;

    return float4(weight_0, weight_90, weight_45, weight_135);
}

static float nisCalcLTI(float p0, float p1, float p2, float p3, float p4, float p5, int phase_index,
                        constant NISConfig &c) {
    const bool selector = (phase_index <= kPhaseCount / 2);
    float sel = selector ? p0 : p3;
    const float a_min = min(min(p1, p2), sel);
    const float a_max = max(max(p1, p2), sel);
    sel = selector ? p2 : p5;
    const float b_min = min(min(p3, p4), sel);
    const float b_max = max(max(p3, p4), sel);

    const float a_cont = a_max - a_min;
    const float b_cont = b_max - b_min;

    const float cont_ratio = max(a_cont, b_cont) / (min(a_cont, b_cont) + c.kEps);
    return (1.0f - saturate((cont_ratio - c.kMinContrastRatio) * c.kRatioNorm)) * c.kContrastBoost;
}

static float nisEvalPoly6(thread const float *pxl, int phase_int, constant NISConfig &c) {
    float y = 0.f;
    for (int i = 0; i < 6; ++i) {
        y += nisCoefScale[phase_int][i] * pxl[i];
    }
    float y_usm = 0.f;
    for (int i = 0; i < 6; ++i) {
        y_usm += nisCoefUSM[phase_int][i] * pxl[i];
    }

    // piece-wise ramp based on luma
    const float y_scale = 1.0f - saturate((y - c.kSharpStartY) * c.kSharpScaleY);
    // sharpen as a function of luma
    const float y_sharpness = y_scale * c.kSharpStrengthScale + c.kSharpStrengthMin;
    y_usm *= y_sharpness;
    // limit USM as a function of luma
    const float y_sharpness_limit = (y_scale * c.kSharpLimitScale + c.kSharpLimitMin) * y;
    y_usm = min(y_sharpness_limit, max(-y_sharpness_limit, y_usm));
    // reduce ringing
    y_usm *= nisCalcLTI(pxl[0], pxl[1], pxl[2], pxl[3], pxl[4], pxl[5], phase_int, c);

    return y + y_usm;
}

// p: 6x6 luma, row-major
static float nisFilterNormal(thread const float *p, int phase_x_frac_int, int phase_y_frac_int) {
    float h_acc = 0.0f;
    for (int j = 0; j < 6; ++j) {
        float v_acc = 0.0f;
        for (int i = 0; i < 6; ++i) {
            v_acc += p[i * 6 + j] * nisCoefScale[phase_y_frac_int][i];
        }
        h_acc += v_acc * nisCoefScale[phase_x_frac_int][j];
    }
    return h_acc;
}

static float nisAddDirFilters(thread const float *p, float phase_x_frac, float phase_y_frac,
                              int phase_x_frac_int, int phase_y_frac_int, float4 w, constant NISConfig &c) {
    #define P(r, k) p[(r) * 6 + (k)]
    float f = 0;
    if (w.x > 0.0f) {
        // 0 deg filter
        float interp0Deg[6];
        for (int i = 0; i < 6; ++i) {
            interp0Deg[i] = mix(P(i, 2), P(i, 3), phase_x_frac);
        }
        f += nisEvalPoly6(interp0Deg, phase_y_frac_int, c) * w.x;
    }
    if (w.y > 0.0f) {
        // 90 deg filter
        float interp90Deg[6];
        for (int i = 0; i < 6; ++i) {
            interp90Deg[i] = mix(P(2, i), P(3, i), phase_y_frac);
        }
        f += nisEvalPoly6(interp90Deg, phase_x_frac_int, c) * w.y;
    }
    if (w.z > 0.0f) {
        // 45 deg filter
        float pphase_b45 = 0.5f + 0.5f * (phase_x_frac - phase_y_frac);

        float temp_interp45Deg[7];
        temp_interp45Deg[1] = mix(P(2, 1), P(1, 2), pphase_b45);
        temp_interp45Deg[3] = mix(P(3, 2), P(2, 3), pphase_b45);
        temp_interp45Deg[5] = mix(P(4, 3), P(3, 4), pphase_b45);
        {
            pphase_b45 = pphase_b45 - 0.5f;
            const float a = (pphase_b45 >= 0.f) ? P(0, 2) : P(2, 0);
            const float b = (pphase_b45 >= 0.f) ? P(1, 3) : P(3, 1);
            const float cc = (pphase_b45 >= 0.f) ? P(2, 4) : P(4, 2);
            const float d = (pphase_b45 >= 0.f) ? P(3, 5) : P(5, 3);
            temp_interp45Deg[0] = mix(P(1, 1), a, abs(pphase_b45));
            temp_interp45Deg[2] = mix(P(2, 2), b, abs(pphase_b45));
            temp_interp45Deg[4] = mix(P(3, 3), cc, abs(pphase_b45));
            temp_interp45Deg[6] = mix(P(4, 4), d, abs(pphase_b45));
        }

        float interp45Deg[6];
        float pphase_p45 = phase_x_frac + phase_y_frac;
        if (pphase_p45 >= 1) {
            for (int i = 0; i < 6; i++) {
                interp45Deg[i] = temp_interp45Deg[i + 1];
            }
            pphase_p45 = pphase_p45 - 1;
        } else {
            for (int i = 0; i < 6; i++) {
                interp45Deg[i] = temp_interp45Deg[i];
            }
        }
        f += nisEvalPoly6(interp45Deg, int(pphase_p45 * 64), c) * w.z;
    }
    if (w.w > 0.0f) {
        // 135 deg filter
        float pphase_b135 = 0.5f * (phase_x_frac + phase_y_frac);

        float temp_interp135Deg[7];
        temp_interp135Deg[1] = mix(P(3, 1), P(4, 2), pphase_b135);
        temp_interp135Deg[3] = mix(P(2, 2), P(3, 3), pphase_b135);
        temp_interp135Deg[5] = mix(P(1, 3), P(2, 4), pphase_b135);
        {
            pphase_b135 = pphase_b135 - 0.5f;
            const float a = (pphase_b135 >= 0.f) ? P(5, 2) : P(3, 0);
            const float b = (pphase_b135 >= 0.f) ? P(4, 3) : P(2, 1);
            const float cc = (pphase_b135 >= 0.f) ? P(3, 4) : P(1, 2);
            const float d = (pphase_b135 >= 0.f) ? P(2, 5) : P(0, 3);
            temp_interp135Deg[0] = mix(P(4, 1), a, abs(pphase_b135));
            temp_interp135Deg[2] = mix(P(3, 2), b, abs(pphase_b135));
            temp_interp135Deg[4] = mix(P(2, 3), cc, abs(pphase_b135));
            temp_interp135Deg[6] = mix(P(1, 4), d, abs(pphase_b135));
        }

        float interp135Deg[6];
        float pphase_p135 = 1 + (phase_x_frac - phase_y_frac);
        if (pphase_p135 >= 1) {
            for (int i = 0; i < 6; ++i) {
                interp135Deg[i] = temp_interp135Deg[i + 1];
            }
            pphase_p135 = pphase_p135 - 1;
        } else {
            for (int i = 0; i < 6; ++i) {
                interp135Deg[i] = temp_interp135Deg[i];
            }
        }
        f += nisEvalPoly6(interp135Deg, int(pphase_p135 * 64), c) * w.w;
    }
    #undef P
    return f;
}

// Dispatch: threadgroups = (ceil(outW / 32), ceil(outH / 24)), 256 threads each (1D).
kernel void nis_scaler(texture2d<float, access::sample> in_texture [[texture(0)]],
                       texture2d<float, access::write> out_texture [[texture(1)]],
                       constant NISConfig &c [[buffer(0)]],
                       uint2 blockIdx [[threadgroup_position_in_grid]],
                       uint threadIdx [[thread_index_in_threadgroup]]) {
    threadgroup float shPixelsY[kTileSize];
    threadgroup float4 shEdgeMap[kEdgeMapSize];
    constexpr sampler samplerLinearClamp(filter::linear, address::clamp_to_edge, coord::normalized);

    // Range of input pixels this thread block needs.
    const int dstBlockX = int(NIS_BLOCK_WIDTH * blockIdx.x);
    const int dstBlockY = int(NIS_BLOCK_HEIGHT * blockIdx.y);

    const int srcBlockStartX = int(floor((dstBlockX + 0.5f) * c.kScaleX - 0.5f));
    const int srcBlockStartY = int(floor((dstBlockY + 0.5f) * c.kScaleY - 0.5f));
    const int srcBlockEndX = int(ceil((dstBlockX + NIS_BLOCK_WIDTH + 0.5f) * c.kScaleX - 0.5f));
    const int srcBlockEndY = int(ceil((dstBlockY + NIS_BLOCK_HEIGHT + 0.5f) * c.kScaleY - 0.5f));

    int numTilePixelsX = srcBlockEndX - srcBlockStartX + kSupportSize - 1;
    int numTilePixelsY = srcBlockEndY - srcBlockStartY + kSupportSize - 1;

    // round the load region up to an even size: it's loaded in 2x2 batches
    numTilePixelsX += numTilePixelsX & 0x1;
    numTilePixelsY += numTilePixelsY & 0x1;
    const int numTilePixels = numTilePixelsX * numTilePixelsY;

    // the same for the edge map
    const int numEdgeMapPixelsX = numTilePixelsX - kSupportSize + 2;
    const int numEdgeMapPixelsY = numTilePixelsY - kSupportSize + 2;
    const int numEdgeMapPixels = numEdgeMapPixelsX * numEdgeMapPixelsY;

    // input luma tile, in batches of 2x2 pixels
    for (uint i = threadIdx * 2; i < uint(numTilePixels) >> 1; i += NIS_THREAD_GROUP_SIZE * 2) {
        const uint py = (i / uint(numTilePixelsX)) * 2;
        const uint px = i % uint(numTilePixelsX);

        // 0.5: texel center; - (kSupportSize - 1) / 2: shift by the kernel support size
        const float kShift = 0.5f - (kSupportSize - 1) / 2;
        const float tx = (srcBlockStartX + float(px) + kShift) * c.kSrcNormX;
        const float ty = (srcBlockStartY + float(py) + kShift) * c.kSrcNormY;

        float p[2][2];
        for (int j = 0; j < 2; j++) {
            for (int k = 0; k < 2; k++) {
                const float4 px4 = in_texture.sample(samplerLinearClamp, float2(tx + k * c.kSrcNormX, ty + j * c.kSrcNormY), level(0));
                p[j][k] = nisGetY(px4.xyz);
            }
        }
        const uint idx = py * kTilePitch + px;
        shPixelsY[idx] = p[0][0];
        shPixelsY[idx + 1] = p[0][1];
        shPixelsY[idx + kTilePitch] = p[1][0];
        shPixelsY[idx + kTilePitch + 1] = p[1][1];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // edge map, in batches of 2x2 pixels
    for (uint i = threadIdx * 2; i < uint(numEdgeMapPixels) >> 1; i += NIS_THREAD_GROUP_SIZE * 2) {
        const uint py = (i / uint(numEdgeMapPixelsX)) * 2;
        const uint px = i % uint(numEdgeMapPixelsX);

        const uint edgeMapIdx = py * kEdgeMapPitch + px;
        const uint tileCornerIdx = (py + 1) * kTilePitch + px + 1;

        float p[16];
        for (int j = 0; j < 4; j++) {
            for (int k = 0; k < 4; k++) {
                p[j * 4 + k] = shPixelsY[tileCornerIdx + j * kTilePitch + k];
            }
        }
        shEdgeMap[edgeMapIdx] = nisGetEdgeMap(p, 0, 0, c);
        shEdgeMap[edgeMapIdx + 1] = nisGetEdgeMap(p, 0, 1, c);
        shEdgeMap[edgeMapIdx + kEdgeMapPitch] = nisGetEdgeMap(p, 1, 0, c);
        shEdgeMap[edgeMapIdx + kEdgeMapPitch + 1] = nisGetEdgeMap(p, 1, 1, c);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const uint outW = out_texture.get_width();
    const uint outH = out_texture.get_height();

    // output coord within the block
    const int2 pos = int2(threadIdx % uint(NIS_BLOCK_WIDTH), threadIdx / uint(NIS_BLOCK_WIDTH));
    const int dstX = dstBlockX + pos.x;
    const float srcX = (0.5f + dstX) * c.kScaleX - 0.5f;
    const int px = int(floor(srcX) - srcBlockStartX);
    const float fx = srcX - floor(srcX);
    const int fx_int = int(fx * kPhaseCount);

    for (int k = 0; k < NIS_BLOCK_WIDTH * NIS_BLOCK_HEIGHT / NIS_THREAD_GROUP_SIZE; ++k) {
        const int dstY = dstBlockY + pos.y + k * (NIS_THREAD_GROUP_SIZE / NIS_BLOCK_WIDTH);
        const float srcY = (0.5f + dstY) * c.kScaleY - 0.5f;

        const int py = int(floor(srcY) - srcBlockStartY);
        const float fy = srcY - floor(srcY);
        const int fy_int = int(fy * kPhaseCount);

        // weights for the directional filters
        const int startEdgeMapIdx = py * kEdgeMapPitch + px;
        const float4 e00 = shEdgeMap[startEdgeMapIdx];
        const float4 e01 = shEdgeMap[startEdgeMapIdx + 1];
        const float4 e10 = shEdgeMap[startEdgeMapIdx + kEdgeMapPitch];
        const float4 e11 = shEdgeMap[startEdgeMapIdx + kEdgeMapPitch + 1];
        const float4 w = mix(mix(e00, e01, fx), mix(e10, e11, fx), fy);

        // 6x6 support
        const int startTileIdx = py * kTilePitch + px;
        float p[36];
        for (int i = 0; i < 6; ++i) {
            for (int j = 0; j < 6; ++j) {
                p[i * 6 + j] = shPixelsY[startTileIdx + i * kTilePitch + j];
            }
        }

        const float baseWeight = 1.0f - w.x - w.y - w.z - w.w;

        // final luma: weighted normal + directional filters
        float opY = 0;
        opY += nisFilterNormal(p, fx_int, fy_int) * baseWeight;
        opY += nisAddDirFilters(p, fx, fy, fx_int, fy_int, w, c);

        // bilinear tap for chroma, then put the new luma in
        const float2 coord = float2((srcX + 0.5f) * c.kSrcNormX, (srcY + 0.5f) * c.kSrcNormY);
        float4 op = in_texture.sample(samplerLinearClamp, coord, level(0));
        const float y = nisGetY(op.xyz);
        const float corr = opY - y;
        op.x += corr;
        op.y += corr;
        op.z += corr;

        if (dstX >= 0 && dstY >= 0 && uint(dstX) < outW && uint(dstY) < outH) {
            out_texture.write(float4(saturate(op.xyz), 1.0f), uint2(dstX, dstY));
        }
    }
}
'''

source = KERNEL.replace("@COEF_SCALE@", table("coef_scale")).replace("@COEF_USM@", table("coef_usm"))
version = (root / "third_party/nis/VERSION")
rev = version.read_text().strip() if version.exists() else "unknown"

swift = f'''// GENERATED by scripts/gen-nis.py from NVIDIA Image Scaling (NVIDIAGameWorks/NVIDIAImageScaling @ {rev}).
// Do not edit by hand: change scripts/gen-nis.py and run it again.
// NIS is MIT-licensed, (c) 2022 NVIDIA CORPORATION & AFFILIATES; see the notice in the source below.

/// Metal port of NVScaler (compute kernel `nis_scaler`), appended to the main shader source.
let nisShaderSource = #"""
{source}
"""#
'''
out.write_text(swift)
print(f"wrote {out}")
