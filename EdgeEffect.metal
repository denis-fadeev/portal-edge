#include <metal_stdlib>
#ifndef PORTAL_REFRACTION_H
#include "PortalRefraction.h"
#endif
using namespace metal;

constant float3 fireOrange = float3(1.00, 0.29, 0.04);

struct FragmentInput {
    float4 position [[position]];
    float2 uv;
};

struct EffectFrame {
    float4 geometry;
    float4 motion;
    float approach;
    float pulsePhase;
    float pulsePull;
    float exitAmount;
    float4 gradient;
    float4 confirmation;
    float bottom;
    float lightHeadroom;
    float headerLightFraction;
    float lightAboveHeader;
    float burnBreathPhase;
    float4 burnBurst;
    float3 burnShape;
};

vertex FragmentInput edgeVertex(uint id [[vertex_id]]) {
    const float2 coordinates[3] = { float2(0, 0), float2(2, 0), float2(0, 2) };
    float2 uv = coordinates[id];
    return { float4(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0, 1), uv };
}

static float bell(float distance) {
    return exp2(-distance * distance * 1.442695f);
}

static float4 portalLightOutput(float4 light, float headroom, bool uniformExposure = false) {
    if (headroom < 1.0 || light.a <= 0.0) {
        return light;
    }
    // Convert the existing sRGB palette to linear light before raising exposure.
    float3 color = saturate(light.rgb / light.a);
    float3 linear = select(pow((color + 0.055) / 1.055, float3(2.4)), color / 12.92,
                           color <= 0.04045);
    float peak = max(light.r, max(light.g, light.b));
    float exposure = uniformExposure ? headroom : mix(1.0, headroom, smoothstep(0.35, 0.85, peak));
    return float4(linear * (light.a * exposure), light.a);
}

struct BurnPromptFrame {
    float4 pose;     // Center, rotation in radians, visibility.
    float4 geometry; // Drawable extent, edge bleed, HDR headroom.
    float2 viewport;
};

vertex FragmentInput burnPromptVertex(uint id [[vertex_id]], constant BurnPromptFrame &frame [[buffer(0)]]) {
    const float2 corners[6] = { float2(0, 0), float2(1, 0), float2(0, 1),
                               float2(0, 1), float2(1, 0), float2(1, 1) };
    float2 uv = corners[id];
    float2 point = (uv - 0.5) * frame.geometry.xy;
    float sine = sin(frame.pose.z), cosine = cos(frame.pose.z);
    float2 rotated = float2(point.x * cosine - point.y * sine, point.x * sine + point.y * cosine);
    float2 screen = (frame.pose.xy + rotated) / frame.viewport;
    return { float4(screen.x * 2.0 - 1.0, 1.0 - screen.y * 2.0, 0, 1), uv };
}

fragment float4 burnPromptFragment(FragmentInput in [[stage_in]], constant BurnPromptFrame &frame [[buffer(0)]],
                                   texture2d<float> textMask [[texture(0)]]) {
    float2 halfSize = frame.geometry.xy * 0.5 - frame.geometry.z;
    float2 p = (in.uv - 0.5) * frame.geometry.xy;
    float radius = max(0.0, halfSize.y);
    float halfRun = max(0.0, halfSize.x - radius);
    float endDistance = max(0.0, abs(p.x) - halfRun);
    float distance = length(float2(endDistance, p.y)) - radius;
    float antialias = max(0.16, fwidth(distance) * 0.55);
    float face = 1.0 - smoothstep(-antialias, antialias, distance);
    float headroom = max(1.0, frame.geometry.w);
    float4 light = portalLightOutput(float4(fireOrange * face, face), headroom, true);
    constexpr sampler textSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float glyph = textMask.sample(textSampler, in.uv).a;
    light.rgb = mix(light.rgb, float3(headroom), glyph);
    light.a = glyph + light.a * (1.0 - glyph);
    return light * frame.pose.w;
}

// The color and coverage are premultiplied for Core Animation's transparent layer.
static float4 addLight(float4 base, float3 color, float coverage) {
    return float4(mix(base.rgb, color, coverage), base.a + (1.0 - base.a) * coverage);
}

static float spectrumBand(float x, float y, float center, float width, float height) {
    return bell((x - center) / width) * bell(y / height);
}

static float2 portalPlume(float alongEvent, float distance, float age, float reach, int generation, int seed,
                          float curl = 1.0) {
    if (age <= 0.0 || age >= 1.0) return float2(0.0);

    if (abs(alongEvent) > 148.0) return float2(0.0);
    const float2 shape = portalHeatCell(int2(generation, seed + 13)) * 0.5 + 0.5;
    const float2 turn = portalHeatCell(int2(generation, seed + 23));
    const float fullLength = mix(50.0, 98.0, shape.x);
    const float length = mix(23.0, fullLength, smoothstep(0.0, 0.39, age));
    const float detach = smoothstep(0.14, 0.43, age);
    const float travel = age * (1.07 - 0.07 * age);
    const float root = max(24.0, reach - fullLength * 0.64) * travel;
    const float axial = distance - root;
    const float blur = mix(7.0, mix(33.0, 48.0, shape.y), pow(smoothstep(0.14, 1.0, travel), 1.3));
    const float axialBlur = blur * 0.72;
    if (axial < -2.0 * axialBlur || axial > length + 2.0 * axialBlur) return float2(0.0);

    const float sweep = turn.x * mix(18.0, 34.0, shape.x);
    const float hook = copysign(mix(18.0, 34.0, shape.y), turn.y);
    const float wave = mix(0.72, 1.14, detach) * M_PI_F;
    const float sideFade = 1.0 - smoothstep(113.0, 148.0, abs(alongEvent));
    const float weights[5] = { 0.061, 0.244, 0.390, 0.244, 0.061 };
    float2 plume = float2(0.0);
    // Sample the curved lens at neighboring distances, then spread each sample across its width.
    for (int tap = 0; tap < 5; ++tap) {
        const float t = (axial + float(tap - 2) * axialBlur) / length;
        if (t <= 0.0 || t >= 1.0) continue;
        const float center = curl * (sweep * t * t + hook * sin(wave * t) + turn.y * 10.0 * detach);
        const float width = mix(7.0, 15.0, shape.y) * sin(t * M_PI_F);
        const float spread = sqrt(width * width + blur * blur);
        const float opacity = smoothstep(0.04, 0.77, mix(1.0 - t, t, detach));
        const float amount = weights[tap] * opacity * (width / spread) * bell((alongEvent - center) / spread);
        const float color = smoothstep(0.10, 0.86, t + (0.51 - age) * 0.98);
        plume += float2(amount, amount * color);
    }
    const float life = smoothstep(0.0, 0.15, age) * (1.0 - smoothstep(0.80, 1.0, age));
    return float2(1.06 * plume.x * life * sideFade, plume.y / max(0.0001, plume.x));
}

static float2 rimPlume(float along, float distance, float elapsed, float span, float reach, bool bottom) {
    // Give each portal one event per interval, with a small timing and position variation.
    const float interval = 2.15;
    const int generation = int(floor(elapsed / interval));
    const int seed = bottom ? 47 : 13;
    const float2 timing = portalHeatCell(int2(generation, seed));
    const float age = (elapsed - float(generation) * interval - 0.55 - timing.y * 0.17) / 1.42;
    return portalPlume(along - timing.x * span * 0.31, distance, age, reach, generation, seed);
}

fragment float4 recoveryPlumeFragment(FragmentInput in [[stage_in]], constant EffectFrame &frame [[buffer(0)]]) {
    if (frame.geometry.w <= 0.0) return float4(0.0);
    const float age = frame.motion.x;
    const float distance = (1.0 - in.uv.y) * frame.geometry.x;
    const float along = (in.uv.x - 0.5) * frame.geometry.y;
    const float breakup = smoothstep(0.27, 0.68, age);
    const float wave = sin(distance * 0.19 - age * 19.0);
    // Widen each crest around the same centerline so the plume stays aligned with the notice.
    const float width = 1.46 + 0.18 * breakup * wave;
    const float height = 1.10;
    const float plume = portalPlume(along / width, distance / height, age, frame.geometry.z / height, 0, 47, 0.0).x;
    const float crests = mix(1.0, mix(0.22, 1.0, smoothstep(-0.70, 0.76, wave)), breakup);
    const float opacity = (1.0 - exp(-5.5 * plume * crests)) * smoothstep(0.0, 0.18, in.uv.y);
    return portalLightOutput(float4(opacity), frame.lightHeadroom, true);
}

fragment float4 edgeFragment(FragmentInput in [[stage_in]], constant EffectFrame &frame [[buffer(0)]]) {
    if (frame.geometry.w <= 0.0) return float4(0.0);
    const bool bottom = frame.bottom > 0.5;
    const float2 uv = bottom ? float2(1.0 - in.uv.y, in.uv.x) : in.uv;
    float x = frame.motion.w > 0.5 ? 1.0 - uv.x : uv.x;
    // Measure the fire's depth from the screen edge so the base stays in place as it contracts.
    if (bottom) x = 1.0 - (1.0 - x) / frame.burnShape.x;
    float y = uv.y - frame.geometry.z / frame.geometry.y;
    float amount = frame.geometry.w;
    float opening = frame.gradient.x;
    float mirrored = frame.motion.w;
    float confirmed = frame.confirmation.x;
    float phoneEntrance = mirrored * (1.0 - frame.exitAmount);
    float retreat = frame.gradient.y * smoothstep(0.50, 1.0, opening);

    float4 light = float4(0.0);
    if (frame.lightHeadroom < 1.0 && !bottom && frame.lightAboveHeader < 0.5) {
        float veil = mix(0.54, 0.29, smoothstep(0.28, 1.0, x)) * mix(1.0, 0.5, mirrored);
        light = float4(float3(0.015, 0.019, 0.031) * veil, veil);
    }
    if (frame.lightAboveHeader < 0.5 && in.uv.y < frame.headerLightFraction) {
        return portalLightOutput(light * amount, frame.lightHeadroom);
    }

    float arrivingPrism = 1.0 - smoothstep(0.63, 0.93, frame.gradient.z);
    float returningPrism = smoothstep(0.025, 0.46, retreat) * (0.78 - 0.43 * retreat);
    float heldBottom = bottom ? smoothstep(0.63, 0.93, frame.gradient.z)
        * (1.0 - smoothstep(0.0, 0.15, retreat)) * (1.0 - confirmed) : 0.0;
    float heldRedEdge = 0.0;
    float prismPresence = max(arrivingPrism, returningPrism) * (1.0 - confirmed);
    prismPresence = max(prismPresence, heldBottom);
    if (frame.motion.z > 0.0 && opening > 0.0 && prismPresence > 0.0) {
        float movement = smoothstep(0.035, 1.0, opening);
        // The departing band spreads and dissolves before it can traverse the whole screen.
        float prism = mix(0.03, 0.992, movement) - 0.32 * retreat;
        float heldBreath = 0.5 * (1.0 - cos(frame.burnBreathPhase));
        prism -= heldBottom * heldBreath * 84.0 / frame.geometry.x;
        float compression = mix(1.95, 0.53, movement) * mix(1.0, 1.12, mirrored) + 0.75 * retreat;
        float refracted = (x - prism - 0.49 * y * y) / compression;
        float brightness = mix(0.38, 1.0, smoothstep(0.14, 0.83, opening));
        float prismAlpha = brightness * smoothstep(0.014, 0.34, opening) * prismPresence;
        heldRedEdge = spectrumBand(refracted, y, -0.139, 0.080, 0.48) * prismAlpha * heldBottom * 0.5;
        // Both palettes share the same overlapping light and dock at the same pace.
        const float3 outerBand = bottom ? float3(1.00, 0.04, 0.11) : float3(0.08, 0.64, 1.00);
        const float3 middleBand = bottom ? fireOrange : float3(0.19, 1.00, 0.71);
        const float3 innerBand = bottom ? float3(1.00, 0.76, 0.12) : float3(1.00, 0.82, 0.24);
        const float3 trailingBand = bottom ? float3(1.00, 0.15, 0.04) : float3(1.00, 0.28, 0.57);
        light = addLight(light, outerBand, spectrumBand(refracted, y, -0.139, 0.080, 0.48) * prismAlpha * 0.52);
        light = addLight(light, middleBand, spectrumBand(refracted, y, -0.076, 0.070, 0.43) * prismAlpha * mix(0.34, 0.52, heldBottom));
        light = addLight(light, innerBand, spectrumBand(refracted, y, -0.015, 0.066, 0.41) * prismAlpha * mix(0.32, 0.23, heldBottom));
        light = addLight(light, trailingBand, spectrumBand(refracted, y, 0.050, 0.088, 0.44) * prismAlpha * 0.46);
    }

    // The steady gradient sits over the moving colors while they dock.
    float bloom = smoothstep(0.0, 0.83, frame.approach);
    float aperture = mix(1.045, 1.007, bloom) + 0.16 * retreat;
    // The refraction envelope peaks at depth 0.4. Match the light to that phase.
    float pulse = frame.motion.z * portalPulse(frame.pulsePhase, frame.pulsePull, 0.4) * (bottom ? 1.5 : 1.0);
    float breath = frame.gradient.w;
    float spread = (1.0 + 0.17 * pulse) * (1.0 + 0.27 * breath);
    float stretch = (1.0 + 0.12 * pulse) * (1.0 + 0.14 * breath);
    if (!bottom && mirrored > 0.5 && frame.confirmation.y > 0.0) stretch *= 1.0 + 0.11 * confirmed;
    float baseReach = mix(0.034, 0.063, bloom) * mix(1.0, 1.18, mirrored)
        * (1.0 + 0.29 * phoneEntrance) * (1.0 + frame.confirmation.y);
    float reach = baseReach * spread;
    // Bow the halo into the refraction, keeping its tips near the rim.
    float arc = portalArc(y / (0.56 * stretch));
    float rimOffset = mix(0.023, 0.074, bloom);
    float bow = mix(0.023, 0.085, bloom) * (1.0 + 0.085 * pulse + 0.13 * breath);
    float curvedX = x - rimOffset + bow * arc;
    float halo = saturate(1.0 - (aperture - curvedX) / (reach * 4.35));
    float haloAlpha = mix(mix(0.94, 0.89, frame.exitAmount), 1.0, max(phoneEntrance, confirmed))
        * halo * halo * (2.0 - halo) * bell(y / (0.80 * stretch));
    haloAlpha = saturate(haloAlpha * (1.0 + 0.14 * breath));

    // Bend the white axis past the rim at the tips, and vary its width with the pulse.
    float whiteArc = portalArc(y * 2.0);
    float whiteAxis = aperture - 0.010 + 0.019 * (1.0 - whiteArc);
    float whitePulse = pulse * mix(0.25, 1.0, whiteArc);
    float whiteReach = baseReach * 0.74 * (1.0 + 0.28 * whitePulse + 0.31 * breath) * mix(0.36, 1.0, whiteArc);
    float depth = max(whiteAxis - x, 0.0) / whiteReach;
    float whiteDepth = depth;
    float rimDepth = depth;
    float2 plume = float2(0.0);
    if (mirrored > 0.5 && frame.motion.z > 0.0 && depth > 0.18) {
        const float rimWidth = whiteReach * frame.geometry.x;
        const float distance = (depth - 1.18) * rimWidth;
        const float elapsed = frame.motion.x;
        const float along = y * frame.geometry.y;
        const float gain = smoothstep(0.05, 0.28, elapsed) * smoothstep(0.08, 0.48, bloom)
            * bell(y / 0.62) * (bottom ? 1.0 - frame.burnShape.z : 1.0);
        const float reach = (whiteAxis - 0.5) * frame.geometry.x - 1.18 * rimWidth;
        plume = rimPlume(along, distance, elapsed, frame.geometry.y, reach, bottom);
        plume.x *= gain;
        if (distance < 158.0) {
            const float drift = bottom ? -16.0 : -22.0;
            const float alongFlow = (along - drift * elapsed) / 54.0;
            const float2 flow = portalHeatFlow(float2(alongFlow, elapsed / 1.85));
            const float wave = sin(alongFlow * 3.6 + 2.15 * flow.y);
            // Shorter crests grow and recede within the same soft contour.
            const float2 detail = portalHeatFlow(float2((along - 0.73 * drift * elapsed) / 31.0 + 4.2,
                                                        elapsed / 0.92));
            const float crest = smoothstep(-0.11, 0.64, detail.x) * mix(0.48, 1.0, detail.y * 0.5 + 0.5);
            const float waveOffset = 1.30 * (wave * 4.0 + flow.x * 10.0 + flow.y * 2.0);
            const float offset = (waveOffset + crest * 9.0) * (bottom ? 0.65 : 0.5) * gain / rimWidth;
            whiteDepth -= offset * 0.66 * smoothstep(0.18, 0.68, depth);
            rimDepth -= offset * smoothstep(0.4, 0.85, depth);
        }
    }
    float rim = 1.0 - smoothstep(0.55, 1.65, rimDepth);
    float white = bell(max(0.0, whiteDepth) / 0.86) * smoothstep(0.12, 0.76, frame.approach);
    float3 outerHalo = float3(0.19, 0.59 + 0.07 * mirrored, 1.00);
    float3 innerHalo = float3(0.12, 0.72 + 0.08 * mirrored, 1.00);
    float3 rimColor = float3(0.035, 0.97, 0.95);
    if (bottom) {
        outerHalo = mix(float3(0.98, 0.035, 0.09), float3(1.00, 0.10, 0.03), confirmed);
        innerHalo = mix(float3(1.00, 0.22, 0.025), float3(1.00, 0.37, 0.035), confirmed);
        rimColor = mix(float3(1.00, 0.58, 0.07), float3(1.00, 0.72, 0.12), confirmed);
    } else {
        outerHalo = mix(outerHalo, float3(0.04, 0.86, 0.80), confirmed);
        innerHalo = mix(innerHalo, float3(0.10, 0.97, 0.41), confirmed);
        rimColor = mix(rimColor, float3(0.31, 1.00, 0.34), confirmed);
    }
    float3 hue = mix(mix(outerHalo, innerHalo, halo), rimColor, rim);
    float3 color = mix(hue, bottom ? float3(1.00, 0.86, 0.31) : float3(1.0), white);
    light = addLight(light, color, mix(haloAlpha, 1.0, white));
    // Keep the moving red edge visible above the steady halo while protecting the core.
    light = addLight(light, float3(1.0, 0.04, 0.11), heldRedEdge * (1.0 - white));
    light = addLight(light, mix(outerHalo, rimColor, plume.y), plume.x * (1.0 - white));
    light *= amount;
    if (bottom) {
        light.rgb *= mix(float3(1.0), float3(1.0, 0.72, 0.76), frame.burnShape.z);
    }
    if (bottom && frame.burnBurst.w == 1.0) {
        float elapsed = frame.burnBurst.z;
        float flash = smoothstep(0.0, 0.045, elapsed) * (1.0 - smoothstep(0.055, 0.32, elapsed));
        float2 point = in.uv * frame.geometry.yx;
        float2 offset = point - frame.burnBurst.xy;
        float spread = smoothstep(0.0, 0.29, elapsed);
        float2 haloOffset = (offset + float2(0.0, 16.0 * spread)) / mix(float2(49.0, 29.0), float2(112.0, 78.0), spread);
        float2 coreOffset = offset / mix(float2(29.0, 15.0), float2(58.0, 28.0), spread);
        light = addLight(light, fireOrange, bell(length(haloOffset)) * flash * 0.68);
        light = addLight(light, float3(1.0, 0.83, 0.29), bell(length(coreOffset)) * flash * 0.87);
    }
    // The phone's portal light keeps fixed HDR exposure while its color bands change intensity.
    float4 output = portalLightOutput(light, frame.lightHeadroom, bottom || mirrored > 0.5);
    if (bottom) output.rgb *= frame.burnShape.y;
    if (bottom && frame.burnBurst.w > 1.0) {
        float elapsed = frame.burnBurst.z;
        float2 point = in.uv * frame.geometry.yx;
        float spread = smoothstep(0.0, 0.24, elapsed);
        float reach = frame.geometry.x * mix(0.14, 0.26, spread);
        float across = (point.x - frame.burnBurst.x) / (frame.geometry.y * mix(0.22, 0.32, spread));
        float rise = (frame.geometry.x - point.y) / reach + 0.48 * across * across;
        float peak = smoothstep(0.0, 0.018, elapsed);
        float halo = peak * (1.0 - smoothstep(0.08, 0.37, elapsed)) * bell(across * 0.73) * bell(rise * 0.70);
        float whiteRim = peak * (1.0 - smoothstep(0.045, 0.27, elapsed)) * bell(across) * bell(rise);
        float4 flash = addLight(float4(0.0), float3(1.0, 0.80, 0.10), saturate(halo * 0.92));
        flash = addLight(flash, float3(1.0), saturate(whiteRim * 1.55));
        output = portalLightOutput(flash, frame.lightHeadroom, true) + output * (1.0 - flash.a);
    }
    return output;
}

struct ParticleGlyph {
    float4 geometry;
    float4 optics;
};

struct ParticleInput {
    float4 position [[position]];
    float2 uv;
    float3 optics [[flat]];
    float confirmation [[flat]];
    float shimmerTime [[flat]];
    float aspect [[flat]];
};

vertex ParticleInput particleVertex(uint vertexIndex [[vertex_id]], uint instance [[instance_id]],
                                    const device ParticleGlyph *glyphs [[buffer(0)]],
                                    constant float3 &display [[buffer(1)]],
                                    constant float3 &tint [[buffer(2)]]) {
    const float2 corners[6] = { float2(-1,-1), float2(1,-1), float2(-1,1),
                               float2(-1,1), float2(1,-1), float2(1,1) };
    ParticleGlyph glyph = glyphs[instance];
    float2 uv = corners[vertexIndex];
    float2 corner = uv * glyph.geometry.zw;
    float sine = sin(glyph.optics.x);
    float cosine = cos(glyph.optics.x);
    float2 offset = float2(corner.x * cosine - corner.y * sine, corner.x * sine + corner.y * cosine);
    float2 point = (glyph.geometry.xy + offset) / display.xy;
    if (display.z > 0.5) {
        point.x = 1.0 - point.x;
    }
    if (tint.y > 0.5) {
        point = float2(point.y, 1.0 - point.x);
    }
    return { float4(point.x * 2.0 - 1.0, 1.0 - point.y * 2.0, 0.0, 1.0), uv,
             glyph.optics.yzw, tint.x, tint.z, glyph.geometry.z / max(glyph.geometry.w, 0.00001) };
}

static float roundedHeptagon(float2 point) {
    const float sector = 2.0 * M_PI_F / 7.0;
    const float rounding = 0.095;
    float angle = atan2(point.y, point.x);
    angle -= sector * round(angle / sector);
    float2 local = length(point) * float2(cos(angle), sin(angle));
    const float apothem = 0.78 * cos(sector * 0.5) - rounding;
    float2 edge = float2(local.x - apothem, abs(local.y) - apothem * tan(sector * 0.5));
    return sign(edge.x) * length(float2(edge.x, max(edge.y, 0.0))) - rounding;
}

static float3 highlightTint(ParticleInput in) {
    uint packedTint = uint(in.optics.y);
    float2 stops = float2(packedTint >> 8, packedTint & 255u) / 255.0;
    float tempo = mix(9.0, 14.0, stops.y);
    float shimmer = 0.26 * sin(in.shimmerTime * tempo + in.uv.y * 2.6 + stops.x * 6.28);
    float amount = mix(stops.x, stops.y, saturate(0.5 + in.uv.x * 0.55 + shimmer));
    return mix(float3(1.00, 0.94, 0.85), float3(1.00, 0.86, 0.94), amount);
}

static float4 particleLightOutput(float4 color, float opacity, float headroom, float gain = 2.5) {
    float4 light = portalLightOutput(color, headroom, true);
    if (headroom >= 1.0 && opacity > 0.0) {
        light.rgb *= min(gain, 1.0 / opacity);
    }
    return light;
}

fragment float4 particleFragment(ParticleInput in [[stage_in]], constant float &lightHeadroom [[buffer(0)]]) {
    float opacity = in.optics.x;
    float sharpness = in.optics.y;
    bool phoneLight = lightHeadroom >= 1.0;
    if (in.optics.z > 1.5) {
        float2 p = in.uv;
        bool roundShape = in.optics.z < 2.5 || (in.optics.z >= 7.5 && in.optics.z < 8.5);
        float distance;
        if (in.optics.z < 2.5) {
            // Two outlines stay distinct at the Mac's reduced render resolution.
            float radius = length(p * float2(1.0, 1.4));
            distance = min(abs(radius - 0.72), abs(radius - 0.36));
        } else if (in.optics.z < 3.5) {
            // Equilateral triangle, centered inside the particle quad.
            float2 a = float2(0.0, -0.78), b = float2(-0.72, 0.55), c = float2(0.72, 0.55);
            float2 ab = b - a, bc = c - b, ca = a - c;
            float d1 = length(p - a - ab * saturate(dot(p - a, ab) / dot(ab, ab)));
            float d2 = length(p - b - bc * saturate(dot(p - b, bc) / dot(bc, bc)));
            float d3 = length(p - c - ca * saturate(dot(p - c, ca) / dot(ca, ca)));
            distance = min(d1, min(d2, d3));
        } else if (in.optics.z < 4.5) {
            // A loose spiral remains legible at the Mac's reduced render resolution.
            float radius = length(p);
            float angle = atan2(p.y, p.x);
            float turns = (radius - 0.08) / 0.46 - angle / (2.0 * M_PI_F);
            distance = abs(turns - round(turns)) * 0.46;
            distance = max(distance, max(0.08 - radius, radius - 0.76));
        } else if (in.optics.z < 5.5) {
            // Nested diamonds.
            float diamond = abs(p.x) + abs(p.y);
            distance = min(abs(diamond - 0.78), abs(diamond - 0.42)) * 0.707;
        } else if (in.optics.z < 6.5) {
            // Hexagonal outline.
            float2 q = abs(p);
            float hexagon = max(q.y, q.x * 0.866 + q.y * 0.5);
            distance = abs(hexagon - 0.68);
        } else if (in.optics.z < 7.5) {
            // Two curved wave lines, with rounded ends.
            float wave = p.y - 0.22 * sin(p.x * 5.0);
            distance = min(abs(wave - 0.24), abs(wave + 0.24));
            distance = length(float2(distance, max(abs(p.x) - 0.72, 0.0)));
        } else if (in.optics.z < 8.5) {
            // Concentric circles.
            float radius = length(p);
            distance = min(abs(radius - 0.72), abs(radius - 0.39));
        } else if (in.optics.z < 9.5) {
            // Four-point star, formed from intersecting diamond outlines.
            float2 q = abs(p);
            float star = max(q.x, q.y) + min(q.x, q.y) * 2.2;
            distance = abs(star - 0.75) * 0.45;
        } else if (in.optics.z < 10.5) {
            // Rounded rectangle.
            float2 q = abs(p) - float2(0.48, 0.38);
            float rounded = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - 0.20;
            distance = abs(rounded);
        } else {
            // Two crossing orbital ellipses.
            float2 a = float2(p.x + p.y, p.y - p.x) * 0.7071;
            float2 b = float2(p.x - p.y, p.y + p.x) * 0.7071;
            float orbitA = length(a * float2(1.0, 1.9));
            float orbitB = length(b * float2(1.0, 1.9));
            distance = min(abs(orbitA - 0.75), abs(orbitB - 0.75)) * 0.65;
        }
        float stroke = phoneLight ? 0.0143 : 0.04;
        // The folded distance can have a near-zero derivative on a thin stroke's centerline.
        // Use the quad's pixel footprint so coverage stays stable as the stroke moves.
        float footprint = max(0.001, 1.25 * max(length(dfdx(p)), length(dfdy(p))));
        float line = saturate(0.5 + (stroke - distance) / footprint)
                   - saturate(0.5 + (-stroke - distance) / footprint);
        if (phoneLight) {
            const float tempo = mix(3.1, 5.2, fract(sharpness * 0.618));
            const float phase = fract(sharpness * 0.7549) * (2.0 * M_PI_F);
            const float shimmer = 0.90 + 0.19 * sin(in.shimmerTime * tempo + phase + dot(p, float2(2.4, 1.9)));
            const float glow = roundShape ? 0.16 * bell(distance / 0.050) * (1.0 - line) : 0.0;
            const float coverage = saturate((line + glow) * shimmer);
            const float3 cyan = roundShape ? float3(0.10, 0.93, 1.0) : float3(0.16, 0.82, 1.0);
            float3 tint = mix(cyan, float3(0.43, 1.0, 0.65), in.confirmation);
            tint /= max(tint.g, tint.b);
            // Cap an opaque stroke at the drawable's EDR peak, then preserve the particle's fade.
            float4 light = portalLightOutput(float4(tint * coverage, coverage), lightHeadroom, true);
            light.rgb *= saturate(opacity * 4.0);
            light.a *= opacity * (roundShape ? 0.32 : 1.0);
            return light;
        }
        const float alpha = opacity * line;
        float3 color = mix(float3(0.50, 0.91, 1.0), float3(0.65, 1.0, 0.76), in.confirmation);
        return particleLightOutput(float4(color * alpha, alpha), opacity, lightHeadroom);
    }
    if (in.optics.z > 0.5) {
        if (phoneLight) {
            float distance = roundedHeptagon(in.uv);
            float softness = max(0.10, fwidth(distance) * 1.30);
            float face = 1.0 - smoothstep(-softness, softness * 1.6, distance);
            float brightness = 0.72 + 0.30 * sin(in.shimmerTime * (9.0 + fract(sharpness * 0.07) * 5.0)
                                               + sharpness * 0.05 + in.uv.x * 1.3);
            float coverage = min(0.40, opacity * 1.53) * face * brightness;
            float3 tint = mix(float3(1.0), highlightTint(in), 1.44) * (0.56 + 0.24 * brightness);
            // Keep reflections in the same extended-linear Metal pass as the portal light.
            return portalLightOutput(float4(tint * coverage, coverage), lightHeadroom, true);
        }
        float radius = length(in.uv);
        float antialias = max(0.064, fwidth(radius) * 0.66);
        float rim = bell((radius - 0.75) / (antialias + 0.045));
        float innerRim = bell((radius - 0.36) / antialias);
        float face = 1.0 - smoothstep(0.70 - antialias, 0.70 + antialias, radius);
        float innerFace = 1.0 - smoothstep(0.36 - antialias, 0.36 + antialias, radius);
        float alpha = opacity * (0.21 * face + 0.23 * rim + 0.23 * innerFace + 0.29 * innerRim);
        float feather = 1.0 - smoothstep(0.89, 1.0, radius);
        alpha *= feather;
        return portalLightOutput(float4(alpha), lightHeadroom, true);
    }

    float2 core = in.uv * float2(1.23, phoneLight ? 4.10 : 1.62);
    float head = bell((core.x - 0.30) / 0.25) * bell(core.y / mix(0.53, 0.21, sharpness));
    float trail = bell((core.x + 0.13) / 0.53) * bell(core.y / mix(0.63, 0.39, sharpness));
    float aura = bell((in.uv.x + 0.04) / 0.59) * bell(in.uv.y / (phoneLight ? 0.185 : 0.42));
    float feather = (1.0 - smoothstep(0.72, 1.0, abs(in.uv.x))) * (1.0 - smoothstep(0.70, 1.0, abs(in.uv.y)));
    float coreShape = saturate(head * 0.97 + trail * 0.62);
    float coreAlpha = opacity * coreShape * feather;
    float auraAlpha = opacity * aura * 0.32 * feather * (1.0 - coreShape) * (1.0 - coreAlpha);
    if (in.optics.z <= -3.0) {
        float progress = saturate(-3.0 - in.optics.z);
        float3 orange = float3(1.0, 0.48, 0.08);
        float3 tint = mix(float3(1.0, 0.95, 0.69), orange, smoothstep(0.0, 0.35, progress));
        tint = mix(tint, float3(1.0, 0.090, 0.012), smoothstep(0.40, 0.66, progress));
        float round = 1.0 - smoothstep(1.08, 1.85, in.aspect);
        float point = 1.0 - smoothstep(0.43, 0.87, length(in.uv));
        coreAlpha = mix(coreAlpha, opacity * point, round);
        auraAlpha *= 1.0 - round;
        return particleLightOutput(float4(tint * coreAlpha + tint * auraAlpha * 0.76, coreAlpha + auraAlpha),
                                   opacity, lightHeadroom);
    }
    bool fire = in.optics.z < -0.5;
    float cooling = saturate(-1.0 - in.optics.z);
    float3 coreColor = fire ? mix(float3(1.0, 0.94, 0.67), float3(1.0, 0.43, 0.065), cooling) : float3(1.0);
    float3 auraColor = fire ? mix(float3(1.0, 0.74, 0.17), fireOrange, cooling)
        : mix(float3(0.08, 0.79, 1.00), float3(0.13, 1.00, 0.48), in.confirmation);
    return particleLightOutput(float4(coreColor * coreAlpha + auraColor * auraAlpha, coreAlpha + auraAlpha), opacity, lightHeadroom);
}
