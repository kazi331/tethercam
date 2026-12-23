// SPDX-License-Identifier: MIT
// EnhancementShaders.swift
// TetherCam for macOS: Metal Shading Language source. Compiled at runtime (once,
// when enhancement is switched on) because neither `swift build` with the
// Command Line Tools nor scripts/build-cli.sh can compile .metal files.

enum EnhancementShaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    // Layout must match MetalRenderer.Uniforms.
    struct Uniforms {
        float exposureGain, redGain, greenGain, blueGain;
        float shadows, highlights, contrast, saturation, sharpness;
        uint noiseReduction;
        uint is601;
    };

    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    // Edge-aware tap: neighbours that differ strongly from the centre barely count.
    static void tap(texture2d<float> t, float2 uv, float centre, float spatial,
                    float range, thread float &sum, thread float &weight) {
        float v = t.sample(linearSampler, uv).r;
        float d = (v - centre) * range;
        float w = spatial / (1.0 + d * d);
        sum += v * w;
        weight += w;
    }

    static float filteredLuma(texture2d<float> t, float2 uv, float2 px,
                              constant Uniforms &u) {
        float c = t.sample(linearSampler, uv).r;
        if (u.noiseReduction == 0 && u.sharpness <= 0.0) return c;

        float2 dx = float2(px.x, 0.0);
        float2 dy = float2(0.0, px.y);
        float result = c;

        if (u.noiseReduction > 0) {
            float sum = c, weight = 1.0;
            // Lower value: larger differences still count as noise.
            float range = u.noiseReduction == 1 ? 12.0 : (u.noiseReduction == 2 ? 9.0 : 7.0);
            tap(t, uv - dx, c, 1.0, range, sum, weight);
            tap(t, uv + dx, c, 1.0, range, sum, weight);
            tap(t, uv - dy, c, 1.0, range, sum, weight);
            tap(t, uv + dy, c, 1.0, range, sum, weight);
            if (u.noiseReduction >= 2) {
                tap(t, uv - dx - dy, c, 0.7, range, sum, weight);
                tap(t, uv + dx - dy, c, 0.7, range, sum, weight);
                tap(t, uv - dx + dy, c, 0.7, range, sum, weight);
                tap(t, uv + dx + dy, c, 0.7, range, sum, weight);
            }
            if (u.noiseReduction >= 3) {
                tap(t, uv - 2.0 * dx, c, 0.5, range, sum, weight);
                tap(t, uv + 2.0 * dx, c, 0.5, range, sum, weight);
                tap(t, uv - 2.0 * dy, c, 0.5, range, sum, weight);
                tap(t, uv + 2.0 * dy, c, 0.5, range, sum, weight);
                tap(t, uv - 2.0 * dx - 2.0 * dy, c, 0.25, range, sum, weight);
                tap(t, uv + 2.0 * dx - 2.0 * dy, c, 0.25, range, sum, weight);
                tap(t, uv - 2.0 * dx + 2.0 * dy, c, 0.25, range, sum, weight);
                tap(t, uv + 2.0 * dx + 2.0 * dy, c, 0.25, range, sum, weight);
            }
            float strength = u.noiseReduction == 1 ? 0.75 : (u.noiseReduction == 2 ? 0.9 : 1.0);
            result = mix(c, sum / weight, strength);
        }

        if (u.sharpness > 0.0) {
            float around = (t.sample(linearSampler, uv - dx).r + t.sample(linearSampler, uv + dx).r
                          + t.sample(linearSampler, uv - dy).r + t.sample(linearSampler, uv + dy).r) * 0.25;
            float detail = c - around;
            detail = sign(detail) * max(abs(detail) - 0.006 - 0.01 * float(u.noiseReduction), 0.0);
            result += clamp(detail * u.sharpness * 1.5, -0.08, 0.08); // limit halos
        }
        return result;
    }

    static float3 adjust(float3 rgb, float3 lumaWeights, constant Uniforms &u) {
        rgb = saturate(rgb * float3(u.redGain, u.greenGain, u.blueGain) * u.exposureGain);
        float l = dot(rgb, lumaWeights);
        float lifted = l + u.shadows * l * (1.0 - l) * (1.0 - l)
                         + u.highlights * l * l * (1.0 - l);
        rgb += lifted - l;
        rgb = (rgb - 0.5) * u.contrast + 0.5;
        rgb = mix(float3(dot(rgb, lumaWeights)), rgb, u.saturation);
        return saturate(rgb);
    }

    // One thread per chroma sample: handles its 2x2 luma block in the same pass.
    kernel void enhanceNV12(texture2d<float> inY [[texture(0)]],
                            texture2d<float> inC [[texture(1)]],
                            texture2d<float, access::write> outY [[texture(2)]],
                            texture2d<float, access::write> outC [[texture(3)]],
                            constant Uniforms &u [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        float2 lumaSize = float2(outY.get_width(), outY.get_height());
        float2 chromaSize = float2(outC.get_width(), outC.get_height());
        float2 px = 1.0 / lumaSize;

        float2 chromaUV = (float2(gid) + 0.5) / chromaSize;
        float2 cbcr = inC.sample(linearSampler, chromaUV).rg;
        // Color blotches are wider than luma grain, so the radius grows with the level.
        if (u.noiseReduction > 0) {
            float2 sum = cbcr;
            float weight = 1.0;
            float2 spread = float(u.noiseReduction) / chromaSize;
            float2 offsets[8] = { float2(-1, 0), float2(1, 0), float2(0, -1), float2(0, 1),
                                  float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
            int count = u.noiseReduction == 1 ? 4 : 8;
            for (int i = 0; i < count; i++) {
                float2 v = inC.sample(linearSampler, chromaUV + offsets[i] * spread).rg;
                float d = length(v - cbcr) * 16.0;
                float w = 1.0 / (1.0 + d * d);
                sum += v * w;
                weight += w;
            }
            cbcr = sum / weight;
        }
        float2 c = (cbcr * 255.0 - 128.0) / 224.0;

        bool is601 = u.is601 != 0;
        float3 lw = is601 ? float3(0.299, 0.587, 0.114) : float3(0.2126, 0.7152, 0.0722);
        float kr = is601 ? 1.402 : 1.5748;
        float kb = is601 ? 1.772 : 1.8556;
        float gb = is601 ? 0.344136 : 0.187324;
        float gr = is601 ? 0.714136 : 0.468124;

        float2 chromaSum = float2(0.0);
        for (uint i = 0; i < 4; i++) {
            uint2 p = gid * 2 + uint2(i & 1, i >> 1);
            float2 uv = (float2(p) + 0.5) * px;
            float y = (filteredLuma(inY, uv, px, u) * 255.0 - 16.0) / 219.0;
            float3 rgb = float3(y + kr * c.y, y - gb * c.x - gr * c.y, y + kb * c.x);
            rgb = adjust(rgb, lw, u);
            float outLuma = dot(rgb, lw);
            outY.write(float4((16.0 + 219.0 * outLuma) / 255.0), p);
            chromaSum += float2((rgb.b - outLuma) / kb, (rgb.r - outLuma) / kr);
        }
        float2 encoded = (128.0 + 224.0 * chromaSum * 0.25) / 255.0;
        outC.write(float4(encoded, 0.0, 1.0), gid);
    }

    // Only used when processing below the output size (for example 720p).
    kernel void upscalePlane(texture2d<float> source [[texture(0)]],
                             texture2d<float, access::write> target [[texture(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
        float2 uv = (float2(gid) + 0.5) / float2(target.get_width(), target.get_height());
        target.write(source.sample(linearSampler, uv), gid);
    }
    """
}