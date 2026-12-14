#ifndef PORTAL_REFRACTION_H
#define PORTAL_REFRACTION_H

#include <metal_stdlib>
using namespace metal;

static inline float2 portalHeatCell(int2 cell) {
    uint hash = uint(cell.x) * 0x9E3779B9u ^ uint(cell.y) * 0x85EBCA6Bu;
    hash ^= hash >> 16;
    hash *= 0x7FEB352Du;
    hash ^= hash >> 15;
    hash *= 0x846CA68Bu;
    hash ^= hash >> 16;
    return float2(hash & 0xFFFFu, hash >> 16) * (2.0 / 65535.0) - 1.0;
}

static inline float2 portalHeatFlow(float2 position) {
    const int2 cell = int2(floor(position));
    const float2 weight = smoothstep(0.0, 1.0, fract(position));
    const float2 near = mix(portalHeatCell(cell), portalHeatCell(cell + int2(1, 0)), weight.x);
    const float2 far = mix(portalHeatCell(cell + int2(0, 1)), portalHeatCell(cell + int2(1, 1)), weight.x);
    return mix(near, far, weight.y);
}

// The slight phase offset across the band gives the pulse a long spatial wavelength.
static inline float portalPulse(float phase, float pull, float depth) {
    return smoothstep(0.80, 0.98, pull) * sin(phase - 1.45 * depth);
}

static inline float portalArc(float y) {
    const float parabola = saturate(1.0 - y * y);
    // Round off only the very ends so the arc joins the undistorted boundary smoothly.
    const float tip = saturate(parabola / 0.16);
    return parabola * tip * tip * (6.0 + tip * (-8.0 + 3.0 * tip));
}

// Distance is measured inward from the pinned edge and vertically from the white core.
static inline float2 portalEdgeBend(float2 distance, float reach, float radius, float maximumBend,
                                   float pull, float strength, float phase, float transferBreath,
                                   float pulseAmplitude = 1.0) {
    const float x = saturate((distance.x - 1.0) / reach);
    const float tail = 1.0 - x;
    const float across = x * x * tail * tail * tail / 0.03456;
    const float y = distance.y / radius;
    const float arc = portalArc(y);
    // Near the pinned edge, compensate for the narrowing caused by inverse sampling.
    const float curvature = mix(0.52, 1.0, smoothstep(0.23, 0.55, x));
    const float vertical = arc / mix(curvature, 1.0, arc);

    const float breath = 1.0 + (portalPulse(phase, pull, x) / 3.0) * pulseAmplitude + 0.56 * transferBreath;
    const float bend = across * vertical * strength * maximumBend * breath;
    return float2(bend, -y * bend * 0.90);
}

#endif
